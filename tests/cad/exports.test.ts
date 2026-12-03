import { inflateSync } from 'node:zlib';
import { describe, expect, it } from 'vitest';
import { REFERENCE_INPUT, referencePattern } from '../../src/modules/cad/engine/index.js';
import { exportSettings, previewCadExport, renderCadExport } from '../../src/modules/cad/exports/render.js';

const source = {
  document: referencePattern.createSession().generate(REFERENCE_INPUT).document,
  revisionId: '1ee163ee-d0d7-4248-994d-403899d63219', checksum: 'a'.repeat(64),
  savedAt:'2026-11-28T15:00:00Z',
};
function pdfStreams(pdf: Buffer) {
  const raw = pdf.toString('latin1');
  return [...raw.matchAll(/\/Filter \/FlateDecode[^]*?\nstream\r?\n([^]*?)\r?\nendstream/g)]
    .map(([, body]) => inflateSync(Buffer.from(body!, 'latin1')).toString('latin1'));
}

describe('true-scale evaluation exports', () => {
  it('writes explicit SVG millimeters, editable curves, and protected provenance', async () => {
    const artifact = await renderCadExport(source, exportSettings.parse({format:'svg'}));
    const svg = artifact.bytes.toString('utf8');
    expect(svg).toContain(`width="${artifact.sheetMm[0]}mm" height="${artifact.sheetMm[1]}mm" viewBox="0 0 ${artifact.sheetMm.join(' ')}"`);
    expect(svg).toContain('width="100" height="100"');
    expect(svg).toContain('Q -30 100 0 0');
    expect(svg).toContain(source.revisionId);
    expect(svg).toContain('EVALUATION ONLY - DO NOT CUT');
    expect(svg).not.toMatch(/<script|<image|href=/i);
  });
  it('verifies the PDF point calibration, Page box, tiling and unscaled geometry transforms', async () => {
    const settings = exportSettings.parse({ format:'pdf_a4_tiled',overlapMm:10 });
    const artifact = await renderCadExport(source,settings);
    expect(artifact.pages).toBe(3);
    const pdf = artifact.bytes.toString('latin1');
    expect(pdf).toMatch(/\/MediaBox \[0 0 595.275591 841.889764\]/);
    const [cover, left, right] = pdfStreams(artifact.bytes);
    const match = /[\d.]+ [\d.]+ ([\d.]+) ([\d.]+) re/.exec(cover!);
    for (const axis of [1,2]) expect(Number(match?.[axis]) * 25.4 / 72).toBeCloseTo(100,5);
    for (const tile of [left,right]) expect(tile).toMatch(/2\.834646 0 0 2\.834646 0 0 cm/);
    expect(right).toContain('-462.047244');
    expect((await renderCadExport(source,settings)).bytes.equals(artifact.bytes)).toBe(true);
  });
  it('previews custom plotter paper without changing the vector scale', async () => {
    const config=exportSettings.parse({format:'pdf_plotter',paper:{widthMm:610,heightMm:914},marginMm:15});
    expect(previewCadExport(source,config)).toEqual({sheetMm:[610,914],pages:2,rows:1,columns:1});
    const result=await renderCadExport(source,config);
    expect(result.sheetMm).toEqual([610,914]);
    expect(result.pages).toBe(2);
    expect(pdfStreams(result.bytes)[1]).toMatch(/2\.834646 0 0 2\.834646 0 0 cm/);
    expect(()=>exportSettings.parse({format:'pdf_plotter'})).toThrow();
    expect(()=>exportSettings.parse({format:'svg',paper:{widthMm:610,heightMm:914}})).toThrow();
  });
  it('supports A3 and full-scale sheets and blocks production and invalid geometry', async () => {
    const a3 = await renderCadExport(source, exportSettings.parse({format:'pdf_a3_tiled',landscape:true}));
    expect(a3.sheetMm).toEqual([420,297]);
    const full = await renderCadExport(source, exportSettings.parse({format:'pdf_full_scale'}));
    expect(full.pages).toBe(2);
    await expect(renderCadExport(source, exportSettings.parse({format:'svg',purpose:'production'}))).rejects.toMatchObject({code:'PRODUCTION_BLOCKED'});
    await expect(renderCadExport({...source,document:{...source.document,geometryValid:false}}, exportSettings.parse({format:'svg'})))
      .rejects.toMatchObject({code:'INVALID_GEOMETRY'});
  });
});
