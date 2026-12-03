import PDFDocument from 'pdfkit';
import { z } from 'zod';
import { CadError, curvePath, type PatternDocument } from '../engine/index.js';

export const exportSettings = z.strictObject({
  format: z.enum(['svg','pdf_full_scale','pdf_a4_tiled','pdf_a3_tiled','pdf_plotter']),
  purpose: z.enum(['evaluation','production']).default('evaluation'),
  overlapMm: z.number().min(5).max(25).default(10),
  marginMm: z.number().min(8).max(20).default(12),
  landscape: z.boolean().default(false),
  grainlines: z.boolean().default(true),
  paper: z.strictObject({widthMm:z.number().min(210).max(1800),heightMm:z.number().min(210).max(2200)}).optional(),
}).superRefine((settings,context)=>{
  if ((settings.format==='pdf_plotter')!==Boolean(settings.paper)) {
    context.addIssue({code:'custom',path:['paper'],message:'Custom paper dimensions are required for plotter PDF only.'});
  }
});

export type ExportSettings = z.output<typeof exportSettings>;
export interface ExportSource {
  readonly document: PatternDocument;
  readonly revisionId: string;
  readonly checksum: string;
  readonly savedAt: string;
}

export interface ExportArtifact {
  readonly bytes: Buffer;
  readonly mime: 'application/pdf' | 'image/svg+xml';
  readonly pages: number | null;
  readonly sheetMm: readonly [number, number];
}

const PT_PER_MM = 72 / 25.4;
const WATERMARK = 'EVALUATION ONLY - DO NOT CUT';
const CALIBRATION_MM = 100;
const MAX_PAGES = 64;
const MAX_EXPORT_BYTES = 4 * 1024 * 1024;

function prepare(source: Pick<ExportSource,'document'>, settings: ExportSettings) {
  if (settings.purpose !== 'evaluation') throw new CadError('PRODUCTION_BLOCKED', 'Production cutting requires an approved garment and a validated revision.');
  if (!source.document.geometryValid || source.document.pieces.some((piece) => !piece.cutLine)) {
    throw new CadError('INVALID_GEOMETRY', 'Resolve blocking pattern issues before exporting.');
  }
  let width = 0, height = 0;
  const pieces = source.document.pieces.map((piece) => {
    const x = width - piece.bounds.minX;
    const y = -piece.bounds.minY;
    const outline = piece.edges.map(({curve}) => curve);
    const cut = piece.cutLine!.map(({x: px, y: py}) => px + ' ' + py).join(' L ');
    const marks = piece.notches.map(({point}) => `M ${point.x - 2} ${point.y} h 4`);
    for (const dart of piece.darts) {
      marks.push(`M ${dart.legs[0].x} ${dart.legs[0].y} L ${dart.apex.x} ${dart.apex.y} L ${dart.legs[1].x} ${dart.legs[1].y}`);
    }
    const labelX = piece.grainline.start.x + 3;
    const labelY = piece.grainline.start.y;
    width += piece.bounds.maxX - piece.bounds.minX + 16;
    height = Math.max(height, piece.bounds.maxY - piece.bounds.minY);
    return {
      id: piece.id, label: piece.name + ' / Cut ' + piece.cutQuantity, x, y, labelX, labelY,
      sewing: curvePath(outline) + ' Z', cut: 'M ' + cut + ' Z',
      grain: settings.grainlines ? curvePath([piece.grainline]) : '',
      folds: piece.edges.filter(({role}) => role === 'fold').map(({curve}) => curvePath([curve])).join(' '), marks: marks.join(' '),
    };
  });
  return { pieces, width: width - 16, height };
}

