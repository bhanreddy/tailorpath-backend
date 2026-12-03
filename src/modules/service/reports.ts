import PDFDocument from 'pdfkit';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { ServiceUnavailableError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { bucketClient,invoiceBucket } from '../identity/storage.js';

const minor=z.string().regex(/^\d+$/);
const summary=z.object({ reference:z.string(),serviceName:z.string(),date:z.string(),machineBrand:z.string(),machineModel:z.string().nullable(),
  technician:z.string(),reportedIssue:z.string(),notes:z.string(),outcome:z.string(),findings:z.array(z.string()),
  quote:z.object({ version:z.number(),taxMinor:minor,totalMinor:minor,creditMinor:minor,discountMinor:minor,
    lines:z.array(z.object({ description:z.string(),kind:z.string(),quantity:z.number(),unitMinor:minor,lineMinor:minor })) }).nullable(),
  warranty:z.object({code:z.string(),expires:z.string(),coverage:z.string()}).nullable(),
  payments:z.array(z.object({purpose:z.string(),status:z.string(),reference:z.string(),paidMinor:minor,refundedMinor:minor})),
});
function inr(value:string) {
  const units=BigInt(value);
  return (units/100n).toLocaleString('en-IN')+'.'+(units%100n).toString().padStart(2,'0')+' INR';
}
const label=(value:string)=>value.replaceAll('_',' ').replace(/^./,(first)=>first.toUpperCase());
const time=(value:string)=>new Date(value).toLocaleDateString('en-IN',{ timeZone:'Asia/Kolkata',day:'numeric',month:'long',year:'numeric' });

export async function renderServiceReport(raw:unknown) {
  const r=summary.parse(raw);
  const doc=new PDFDocument({ size:'A4',margin:49,bufferPages:true,
    info:{ Title:'Service completion record '+r.reference,Author:'TailorPath',CreationDate:new Date(r.date) } });
  const result=new Promise<Buffer>((resolve,reject)=>{
    const chunks:Buffer[]=[];
    doc.on('data',(value:Buffer)=>chunks.push(value));
    doc.on('end',()=>resolve(Buffer.concat(chunks)));
    doc.on('error',reject);
  });
  const ink='#182B38',muted='#455966',accent='#126B64';
  if(env.COMMERCE_INVOICE_FONT_FILE) doc.registerFont('ServiceDocument',env.COMMERCE_INVOICE_FONT_FILE);
  const font=(size:number,bold=false)=>doc.font(env.COMMERCE_INVOICE_FONT_FILE?'ServiceDocument':bold?'Helvetica-Bold':'Helvetica').fontSize(size);
  const width=doc.page.width-98;
  function heading(value:string) {
    if(doc.y>doc.page.height-115) doc.addPage();
    doc.moveDown(1);
    font(13,true).fillColor(accent).text(value,49,doc.y,{width});
    doc.moveDown(.45);
  }
  function line(value:string) {font(10).fillColor(ink).text(value,49,doc.y,{width,lineGap:3});}
  font(12,true).fillColor(accent).text('TailorPath',49,48,{width});
  font(24,true).fillColor(ink).text('Service completion record',49,69,{width});
  font(10).fillColor(muted).text(r.reference+'  /  '+time(r.date),49,104,{width});
  heading('Visit details');
  line(r.serviceName+' · '+[r.machineBrand,r.machineModel].filter(Boolean).join(' '));
  line('Technician   '+r.technician);
  line('Reported issue   '+r.reportedIssue);
  heading('Inspection and repair');
  for(const finding of r.findings) line(finding);
  line('Outcome   '+label(r.outcome));
  line(r.notes);
  if(r.quote) {
    heading('Approved quotation · Version '+r.quote.version);
    for(const entry of r.quote.lines) line(entry.description+' · '+entry.quantity+' × '+inr(entry.unitMinor)+' · '+inr(entry.lineMinor));
    line('Visit credit   '+inr(r.quote.creditMinor)+'   ·   Discount   '+inr(r.quote.discountMinor));
    line('Tax included   '+inr(r.quote.taxMinor)+'   ·   Repair amount   '+inr(r.quote.totalMinor));
  }
  heading('Payment record');
  if(!r.payments.length) line('No service payment collected.');
  for(const payment of r.payments) {
    line(payment.reference+' · '+label(payment.purpose)+' · '+label(payment.status)+' · '+inr(payment.paidMinor));
    if(payment.refundedMinor!=='0') line('Refunded   '+inr(payment.refundedMinor));
  }
  if(r.warranty) {
    heading('Service warranty');
    line(r.warranty.code+' · Expires '+time(r.warranty.expires));
    line(r.warranty.coverage);
  }
  const pages=doc.bufferedPageRange();
  for(let page=0;page<pages.count;page++){
    doc.switchToPage(page);
    font(8).fillColor(muted).text(r.reference+'   ·   '+(page+1)+' / '+pages.count,49,doc.page.height-62,{width,align:'right',lineBreak:false});
  }
  doc.end();
  return result;
}

export async function publishServiceReport(db:DatabaseClient,id:string) {
  const {rows}=await db.query<{data:unknown}>('SELECT public.service_report_job($1) AS data',[id]);
  if(!rows[0]?.data) return;
  const input=rows[0].data;
  const {path}=z.object({path:z.string().regex(/^service\/[a-f0-9-]{36}\/[a-f0-9-]{36}\.pdf$/)}).parse(input);
  const bucket=bucketClient(invoiceBucket);
  const file=await renderServiceReport(input);
  const {error}=await bucket.upload(path,file,{contentType:'application/pdf',upsert:false,cacheControl:'0'});
  if(error && !await bucket.exists(path).then((answer)=>answer.data===true && !answer.error)) {
    throw new ServiceUnavailableError('Private service report storage is unavailable.');
  }
  await db.query('SELECT public.service_report_published($1)',[id]);
}
