import { describe, expect, it } from 'vitest';
import * as portable from '../../src/modules/cad/engine/index.js';
import { existsSync } from 'node:fs';
const frontendArtifact = new URL('../../../frontend/src/features/cad/engine-generated/index.js',import.meta.url);

const { compileTemplate, REFERENCE_INPUT, REFERENCE_TEMPLATE, referencePattern } = portable;
describe('reference panels', () => {
  it('matches independent dimensions, allowances and seam lengths', () => {
    const generated = referencePattern.createSession().generate(REFERENCE_INPUT);
    const [curved, straight] = generated.document.pieces;
    expect(generated.document.issues).toEqual([]);
    expect(generated.document.productionEligible).toBe(false);
    expect(straight!.cutLine).toEqual([{ x: -10, y: -10 }, { x: 130, y: -10 }, { x: 130, y: 220 }, { x: -10, y: 220 }]);
    expect(straight!.areaMm2).toBe(32_200);
    expect(curved!.edges[3]!.curve).toEqual({
      kind: 'quadratic', start: { x: 0, y: 200 }, control: { x: -30, y: 100 }, end: { x: 0, y: 0 },
    });
    expect(curved!.edges[1]!.lengthMm).toBe(200);
    expect(straight!.edges[3]!.lengthMm).toBe(200);
    expect(curved!.notches[0]!.point).toEqual({ x: 120, y: 100 });
  });

  it('agrees across units, repetitions and parameter changes', () => {
    const local = referencePattern.createSession();
    const base = local.generate(REFERENCE_INPUT).document;
    expect(local.generate(REFERENCE_INPUT).document).toEqual(base);
    expect(local.generate({ ...REFERENCE_INPUT, measurements: { width: { value: '12', unit: 'cm' }, height: { value: '20', unit: 'cm' } } }).document).toEqual(base);
    const modified = local.generate({ ...REFERENCE_INPUT, parameters: { bow: 0 } });
    expect(modified.document.geometryValid).toBe(true);
    expect(modified.document.pieces[0]!.edges[3]!.lengthMm).toBe(200);
    expect(modified.recalculated).toEqual(['control_x']);
  });

  it.skipIf(!existsSync(frontendArtifact))('matches the generated Metro artifact in a paired checkout', async () => {
    const artifact:typeof portable=await import(frontendArtifact.href);
    expect(artifact.CAD_ENGINE_VERSION).toBe(portable.CAD_ENGINE_VERSION);
    expect(artifact.referencePattern.createSession().generate(REFERENCE_INPUT).document)
      .toEqual(referencePattern.createSession().generate(REFERENCE_INPUT).document);
  });

  it('blocks crossing overrides and retains warnings for valid manual edits', () => {
    const session = referencePattern.createSession();
    const override = { pieceId: 'curved_panel', edgeId: 'outer_curve', control: 0 as const };
    const valid = session.generate({ ...REFERENCE_INPUT, overrides: [{ ...override, point: { x: -40, y: 100 } }] });
    expect(valid.document.geometryValid).toBe(true);
    expect(valid.document.issues).toContainEqual(expect.objectContaining({ code: 'MANUAL_REVIEW' }));
    const crossing = session.generate({ ...REFERENCE_INPUT, overrides: [{ ...override, point: { x: 300, y: 100 } }] });
    expect(crossing.document.geometryValid).toBe(false);
    expect(crossing.document.issues).toContainEqual(expect.objectContaining({ code: 'SELF_INTERSECTION' }));
    expect(() => session.generate({ ...REFERENCE_INPUT, overrides: [{ ...override, edgeId: 'top', point: { x: 0, y: 1 } }] })).toThrow(portable.CadError);
  });

  it('checks matched seam lengths and rejects undeclared styles', () => {
    const template = { ...REFERENCE_TEMPLATE, seams: [{ ...REFERENCE_TEMPLATE.seams[0]!, differenceMm: 3 }] };
    const altered = compileTemplate(template).createSession().generate(REFERENCE_INPUT);
    expect(altered.document.issues).toContainEqual(expect.objectContaining({ code: 'SEAM_MISMATCH' }));
    expect(() => referencePattern.createSession().generate({ ...REFERENCE_INPUT, parameters: { neckline: 1 } })).toThrow(portable.CadError);
  });
});

it('grades a specific construction point without uniform scaling', () => {
  const { evaluateGradePlan }=portable;
  const [base,larger]=evaluateGradePlan(REFERENCE_TEMPLATE,REFERENCE_INPUT,{
    template:{id:REFERENCE_TEMPLATE.id,version:REFERENCE_TEMPLATE.version},baseSize:'Base',source:'Independent panel geometry',
    sizes:[{label:'Wider edge',deltas:[
      {pieceId:'straight_panel',point:['width','zero'],dxMm:20,dyMm:0},
      {pieceId:'straight_panel',point:['width','height'],dxMm:20,dyMm:0},
    ]}],
  });
  const original=base!.pattern.document.pieces[1]!,changed=larger!.pattern.document.pieces[1]!;
  expect(changed.bounds.maxX-original.bounds.maxX).toBe(20);
  expect(changed.edges[3]!.lengthMm).toBe(original.edges[3]!.lengthMm);
  expect(larger!.pattern.document.geometryValid).toBe(true);
  expect(larger!.pattern.document.productionEligible).toBe(false);
});