function xml(text: string) {
  return text.replace(/[&<>"']/g, (character) =>
    ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&apos;'}[character]!));
}

function svgSheet(layout:ReturnType<typeof prepare>, margin:number):readonly [number,number] {
  return [Math.ceil(Math.max(layout.width+2*margin,156)),Math.ceil(layout.height+153+2*margin)];
}

function svg(source: ExportSource, settings: ExportSettings, layout: ReturnType<typeof prepare>): ExportArtifact {
  const margin = settings.marginMm;
  const [width,height]=svgSheet(layout,margin);
  const layer = (name: string, path: string, color: string, dash = '') => path
    ? `<path data-layer="${name}" d="${path}" fill="none" stroke="${color}" stroke-width="0.35"${dash ? ' stroke-dasharray="' + dash + '"' : ''}/>` : '';
  const groups = layout.pieces.map((p) => `<g id="${xml(p.id)}" transform="translate(${p.x} ${p.y})">
    ${layer('sewing',p.sewing,'#172b35','2 1')}${layer('cutting',p.cut,'#204f62')}${layer('grainline',p.grain,'#536169')}${layer('fold',p.folds,'#536169','1 1')}${layer('marks',p.marks,'#172b35')}
    <text x="${p.labelX}" y="${p.labelY}" font-size="3.2">${xml(p.label)}</text></g>`).join('');
  const calibrationY = margin + 32 + layout.height + 10;
  const bytes = Buffer.from(`<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="${width}mm" height="${height}mm" viewBox="0 0 ${width} ${height}">
<title>${xml(source.document.template.name)} revision ${xml(source.revisionId)}</title>
<desc>Engine ${xml(source.document.engineVersion)}. SHA-256 ${xml(source.checksum)}. Coordinates in millimeters. Scale 1:1. ${WATERMARK}.</desc>
<g font-family="sans-serif" font-size="3.5" fill="#172b35">
<text x="${margin}" y="${margin}" fill="#9a342d" font-size="5" font-weight="bold">${WATERMARK}</text>
<text x="${margin}" y="${margin + 7}">Print at 100% and check both sides of the 100 mm calibration square.</text>
<g id="pattern-pieces" transform="translate(${margin} ${margin + 23})">${groups}</g>
<g id="calibration"><rect x="${margin}" y="${calibrationY}" width="100" height="100" fill="none" stroke="#172b35" stroke-width="0.35"/>
<text x="${margin + 4}" y="${calibrationY + 9}">100 × 100 mm</text></g></g></svg>`);
  return { bytes, mime:'image/svg+xml', pages:null, sheetMm:[width,height] };
}

const mm = (value: number) => value * PT_PER_MM;

function axisTiles(extent: number, window: number, overlap: number): number {
  return Math.max(1, Math.ceil(Math.max(0, extent - window) / (window - overlap)) + 1);
}

function pdfPlan(settings:ExportSettings,layout:ReturnType<typeof prepare>) {
  const margin = settings.marginMm;
  const header = 25;
  const footer = 12;
  const tiled = settings.format !== 'pdf_full_scale';
  const base = settings.paper ? [settings.paper.widthMm,settings.paper.heightMm]
    : settings.format === 'pdf_a4_tiled' ? [210,297] : [297,420];
  if (settings.landscape) base.reverse();
  const sheetWidth = tiled ? base[0]! : Math.ceil(Math.max(230, layout.width + 2 * margin + 2));
  const sheetHeight = tiled ? base[1]! : Math.ceil(Math.max(190, header + footer + 2 * margin + layout.height + 2));
  if (sheetWidth > 1800 || sheetHeight > 2200) throw new CadError('RESOURCE_LIMIT', 'Use tiled PDF for this pattern size.');
  const tileWidth = sheetWidth - 2 * margin;
  const tileHeight = sheetHeight - header - footer - 2 * margin;
  const columns = tiled ? axisTiles(layout.width + 2, tileWidth, settings.overlapMm) : 1;
  const rows = tiled ? axisTiles(layout.height + 2, tileHeight, settings.overlapMm) : 1;
  const pages = 1 + columns * rows;
  if (pages > MAX_PAGES) throw new CadError('RESOURCE_LIMIT', 'PDF tile count exceeds the page limit.');
  return {margin,tiled,sheetWidth,sheetHeight,tileWidth,tileHeight,columns,rows,pages,startY:header+margin};
}

export function previewCadExport(source:Pick<ExportSource,'document'>,settings:ExportSettings) {
  const layout=prepare(source,settings);
  if (settings.format==='svg') return {sheetMm:svgSheet(layout,settings.marginMm),pages:null,rows:null,columns:null};
  const plan=pdfPlan(settings,layout);
  return {sheetMm:[plan.sheetWidth,plan.sheetHeight],pages:plan.pages,rows:plan.rows,columns:plan.columns};
}

async function pdf(source: ExportSource, settings: ExportSettings, layout: ReturnType<typeof prepare>): Promise<ExportArtifact> {
  const {margin,tiled,sheetWidth,sheetHeight,tileWidth,tileHeight,columns,rows,pages,startY}=pdfPlan(settings,layout);
  const doc = new PDFDocument({
    autoFirstPage:false, size:[mm(sheetWidth),mm(sheetHeight)], margin:0,
    info:{ Title:'TailorPath CAD evaluation', Subject:source.revisionId + ' / ' + source.checksum,
      Author:'TailorPath', CreationDate:new Date(source.savedAt) },
  });
  const collected = new Promise<Buffer>((resolve,reject) => {
    const chunks: Buffer[] = [];
    doc.on('data',(part:Buffer) => chunks.push(part));
    doc.on('end',() => resolve(Buffer.concat(chunks)));
    doc.on('error',reject);
  });
  const text = (value: string, x: number, y: number, size = 9, color = '#24363f') =>
    doc.font('Helvetica').fontSize(size).fillColor(color).text(value,mm(x),mm(y),{lineBreak:false});
  const page = (subtitle: string, index: number) => {
    doc.addPage();
    text(WATERMARK, margin, margin, 12, '#9a342d');
    text(subtitle, margin, margin+7);
    text('TailorPath / ' + source.revisionId, margin, sheetHeight - margin - 4, 8);
    text(index + ' / ' + pages, sheetWidth - margin - 14, sheetHeight - margin - 4, 8);
  };

  page(source.document.template.name + ' / ' + source.document.template.id + ' v' + source.document.template.version
    + ' / Engine ' + source.document.engineVersion, 1);
  text('SHA-256 ' + source.checksum, margin, startY - 9, 7);
  text('Print at Actual size or 100%. Disable Fit to page.', margin, startY);
  text('Measure both sides of the calibration square before using the document.', margin, startY + 5);
  text(tiled ? `Assemble ${rows} rows × ${columns} columns. Tiles overlap by ${settings.overlapMm} mm.` : 'The next sheet contains the full-size vector outlines.', margin, startY + 10);
  if (tiled) text('Match registration crosses and trim only one sheet in each overlap.', margin, startY + 15);
  doc.rect(mm(margin),mm(startY + 24),mm(CALIBRATION_MM),mm(CALIBRATION_MM)).lineWidth(0.8).stroke('#24363f');
  text('100 × 100 mm', margin + 5, startY + 31);
  for (let row=0; row<rows; row++) {
    for (let col=0; col<columns; col++) {
      page(`Tile R${row+1} C${col+1} / ${rows} rows × ${columns} columns / 1:1`, 2 + row * columns + col);
      const left = col * (tileWidth - settings.overlapMm), top = row * (tileHeight - settings.overlapMm);
      doc.save().rect(mm(margin),mm(startY),mm(tileWidth),mm(tileHeight)).clip();
      doc.translate(mm(margin + 1 - left),mm(startY + 1 - top)).scale(PT_PER_MM);
      for (const piece of layout.pieces) {
        doc.save().translate(piece.x,piece.y).lineWidth(0.35);
        doc.dash(2,{ space:1 }).path(piece.sewing).stroke('#172b35').undash();
        doc.path(piece.cut).stroke('#204f62');
        if (piece.grain) doc.path(piece.grain).stroke('#536169');
        if (piece.folds) doc.dash(1,{space:1}).path(piece.folds).stroke('#536169').undash();
        if (piece.marks) doc.path(piece.marks).stroke('#172b35');
        doc.fontSize(3.2).fillColor('#172b35').text(piece.label,piece.labelX,piece.labelY,{lineBreak:false});
        doc.restore();
      }
      doc.restore();
      if (tiled) {
        doc.save().lineWidth(0.45);
        const marks = (length: number, before: boolean, after: boolean) =>
          [before ? settings.overlapMm / 2 : 4, after ? length - settings.overlapMm / 2 : length - 4];
        for (const x of marks(tileWidth,col>0,col+1<columns)) {
          for (const y of marks(tileHeight,row>0,row+1<rows)) {
            const px = mm(margin+x), py = mm(startY+y);
            doc.moveTo(px-3,py).lineTo(px+3,py).moveTo(px,py-3).lineTo(px,py+3).stroke('#8a9ba1');
          }
        }
        doc.restore();
      }
    }
  }
  doc.end();
  return { bytes:await collected, mime:'application/pdf', pages, sheetMm:[sheetWidth,sheetHeight] };
}

export async function renderCadExport(source: ExportSource, settings: ExportSettings): Promise<ExportArtifact> {
  const layout = prepare(source, settings);
  const artifact = settings.format === 'svg' ? svg(source, settings, layout) : await pdf(source, settings, layout);
  if (artifact.bytes.length > MAX_EXPORT_BYTES) throw new CadError('RESOURCE_LIMIT', 'CAD export exceeds the file size limit.');
  return artifact;
}
