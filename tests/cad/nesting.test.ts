import { describe, expect, it } from 'vitest';
import { planMarker, REFERENCE_INPUT, referencePattern, validateMarker, type FabricSpecification } from '../../src/modules/cad/engine/index.js';

const document = referencePattern.createSession().generate(REFERENCE_INPUT).document;
const fabric: FabricSpecification = { material: 'main', widthMm: 320, selvageMm: 10, spacingMm: 5, endMarginMm: 5, directional: true, fold: 'open' };

describe('contour marker planning', () => {
  it('places curved and straight panels at true scale and reports unclamped utilization', () => {
    const result = planMarker(document, fabric, { seed: 42, improve: true });
    expect(result.valid).toBe(true);
    expect(result.contours.map(({points}) => points.length).some((length) => length > 4)).toBe(true);
    expect(result.requiredLengthMm).toBe(240);
    expect(result.usableWidthMm).toBe(300);
    expect(result.markerAreaMm2).toBe(72_000);
    expect(result.utilization).toBe(result.pieceAreaMm2 / 72_000);
    expect(planMarker(document, fabric, { seed: 42, improve: true })).toEqual(result);
    expect(validateMarker(document, fabric, result.placements).contours).toEqual(result.contours);
  });

  it('rejects overlaps, reversed print direction, out-of-bounds and absent material', () => {
    const [first, second] = planMarker(document, fabric).placements;
    expect(validateMarker(document, fabric, [first!, { ...second!, x: first!.x, y: first!.y }]).issues)
      .toContainEqual(expect.objectContaining({code:'OVERLAP_OR_SPACING'}));
    expect(validateMarker(document, fabric, [{ ...first!, angle: 180 }, second!]).issues)
      .toContainEqual(expect.objectContaining({code:'GRAIN_OR_MIRROR'}));
    expect(validateMarker(document, fabric, [{ ...first!, x: -1 }, second!]).issues)
      .toContainEqual(expect.objectContaining({code:'FABRIC_BOUNDARY'}));
    expect(() => planMarker(document, { ...fabric, material: 'lining' })).toThrow('no pieces');
    expect(planMarker(document, { ...fabric, widthMm: 110 }).unplaced).toHaveLength(2);
  });

  it('honors fixed instances, defects and cancellation', () => {
    const first = planMarker(document, fabric).placements[0]!;
    const kept = { ...first, x: 30, y: 90, locked: true };
    expect(planMarker(document, fabric, { locked: [kept] }).placements).toContainEqual(kept);
    expect(planMarker(document, { ...fabric, defects:[{minX:10,minY:0,maxX:310,maxY:45}] }).requiredLengthMm)
      .toBeGreaterThan(240);
    expect(() => planMarker(document, fabric, { cancelled: () => true })).toThrow('cancelled');
  });

  it('expands quantities and enforces mirrored pairs', () => {
    const copy = { ...document.pieces[0]!, cutQuantity: 2, mirrorPair: true };
    const two = { ...document, pieces: [copy] };
    const result = planMarker(two, { ...fabric, directional: false }, { improve: true });
    expect(result.valid).toBe(true);
    expect(result.placements.filter(({mirrored}) => mirrored)).toHaveLength(1);
    expect(validateMarker(two, fabric, result.placements.map((p) => ({ ...p, mirrored: false }))).valid).toBe(false);
  });
});
