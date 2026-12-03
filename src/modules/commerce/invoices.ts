import PDFDocument from 'pdfkit';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { ServiceUnavailableError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { bucketClient, invoiceBucket } from '../identity/storage.js';

const minor=z.string().regex(/^\d+$/);
const invoiceLine=z.object({ description:z.string(),hsn:z.string(),quantity:z.string(),unit:z.string(),
  unitMinor:minor,discountMinor:minor,totalMinor:minor,taxableMinor:minor,rateBps:z.number().nullable(),
  cgstMinor:minor,sgstMinor:minor,igstMinor:minor });
const documentData=z.object({
  number:z.string(),date:z.string(),kind:z.enum(['invoice','credit_note']),
  originalNumber:z.string().nullish(),originalDate:z.string().nullish(),orderNumber:z.string(),
  path:z.string().regex(/^[0-9a-f-]{36}\/[0-9a-f-]{36}\.pdf$/),placeName:z.string(),placeCode:z.string(),
  seller:z.object({ legal_name:z.string(),billing_address:z.string(),gstin:z.string() }),
  billing:z.object({ name:z.string(),address:z.string(),gstin:z.string().nullish() }),
  shipping:z.record(z.string(),z.unknown()),lines:z.array(invoiceLine).min(1),
});

function money(value:string|bigint) {
  const rupees=BigInt(value);
  return (rupees/100n).toLocaleString('en-IN')+'.'+(rupees%100n).toString().padStart(2,'0');
}

function addressParts(address:Record<string,unknown>) {
  return ['recipient','line1','line2','locality','landmark','city','state','pin']
    .flatMap((key)=>typeof address[key]==='string' && address[key] ? [address[key]] : []).join(', ');
}

export async function renderCommerceInvoice(input:unknown) {
  const data=documentData.parse(input);
  const title=data.kind==='invoice' ? 'Tax invoice' : 'Credit note';
  const doc=new PDFDocument({ size:'A4',margin:42,bufferPages:true,
    info:{ Title:title+' '+data.number, Author:data.seller.legal_name,CreationDate:new Date(data.date+'T00:00:00+05:30'),Producer:'TailorPath' } });
  const output=new Promise<Buffer>((resolve,reject)=>{
    const chunks:Buffer[]=[];
    doc.on('data',(chunk:Buffer)=>chunks.push(chunk));
    doc.on('end',()=>resolve(Buffer.concat(chunks)));
    doc.on('error',reject);
  });
  const ink='#172B3D',secondary='#465B6D',border='#C8D4DE',accent='#124E62';
  if (env.COMMERCE_INVOICE_FONT_FILE) doc.registerFont('InvoiceFont',env.COMMERCE_INVOICE_FONT_FILE);
  function font(size:number,emphasis=false) {
    return doc.font(env.COMMERCE_INVOICE_FONT_FILE ? 'InvoiceFont' : emphasis ? 'Helvetica-Bold' : 'Helvetica').fontSize(size);
  }
  const width=doc.page.width-84;
  function header(continued=false) {
    font(10,true).fillColor(accent).text(data.seller.legal_name,42,42,{ width:width/2 });
    font(23,true).fillColor(ink).text(title,42,37,{ width,align:'right' });
    font(10).fillColor(secondary).text(data.number,42,67,{ width,align:'right' });
    font(9).text(data.date,42,82,{ width,align:'right' });
    if (!continued) {
      font(9).text(data.seller.billing_address,42,doc.heightOfString(data.seller.legal_name,{ width:width/2 })+58,{ width:width/2 });
      doc.text('GSTIN '+data.seller.gstin,{ width:width/2 });
      doc.y=Math.max(doc.y,110);
      font(10,true).fillColor(ink).text('Bill to',42,doc.y,{ width });
      font(9).fillColor(secondary).text(data.billing.name+' · '+data.billing.address,{ width });
      if (data.billing.gstin) doc.text('GSTIN '+data.billing.gstin,{ width });
      doc.moveDown(0.7);
      font(10,true).fillColor(ink).text('Ship to',{ width });
      font(9).fillColor(secondary).text(addressParts(data.shipping),{ width });
      doc.moveDown(0.8);
      doc.text('Place of supply   '+data.placeName+' ('+data.placeCode+')',{ width });
      doc.text('Parent order   '+data.orderNumber,{ width });
      if (data.originalNumber) doc.text('Original invoice   '+data.originalNumber+' · '+data.originalDate,{ width });
      doc.moveDown();
    } else doc.y=110;
    const top=doc.y;
    doc.rect(42,top,width,23).fill('#EAF2F6');
    font(9,true).fillColor(ink).text('Description and classification',50,top+7,{ width:300 });
    doc.text('Line total (INR)',380,top+7,{ width:164,align:'right' });
    doc.y=top+30;
  }
  header();
  const keys=['taxableMinor','cgstMinor','sgstMinor','igstMinor','totalMinor'] as const;
  const totals={ taxableMinor:0n,cgstMinor:0n,sgstMinor:0n,igstMinor:0n,totalMinor:0n };
  for(const line of data.lines) {
    const description=line.description;
    const classification='HSN/SAC '+line.hsn+'   ·   '+line.quantity+' '+line.unit+'   ·   Unit '+money(line.unitMinor)+' INR';
    const amounts='Discount '+money(line.discountMinor)+'   ·   Taxable '+money(line.taxableMinor)+'   ·   CGST '+money(line.cgstMinor)
      +'   ·   SGST '+money(line.sgstMinor)+'   ·   IGST '+money(line.igstMinor);
    const height=font(10,true).heightOfString(description,{ width:379 })+
      font(8).heightOfString(classification,{ width:width-16 })+font(8).heightOfString(amounts,{ width:width-16 })+20;
    if (doc.y+height>doc.page.height-73) { doc.addPage();header(true); }
    const top=doc.y;
    font(10,true).fillColor(ink).text(description,50,top,{ width:379 });
    const next=doc.y+2;
    font(10,true).text(money(line.totalMinor),440,top,{ width:104,align:'right' });
    font(8).fillColor(secondary).text(classification,50,next,{ width:width-16 }).text(amounts,{ width:width-16 });
    doc.moveTo(42,doc.y+4).lineTo(42+width,doc.y+4).strokeColor(border).stroke();
    doc.y+=11;
    for (const field of keys) totals[field]+=BigInt(line[field]);
  }
  if (doc.y+122>doc.page.height-73) { doc.addPage();header(true); }
  const captions=['Taxable value','CGST','SGST','IGST','Total (INR)'];
  doc.y+=12;
  keys.forEach((key,index)=>{
    const top=doc.y;
    font(index===4 ? 13 : 9,index===4).fillColor(ink).text(captions[index]!,305,top,{ width:140 });
    doc.text(money(totals[key]),445,top,{ width:99,align:'right' });
    doc.y+=4;
  });
  const pages=doc.bufferedPageRange();
  for(let i=0;i<pages.count;i++) {
    doc.switchToPage(i);
    font(8).fillColor(secondary).text(data.number+'   ·   '+(i+1)+' / '+pages.count,42,doc.page.height-73,{ width,align:'right',lineBreak:false });
  }
  doc.end();
  return output;
}

function storage() {
  return bucketClient(invoiceBucket);
}

export async function invoiceDownload(path:string) {
  const expiresIn=60;
  const { data,error }=await storage().createSignedUrl(path,expiresIn,{ download:true });
  if (error || !data) throw new ServiceUnavailableError('Invoice download is temporarily unavailable.');
  return { url:data.signedUrl,expiresIn };
}

export async function publishInvoice(db:DatabaseClient,id:string) {
  const result=(await db.query<{ data:unknown }>('SELECT public.commerce_invoice_job($1) AS data',[id])).rows[0]?.data;
  if (!result) return;
  const document=documentData.parse(result);
  const bytes=await renderCommerceInvoice(document);
  const bucket=storage();
  const { error }=await bucket.upload(document.path,bytes,{ contentType:'application/pdf',cacheControl:'0',upsert:false });
  if (error) {
    // Recover an upload whose success was lost before its database update.
    if (!await bucket.exists(document.path).then(({data,error})=>data===true && !error)) {
      throw new ServiceUnavailableError('The invoice could not be stored.');
    }
  }
  await db.query('SELECT public.commerce_invoice_completed($1)',[id]);
}
