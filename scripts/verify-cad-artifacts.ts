import { mkdir, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { performance } from 'node:perf_hooks';
import { REFERENCE_INPUT, planMarker, referencePattern, type FabricSpecification } from '../src/modules/cad/engine/index.js';
import { exportSettings, renderCadExport } from '../src/modules/cad/exports/render.js';

const output = process.argv[2];
if (!output) throw new Error('Pass an output directory for CAD verification artifacts.');
await mkdir(output, { recursive:true });
const document=referencePattern.createSession().generate(REFERENCE_INPUT).document;
const source={document,revisionId:'1ee163ee-d0d7-4248-994d-403899d63219',checksum:'a'.repeat(64),savedAt:'2026-11-29T00:00:00Z'};
for (const format of ['svg','pdf_full_scale','pdf_a4_tiled','pdf_a3_tiled','pdf_plotter'] as const) {
  const artifact=await renderCadExport(source,exportSettings.parse({format,...(format==='pdf_plotter'?{paper:{widthMm:610,heightMm:914}}:{})}));
  const name=format+(format==='svg'?'.svg':'.pdf');
  await writeFile(resolve(output,name),artifact.bytes);
  console.log(JSON.stringify({artifact:name,bytes:artifact.bytes.length,pages:artifact.pages,sheetMm:artifact.sheetMm}));
}
for (const widthMm of [320,200,110]) {
  const fabric:FabricSpecification={material:'main',widthMm,selvageMm:10,spacingMm:5,endMarginMm:5,directional:true,fold:'open'};
  for (const improve of [false,true]) {
    const result=planMarker(document,fabric,{seed:42,improve});
    for (let i=0;i<20;i++) planMarker(document,fabric,{seed:42,improve});
    const timing=Array.from({length:200},()=>{
      const start=performance.now();
      planMarker(document,fabric,{seed:42,improve});
      return performance.now()-start;
    }).sort((a,b)=>a-b);
    console.log(JSON.stringify({
      widthMm,improve,valid:result.valid,lengthMm:result.requiredLengthMm,
      utilizationPercent:100*result.utilization,unplaced:result.unplaced.length,
      candidates:result.attempted,p50ms:timing[99],p95ms:timing[189],
    }));
  }
}
