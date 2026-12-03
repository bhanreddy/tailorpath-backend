import PDFDocument from 'pdfkit';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { ServiceUnavailableError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { bucketClient,invoiceBucket } from '../identity/storage.js';

const money=z.string().regex(/^\d+$/);
const payment=z.object({ amountMinor:money,method:z.string(),reference:z.string().nullable(),date:z.string() });
const document=z.object({
  number:z.string(),business:z.string(),city:z.string(),pin:z.string(),orderNumber:z.string(),customer:z.string(),issuedAt:z.string(),dueAt:z.string(),
  kind:z.enum(['payment_receipt','order_statement','final_bill']),totalMinor:money,taxMinor:money,recordedMinor:money,outstandingMinor:money,
  lines:z.array(z.object({description:z.string(),quantity:z.number(),totalMinor:money,baseMinor:money,additionsMinor:money,discountMinor:money})),
  payments:z.array(payment.extend({reversedAt:z.string().nullable()})),receipt:payment.nullable(),
});
const titles={payment_receipt:'Payment receipt',order_statement:'Tailoring order statement',final_bill:'Final tailoring bill'};
function inr(value:string) {
  const minor=BigInt(value);
  return (minor/100n).toLocaleString('en-IN')+'.'+String(minor%100n).padStart(2,'0')+' INR';
}
const day=(value:string)=>new Date(value).toLocaleDateString('en-IN',{timeZone:'Asia/Kolkata',day:'numeric',month:'short',year:'numeric'});

export async function renderStudioDocument(raw:unknown) {
  const data=document.parse(raw);
  const title=titles[data.kind];
  const doc=new PDFDocument({size:'A4',margin:52,bufferPages:true,
    info:{Title:title+' '+data.number,Author:'TailorPath',CreationDate:new Date(data.issuedAt)}});
  const file=new Promise<Buffer>((resolve,reject)=>{
    const chunks:Buffer[]=[];
    doc.on('data',(chunk:Buffer)=>chunks.push(chunk));
    doc.on('end',()=>resolve(Buffer.concat(chunks)));
    doc.on('error',reject);
  });
  const configured=env.COMMERCE_INVOICE_FONT_FILE;
  if(configured) doc.registerFont('StudioText',configured);
  const font=(size:number,bold=false)=>doc.font(configured?'StudioText':bold?'Helvetica-Bold':'Helvetica').fontSize(size);
  const width=doc.page.width-104;
  const write=(text:string,size=10,color='#263947',bold=false)=>font(size,bold).fillColor(color).text(text,52,doc.y,{width,lineGap:3});
  const heading=(text:string)=>{
    if(doc.y>doc.page.height-118) doc.addPage();
    doc.moveDown(.8);write(text,13,'#126B64',true);doc.moveDown(.25);
  };
  write(data.business,13,'#126B64',true);
  write(data.city+'  '+data.pin,10,'#52616B');doc.moveDown(1);
  write(title,24,'#182B38',true);
  write(data.number+'  /  '+day(data.issuedAt),10,'#52616B');
  heading('Order details');
  write('Order  '+data.orderNumber);
  write('Customer  '+data.customer);
  write('Delivery due  '+day(data.dueAt));
  if(data.receipt) {
    heading('Recorded payment');
    write(inr(data.receipt.amountMinor),19,'#182B38',true);
    write(data.receipt.method.toUpperCase()+'  /  '+day(data.receipt.date));
    if(data.receipt.reference) write('Reference  '+data.receipt.reference);
  } else {
    heading('Garments and charges');
    for(const line of data.lines) {
      write(line.description+'  /  '+line.quantity+' × '+inr(line.baseMinor)+'  /  '+inr(line.totalMinor));
      if(line.additionsMinor!=='0'||line.discountMinor!=='0') write('Additions '+inr(line.additionsMinor)+'  /  Discount '+inr(line.discountMinor),9,'#52616B');
    }
    heading('Payment history');
    for(const entry of data.payments) write(day(entry.date)+'  /  '+entry.method+'  /  '+inr(entry.amountMinor)+(entry.reversedAt?'  /  Reversed':''));
    if(!data.payments.length) write('No instalments recorded.');
  }
  heading('Balance at issue');
  write('Order total  '+inr(data.totalMinor));
  if(data.taxMinor!=='0') write('Configured tax included in price  '+inr(data.taxMinor));
  write('Payments recorded  '+inr(data.recordedMinor));
  write('Outstanding  '+inr(data.outstandingMinor),13,'#182B38',true);
  doc.moveDown(1.6);
  write('Operational business record. Tax invoice status has not been verified.',9,'#52616B');
  const pages=doc.bufferedPageRange();
  for(let index=0;index<pages.count;index++){
    doc.switchToPage(index);
    font(8).fillColor('#52616B').text(data.number+'  /  '+(index+1)+' of '+pages.count,52,doc.page.height-65,{width,align:'right',lineBreak:false});
  }
  doc.end();
  return file;
}

export async function publishStudioDocument(db:DatabaseClient,id:string) {
  const {rows}=await db.query<{data:unknown}>('SELECT public.studio_document_job($1) AS data',[id]);
  const raw=rows[0]?.data;
  if(!raw) return;
  const {path}=z.object({path:z.string().regex(/^studio\/[a-f0-9-]{36}\/[a-f0-9-]{36}\.pdf$/)}).parse(raw);
  const bucket=bucketClient(invoiceBucket);
  const file=await renderStudioDocument(raw);
  const {error}=await bucket.upload(path,file,{contentType:'application/pdf',upsert:false,cacheControl:'0'});
  if(error && !await bucket.exists(path).then(({data,error})=>data===true&&!error)) {
    throw new ServiceUnavailableError('Private Studio document storage is unavailable.');
  }
  await db.query('SELECT public.studio_document_published($1)',[id]);
}
