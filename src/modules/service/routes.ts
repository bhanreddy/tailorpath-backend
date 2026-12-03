import { randomUUID } from 'node:crypto';
import { Router } from 'express';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { ConflictError,NotFoundError,ServiceUnavailableError,ValidationError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { configuredRazorpay,verifyCheckoutPayment } from '../commerce/payments.js';
import { invoiceDownload } from '../commerce/invoices.js';
import { id,page,pagination,record,result,route,routeAuthentication } from '../identity/http.js';
import { bucketClient,deleteObject,repairBucket,uploadObject,validateFile } from '../identity/storage.js';
import { marketMutation } from '../marketplace/repository.js';
import { appointmentQuery,bookingAction,calendar,exactMoment,feedback,inspection,minor,newBooking,pin,quoteAnswer,saveMachine,settings,submitQuote,text,workAction } from './contracts.js';

const key=(header:string|undefined)=>id.parse(header);
const available=()=>env.SERVICE_BOOKINGS_ENABLED==='true';
const provider=()=>env.SERVICE_ONLINE_PAYMENT_ENABLED==='true' ? configuredRazorpay() : null;
const list=pagination.extend({ status:z.string().regex(/^[a-z_]{1,28}$/).optional() });
const bookingList=list.extend({ machineId:id.optional() });
const persona=['customer','technician','admin'] as const;
const bookingRows=`SELECT b.id,b.booking_number AS reference,b.status,b.scheduled_start_at AS start,b.machine_brand AS "machineBrand",
 b.machine_model AS "machineModel",b.service_pin_code AS pin,s.name AS "serviceName",b.created_at FROM public.service_bookings b
 JOIN public.services s ON s.id=b.service_id`;
const scopePredicate={
  customer:'b.customer_id=$1',
  technician:`EXISTS(SELECT 1 FROM public.service_appointments a JOIN public.technicians t ON t.id=a.technician_id WHERE a.booking_id=b.id
    AND t.user_id=$1 AND public.service_can_work($1,t.id) AND a.status IN ('offered','scheduled','in_progress','completed','no_show')
    AND a.id=(SELECT recent.id FROM public.service_appointments recent WHERE recent.booking_id=b.id ORDER BY recent.created_at DESC,recent.id DESC LIMIT 1))`,
  admin:'$1::uuid IS NOT NULL',
};
const listPath={ customer:'/services/bookings',technician:'/technician/jobs',admin:'/admin/service-bookings' };
const serviceProjection=`SELECT s.id,s.slug,s.name,s.description,s.machine_class AS "machineClass",s.estimated_duration_mins AS minutes,
 s.warranty_days AS "warrantyDays",s.supported_brands AS brands,s.service_policy->'includes' AS includes,s.service_policy->'excludes' AS excludes,
 s.service_policy->>'payment' AS "paymentPolicy",c.id AS "categoryId",c.name AS category FROM public.services s
 JOIN public.service_categories c ON c.id=s.category_id AND c.is_active`;
const earnings=`SELECT s.id,s.settlement_number,s.status,s.gross_minor::text AS "grossMinor",s.deductions_minor::text AS "deductionsMinor",
 s.net_payout_minor::text AS "payableMinor",x.booking_id,x.terms->>'refundMinor' AS "refundMinor",x.terms->>'partsMinor' AS "partsMinor"
 FROM public.settlements s JOIN public.service_settlement_details x ON x.settlement_id=s.id`;
async function modify(db:DatabaseClient,query:string,params:readonly unknown[]) {
  try { return await marketMutation(db,query,params); }
  catch(e) {
    if ((e as {code?:string}).code==='TP503') throw new ServiceUnavailableError('Online service payment is unavailable.');
    throw e;
  }
}

export function createServiceRouter(authenticate:ReturnType<typeof createAuthenticateMiddleware>,db?:DatabaseClient|null) {
  const router=Router();
  routeAuthentication.set(router,authenticate());
  route(router,db,{ method:'get',path:'/services/capabilities',title:'Service booking availability',tag:'Services',guest:true },
    ()=>({ bookings:available(),online:!!provider() }));
  route(router,db,{ method:'get',path:'/services/categories',title:'Read service categories',tag:'Services',guest:true,query:pagination,publicMaxAge:60 },
    ({ db,query })=>page(db,`SELECT c.id,c.slug,c.name,c.description,c.icon_name FROM public.service_categories c
      WHERE c.is_active AND EXISTS(SELECT 1 FROM public.services s WHERE s.category_id=c.id AND s.is_active)
      AND ($1::uuid IS NULL OR (c.sort_order,c.id)>(SELECT sort_order,id FROM public.service_categories WHERE id=$1))
      ORDER BY c.sort_order,c.id LIMIT $2`,[query.cursor ?? null],query.limit));
  route(router,db,{ method:'get',path:'/services/catalog',title:'Read configured sewing machine services',tag:'Services',guest:true,
    query:pagination.extend({ categoryId:id.optional() }),publicMaxAge:60 },
    ({ db,query })=>page(db,`${serviceProjection} WHERE s.is_active AND ($1::uuid IS NULL OR s.category_id=$1)
      AND ($2::uuid IS NULL OR s.id>$2) ORDER BY s.id LIMIT $3`,[query.categoryId ?? null,query.cursor ?? null],query.limit));
  route(router,db,{ method:'get',path:'/services/catalog/:id',title:'Read a sewing machine service and included tasks',tag:'Services',guest:true,publicMaxAge:60 },
    ({ db,params })=>record(db,`${serviceProjection} WHERE s.is_active AND s.id=$1`,[params.id]));
  route(router,db,{ method:'get',path:'/services/technicians',title:'Read approved professional profiles serving an exact PIN',tag:'Services',guest:true,
    query:pagination.extend({pin}),publicMaxAge:60 },({ db,query })=>page(db,`SELECT t.id,t.display_name,t.bio,t.experience_years,t.languages,
    t.rating_avg::text AS rating,t.rating_count,t.completed_jobs_count FROM public.technicians t
    JOIN public.technician_service_areas a ON a.technician_id=t.id AND a.pin_code=$1 AND a.is_active
    WHERE public.service_can_work(t.user_id,t.id) AND ($2::uuid IS NULL OR t.id>$2) ORDER BY t.id LIMIT $3`,[query.pin,query.cursor ?? null],query.limit));
  route(router,db,{ method:'get',path:'/services/machine-models',title:'Read published machine models from marketplace catalog',tag:'Services',
    guest:true,query:pagination.extend({ search:z.string().trim().max(80).optional() }),publicMaxAge:60 },
  ({ db,query })=>page(db,`SELECT p.id,p.title,p.model_number,p.manufacturer,c.slug AS category FROM public.products p
     JOIN public.categories c ON c.id=p.category_id WHERE p.moderation_status='published'
     AND c.slug IN ('domestic-machines','industrial-machines','embroidery-machines','overlock-machines','sewing-machines')
     AND ($1::uuid IS NULL OR p.id>$1) AND ($2::text IS NULL OR p.title ILIKE '%'||$2||'%' OR p.model_number ILIKE '%'||$2||'%')
     ORDER BY p.id LIMIT $3`,[query.cursor ?? null,query.search ?? null],query.limit));
  route(router,db,{ method:'get',path:'/services/catalog/:id/appointments',title:'Find available visits using an owned service address',tag:'Scheduling',
    query:appointmentQuery,sensitive:true },
    ({ db,auth,params,query })=>result(db,'SELECT public.service_booking_options($1,$2,$3,$4,$5,$6) AS data',
      [auth.userId,params.id,query.addressId,query.brand,query.machineClass,query.day]));
  route(router,db,{ method:'get',path:'/services/machines',title:'Read your machine profiles',tag:'Services',query:pagination },
    ({ db,auth,query })=>page(db,`SELECT id,product_id,nickname,brand,model,machine_class,purchased_on,serial_number,warranty_note
      FROM public.service_machines WHERE customer_id=$1 AND archived_at IS NULL AND ($2::uuid IS NULL OR id>$2) ORDER BY id LIMIT $3`,
      [auth.userId,query.cursor ?? null],query.limit));
  route(router,db,{ method:'post',path:'/services/machines',title:'Save your machine profile',tag:'Services',body:saveMachine },
    ({ db,auth,body })=>modify(db,'SELECT public.service_save_machine($1,NULL,$2) AS data',[auth.userId,body]));
  route(router,db,{ method:'patch',path:'/services/machines/:id',title:'Edit an owned machine profile',tag:'Services',body:saveMachine },
    ({ db,auth,params,body })=>modify(db,'SELECT public.service_save_machine($1,$2,$3) AS data',[auth.userId,params.id,body]));
  route(router,db,{ method:'delete',path:'/services/machines/:id',title:'Archive your machine profile',tag:'Services' },
    ({ db,auth,params })=>modify(db,"SELECT public.service_save_machine($1,$2,'{}') AS data",[auth.userId,params.id]));
  route(router,db,{ method:'post',path:'/services/bookings',title:'Place a service booking and hold an appointment',tag:'Scheduling',
    idempotency:true,status:201,body:newBooking },
  ({ db,auth,request,body,requestId })=>{
    if (!available()) throw new ServiceUnavailableError('Service bookings are currently unavailable.');
    return modify(db,'SELECT public.service_create_booking($1,$2,$3,$4,$5) AS data',[auth.userId,key(request.header('Idempotency-Key')),body,!!provider(),requestId]);
  });
  for(const role of persona) {
    const perm=role==='admin'?'service.operations':undefined;
    route(router,db,{ method:'get',path:listPath[role],title:`List scoped service bookings for ${role}`,tag:'Scheduling',permission:perm,query:bookingList },
      ({ db,auth,query })=>page(db,`${bookingRows} WHERE b.pricing_snapshot IS NOT NULL AND ${scopePredicate[role]}
       AND ($2::uuid IS NULL OR b.id>$2) AND ($3::text IS NULL OR b.status=$3)
       AND ($4::uuid IS NULL OR b.machine_id=$4) ORDER BY b.id LIMIT $5`,
       [auth.userId,query.cursor ?? null,query.status ?? null,query.machineId ?? null],query.limit));
    route(router,db,{ method:'get',path:listPath[role]+'/:id',title:`Read service booking for ${role}`,tag:'Scheduling',permission:perm },
      async({ db,auth,params })=>{
        const found=await result(db,'SELECT public.service_booking_view($1,$2,$3) AS data',[auth.userId,params.id,role]);
        const checkout=role==='customer' ? provider() : null;
        return checkout && found && typeof found==='object' ? { ...found,razorpayKey:checkout.publicKey } : found;
      });
    route(router,db,{ method:'post',path:listPath[role]+'/:id/actions',title:`Apply a guarded appointment transition for ${role}`,
      tag:'Scheduling',permission:perm,body:bookingAction },
    ({ db,auth,params,body,requestId })=>modify(db,'SELECT public.service_booking_action($1,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,body.action,body,requestId]));
    route(router,db,{ method:'get',path:listPath[role]+'/:id/evidence',title:'Read private service-photo metadata',tag:'Service evidence',permission:perm,query:pagination },
      async({ db,auth,params,query })=>{
        const booking=z.object({appointmentStatus:z.string().nullish()}).parse(await result(db,
          'SELECT public.service_booking_view($1,$2,$3) AS data',[auth.userId,params.id,role]));
        if(role==='technician' && booking.appointmentStatus==='offered') throw new NotFoundError();
        return page(db,`SELECT id,kind,content_type,created_at FROM public.service_evidence WHERE booking_id=$1
          AND ($2::uuid IS NULL OR id>$2) ORDER BY id LIMIT $3`,[params.id,query.cursor ?? null],query.limit);
      });
    route(router,db,{ method:'get',path:listPath[role]+'/:id/evidence/:evidenceId',title:'Get a short-lived link to a service photo',tag:'Service evidence',permission:perm,sensitive:true },
      async({ db,auth,params })=>{
        const booking=z.object({appointmentStatus:z.string().nullish()}).parse(await result(db,
          'SELECT public.service_booking_view($1,$2,$3) AS data',[auth.userId,params.id,role]));
        if(role==='technician' && booking.appointmentStatus==='offered') throw new NotFoundError();
        const evidence=await record(db,'SELECT path FROM public.service_evidence WHERE id=$1 AND booking_id=$2',[params.evidenceId,params.id]);
        const {data,error}=await bucketClient(repairBucket).createSignedUrl(z.string().parse(evidence.path),60);
        if(error || !data) throw new ServiceUnavailableError('Service evidence could not be opened.');
        return {url:data.signedUrl,expiresIn:60};
      });
    if(role!=='admin') route(router,db,{ method:'post',path:listPath[role]+'/:id/evidence',title:'Attach a private service photograph',tag:'Service evidence',
      raw:'document',query:z.strictObject({kind:z.enum(role==='customer'?['issue','dispute']:['inspection','completion'])}) },
      async({ db,auth,params,query,request,requestId })=>{
        const booking=z.object({appointmentStatus:z.string().nullish()}).parse(await result(db,
          'SELECT public.service_booking_view($1,$2,$3) AS data',[auth.userId,params.id,role]));
        if(role==='technician' && booking.appointmentStatus!=='in_progress') throw new NotFoundError();
        const file=validateFile(request,repairBucket);
        if(file.contentType!=='image/jpeg' && file.contentType!=='image/png') throw new ValidationError([{path:'file',message:'Select a JPEG or PNG photo.'}]);
        const evidence=randomUUID(), path=params.id+'/'+evidence;
        await uploadObject(repairBucket,path,file);
        try { return await modify(db,'SELECT public.service_record_evidence($1,$2,$3,$4,$5,$6) AS data',
          [auth.userId,params.id,evidence,query.kind,file.contentType,requestId]); }
        catch(error) { await deleteObject(repairBucket,path);throw error; }
      });
  }
  route(router,db,{ method:'post',path:'/services/bookings/:id/arrival-code',title:'Issue a limited arrival confirmation code to the buyer',tag:'Service visits',sensitive:true },
    ({ db,auth,params })=>modify(db,'SELECT public.service_arrival_code($1,$2) AS data',[auth.userId,params.id]));
  route(router,db,{ method:'post',path:'/technician/jobs/:id/arrival',title:'Verify the buyer’s arrival code as the assigned technician',tag:'Service visits',
    body:z.strictObject({code:z.string().regex(/^\d{6}$/)}),sensitive:true },
    async({ db,auth,params,body,requestId })=>{
      const checked=z.object({ valid:z.boolean() }).passthrough().parse(await modify(db,
        'SELECT public.service_verify_arrival($1,$2,$3,NULL,$4) AS data',[auth.userId,params.id,body.code,requestId]));
      if (!checked.valid) throw new ConflictError('That code is invalid or expired. Ask the customer for a current code.');
      return checked;
    });
  route(router,db,{ method:'post',path:'/admin/service-bookings/:id/arrival-override',title:'Record an audited alternative arrival verification',tag:'Service visits',
    body:z.strictObject({ reason:text }),permission:'service.operations',sensitive:true },
    ({ db,auth,params,body,requestId })=>modify(db,'SELECT public.service_verify_arrival($1,$2,NULL,$3,$4) AS data',[auth.userId,params.id,body.reason,requestId]));
  route(router,db,{ method:'post',path:'/technician/jobs/:id/inspection',title:'Record one inspection for the active visit',tag:'Service visits',body:inspection },
    ({ db,auth,params,body,requestId })=>modify(db,'SELECT public.service_record_inspection($1,$2,$3,$4) AS data',[auth.userId,params.id,body,requestId]));
  route(router,db,{ method:'get',path:'/technician/jobs/:id/parts',title:'Read approved parts stocked for the assigned technician',tag:'Service parts',query:pagination },
  async({ db,auth,params,query })=>{
    await result(db,"SELECT public.service_booking_view($1,$2,'technician') AS data",[auth.userId,params.id]);
    return page(db,`SELECT m.id,a.data->>'name' AS name,a.data->>'unitMinor' AS "unitMinor",a.data->>'available' AS available
     FROM public.service_compatible_stock m JOIN public.technicians t ON t.user_id=$1
     CROSS JOIN LATERAL (SELECT public.service_part_stock($2,m.id,t.id) AS data OFFSET 0) a
     WHERE m.active AND a.data IS NOT NULL AND ($3::uuid IS NULL OR m.id>$3) ORDER BY m.id LIMIT $4`,
    [auth.userId,params.id,query.cursor ?? null],query.limit);
  });
  route(router,db,{ method:'post',path:'/technician/jobs/:id/quotes',title:'Submit an immutable service quotation version',tag:'Service quotations',
    body:submitQuote,idempotency:true },
  ({ db,auth,params,body,request,requestId })=>modify(db,'SELECT public.service_submit_quote($1,$2,$3,$4,$5) AS data',
    [auth.userId,params.id,key(request.header('Idempotency-Key')),body,requestId]));
  route(router,db,{ method:'post',path:'/services/bookings/:id/quotes/:quoteId',title:'Approve exact quoted charges or respond to a quotation',
    tag:'Service quotations',body:quoteAnswer,idempotency:true },
  ({ db,auth,params,body,request,requestId })=>modify(db,'SELECT public.service_respond_quote($1,$2,$3,$4,$5,$6,$7) AS data',
    [auth.userId,params.id,params.quoteId,key(request.header('Idempotency-Key')),body,!!provider(),requestId]));
  for(const who of ['customer','technician'] as const) {
    route(router,db,{ method:'post',path:listPath[who]+'/:id/work',title:'Advance an authorised repair or confirm completion',
      tag:'Service visits',body:workAction },({ db,auth,params,body,requestId })=>modify(db,'SELECT public.service_work_action($1,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,body.action,body,requestId]));
  }
  route(router,db,{ method:'post',path:'/services/bookings/:id/payments/:paymentId/verify',title:'Verify or recover a service payment through Razorpay',
    tag:'Service payments',sensitive:true,body:z.strictObject({ callback:z.strictObject({
      paymentId:z.string().regex(/^pay_[A-Za-z0-9]+$/),signature:z.string().length(64),
    }).optional() }) },
  async({ db,auth,params,body })=>{
    const checkout=provider();
    if (!checkout) throw new ServiceUnavailableError('Online service payment is unavailable.');
    const found=await record(db,`SELECT p.provider_order_id FROM public.service_payment_purposes x
      JOIN public.service_bookings b ON b.id=x.booking_id JOIN public.payments p ON p.id=x.payment_id
      WHERE b.customer_id=$1 AND x.booking_id=$2 AND p.id=$3`,[auth.userId,params.id,params.paymentId]);
    if (typeof found.provider_order_id!=='string') throw new ConflictError('The payment order is still being prepared.');
    return verifyCheckoutPayment(db,checkout,found.provider_order_id,body.callback);
  });
  route(router,db,{ method:'post',path:'/services/bookings/:id/warranty',title:'Request warranty coverage for an eligible repair',
    tag:'Service warranty',body:z.strictObject({ reason:text }),idempotency:true },
  ({ db,auth,params,body,request,requestId })=>modify(db,'SELECT public.service_warranty_action($1,$2,$3,$4,$5) AS data',
    [auth.userId,params.id,key(request.header('Idempotency-Key')),{ ...body,action:'request' },requestId]));
  route(router,db,{ method:'post',path:'/admin/service-warranty/:id',title:'Review or schedule a no-fee warranty visit',
    tag:'Service warranty',permission:'service.operations',idempotency:true,body:z.discriminatedUnion('action',[
      z.strictObject({ action:z.enum(['approve','reject']),reason:text }),
      z.strictObject({ action:z.literal('schedule'),reason:text,start:exactMoment,technicianId:id.optional() }),
    ]) },({ db,auth,params,body,request,requestId })=>modify(db,'SELECT public.service_warranty_action($1,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,key(request.header('Idempotency-Key')),body,requestId]));
  route(router,db,{ method:'post',path:'/services/bookings/:id/feedback',title:'Record a verified review or a service dispute',
    tag:'Services',body:feedback,idempotency:true },({ db,auth,params,body,request,requestId })=>modify(db,
    'SELECT public.service_customer_feedback($1,$2,$3,$4,$5) AS data',[auth.userId,params.id,key(request.header('Idempotency-Key')),body,requestId]));
  route(router,db,{ method:'post',path:'/technician/calendar',title:'Manage your dated and weekly availability or breaks',tag:'Scheduling',body:calendar },
    ({ db,auth,body,requestId })=>modify(db,'SELECT public.service_save_calendar($1,$2,$3) AS data',[auth.userId,body,requestId]));
  route(router,db,{ method:'get',path:'/technician/calendar',title:'Read your availability, blocks and upcoming visits',tag:'Scheduling' },
    ({ db,auth })=>record(db,`SELECT t.id,
     COALESCE((SELECT jsonb_agg(to_jsonb(w)) FROM (SELECT id,slot_date,weekday,start_time,end_time,is_available FROM public.technician_availability
       WHERE technician_id=t.id AND (slot_date IS NULL OR slot_date>=current_date) ORDER BY slot_date NULLS FIRST,start_time LIMIT 50) w),'[]') AS windows,
     COALESCE((SELECT jsonb_agg(to_jsonb(b)) FROM (SELECT id,lower(period) AS start,upper(period) AS "end",reason FROM public.service_calendar_blocks
       WHERE technician_id=t.id AND upper(period)>now() ORDER BY lower(period) LIMIT 30) b),'[]') AS blocks,
     COALESCE((SELECT jsonb_agg(to_jsonb(a)) FROM (SELECT id,booking_id,starts_at,ends_at,status FROM public.service_appointments WHERE technician_id=t.id
       AND status IN ('offered','scheduled','in_progress') AND ends_at>now() ORDER BY starts_at LIMIT 40) a),'[]') AS appointments
     FROM public.technicians t WHERE public.service_can_work($1,t.id)`,[auth.userId]));
  route(router,db,{ method:'post',path:'/admin/service-configuration',title:'Manage service catalog, pricing, coverage, skills and stock compatibility',
    tag:'Service operations',permission:'service.operations',sensitive:true,body:settings },
    ({ db,auth,body,requestId })=>modify(db,'SELECT public.service_configure($1,$2,$3,$4) AS data',[auth.userId,body.kind,body,requestId]));
  route(router,db,{ method:'get',path:'/services/bookings/:id/report',title:'Read the completed service document status',tag:'Service documents' },
    ({ db,auth,params })=>record(db,`SELECT d.id,d.status FROM public.service_documents d JOIN public.service_bookings b ON b.id=d.booking_id
      WHERE b.customer_id=$1 AND b.id=$2`,[auth.userId,params.id]));
  route(router,db,{ method:'get',path:'/services/bookings/:id/report-download',title:'Issue a private signed service report link',tag:'Service documents',sensitive:true },
    async({ db,auth,params })=>{
      const doc=await record(db,`SELECT d.storage_path FROM public.service_documents d JOIN public.service_bookings b ON b.id=d.booking_id
        WHERE b.customer_id=$1 AND b.id=$2 AND d.status='ready'`,[auth.userId,params.id]);
      return invoiceDownload(z.string().parse(doc.storage_path));
    });
  route(router,db,{ method:'get',path:'/technician/earnings',title:'Read your own approved and pending service statements',tag:'Service finance',query:pagination },
    ({ db,auth,query })=>page(db,`${earnings} WHERE s.partner_user_id=$1 AND public.service_can_work($1,x.technician_id)
      AND ($2::uuid IS NULL OR s.id>$2) ORDER BY s.id LIMIT $3`,[auth.userId,query.cursor ?? null],query.limit));
  route(router,db,{ method:'get',path:'/admin/service-settlements',title:'Read technician settlement statements',tag:'Service finance',permission:'service.finance',query:pagination },
    ({ db,query })=>page(db,`${earnings} WHERE $1::uuid IS NULL OR s.id>$1 ORDER BY s.id LIMIT $2`,[query.cursor ?? null],query.limit));
  route(router,db,{ method:'post',path:'/admin/service-commission-rules',title:'Configure service commission terms',tag:'Service finance',permission:'service.finance',sensitive:true,
    body:z.strictObject({ categoryId:id.nullish(),technicianId:id.nullish(),organizationId:id.nullish(),rateBps:z.number().int().min(0).max(5000),
      flatMinor:minor,taxBps:z.number().int().min(0).max(10000),holdDays:z.number().int().min(0).max(365),excludeParts:z.boolean(),from:exactMoment,until:exactMoment.nullish() }) },
    ({ db,auth,body,requestId })=>modify(db,'SELECT public.service_set_commission($1,$2,$3) AS data',[auth.userId,body,requestId]));
  route(router,db,{ method:'post',path:'/admin/service-bookings/:id/settlement',title:'Prepare eligible service earnings for approval',tag:'Service finance',permission:'service.finance',sensitive:true,
    body:z.strictObject({ reason:text }) },({ db,auth,params,body,requestId })=>modify(db,'SELECT public.service_prepare_settlement($1,$2,$3,$4) AS data',[auth.userId,params.id,body.reason,requestId]));
  route(router,db,{ method:'post',path:'/admin/service-settlements/:id/approve',title:'Independently approve a service earnings statement',tag:'Service finance',permission:'service.finance',sensitive:true,
    body:z.strictObject({ reason:text }) },({ db,auth,params,body,requestId })=>modify(db,'SELECT public.service_approve_settlement($1,$2,$3,$4) AS data',[auth.userId,params.id,body.reason,requestId]));
  route(router,db,{ method:'get',path:'/admin/service-disputes',title:'Read service disputes in operations',tag:'Service operations',permission:'service.operations',query:list },
    ({ db,query })=>page(db,`SELECT id,dispute_number,entity_id AS "bookingId",status,reason_code,description,created_at FROM public.disputes
    WHERE entity_type='service_booking' AND ($1::uuid IS NULL OR id>$1) AND ($2::text IS NULL OR status=$2) ORDER BY id LIMIT $3`,
    [query.cursor ?? null,query.status ?? null],query.limit));
  route(router,db,{ method:'get',path:'/admin/service-warranty',title:'Read service warranty claims',tag:'Service warranty',permission:'service.operations',query:list },
    ({ db,query })=>page(db,`SELECT x.id,x.issue,x.status,w.booking_id AS "bookingId",x.created_at FROM public.service_warranty_claims x
      JOIN public.service_warranties w ON w.id=x.warranty_id WHERE ($1::uuid IS NULL OR x.id>$1) AND ($2::text IS NULL OR x.status=$2)
      ORDER BY x.id LIMIT $3`,[query.cursor ?? null,query.status ?? null],query.limit));
  route(router,db,{ method:'post',path:'/admin/service-disputes/:id',title:'Investigate, resolve or request a bounded service refund',tag:'Service operations',permission:'service.operations',
    sensitive:true,body:z.discriminatedUnion('action',[z.strictObject({action:z.enum(['investigate','resolve']),reason:text}),
    z.strictObject({action:z.literal('refund'),reason:text,paymentId:id,refundMinor:minor})]) },
    ({ db,auth,params,body,requestId })=>modify(db,'SELECT public.service_resolve_dispute($1,$2,$3,$4) AS data',[auth.userId,params.id,body,requestId]));
  route(router,db,{ method:'get',path:'/admin/service-metrics',title:'Read observed service operations metrics for a bounded cohort',tag:'Service operations',permission:'service.operations',
    query:z.strictObject({from:z.iso.date(),to:z.iso.date()}) },({ db,auth,query })=>modify(db,
    'SELECT public.service_metrics($1,$2,$3) AS data',[auth.userId,query.from,query.to]));
  route(router,db,{ method:'get',path:'/services/bookings/:id/support',title:'Read support tickets tied to your service booking',tag:'Service support',query:pagination },
    ({ db,auth,params,query })=>page(db,`SELECT id,ticket_number,subject,status,priority FROM public.support_tickets WHERE user_id=$1
      AND related_entity_type='service_booking' AND related_entity_id=$2 AND ($3::uuid IS NULL OR id>$3) ORDER BY id LIMIT $4`,
      [auth.userId,params.id,query.cursor ?? null],query.limit));
  route(router,db,{ method:'post',path:'/services/bookings/:id/support',title:'Open a service support ticket',tag:'Service support',idempotency:true,
    body:z.strictObject({ subject:z.string().trim().min(3).max(120),message:text,
      category:z.enum(['no_show','delay','diagnosis','quality','charges','damage','parts','payment','warranty','safety','conduct','other']) }) },
    ({ db,auth,params,body,request,requestId })=>modify(db,'SELECT public.service_create_ticket($1,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,key(request.header('Idempotency-Key')),body,requestId]));
  route(router,db,{ method:'get',path:'/admin/service-support',title:'Read the service support queue',tag:'Service support',permission:'service.operations',query:pagination },
    ({ db,query })=>page(db,`SELECT id,ticket_number,subject,status,priority,related_entity_id AS "bookingId" FROM public.support_tickets
      WHERE related_entity_type='service_booking' AND ($1::uuid IS NULL OR id>$1) ORDER BY id LIMIT $2`,[query.cursor ?? null],query.limit));
  for(const audience of ['services','admin'] as const) {
    const staff=audience==='admin';
    const permission=staff?'service.operations':undefined;
    const path=staff?'/admin/service-support/:id/messages':'/services/support/:id/messages';
    route(router,db,{ method:'get',path,title:'Read a private service support conversation',tag:'Service support',permission,query:pagination },
      async({ db,auth,params,query })=>{
        await record(db,`SELECT id FROM public.support_tickets WHERE id=$1 AND related_entity_type='service_booking' AND ($3::boolean OR user_id=$2)`,
          [params.id,auth.userId,staff]);
        return page(db,`SELECT m.id,m.body,m.created_at,m.sender_user_id<>t.user_id AS "fromSupport" FROM public.ticket_messages m
          JOIN public.support_tickets t ON t.id=m.ticket_id WHERE t.id=$1 AND t.related_entity_type='service_booking'
          AND ($3::boolean OR (t.user_id=$2 AND NOT m.is_internal_note)) AND ($4::uuid IS NULL OR (m.created_at,m.id)>(
            SELECT created_at,id FROM public.ticket_messages WHERE ticket_id=t.id AND id=$4)) ORDER BY m.created_at,m.id LIMIT $5`,
          [params.id,auth.userId,staff,query.cursor ?? null],query.limit);
      });
    route(router,db,{ method:'post',path,title:'Reply to a service support conversation',tag:'Service support',permission,idempotency:true,
      body:z.strictObject({message:text,resolve:z.boolean().default(false)}) },
    ({ db,auth,params,request,requestId,body })=>modify(db,'SELECT public.service_reply_ticket($1,$2,$3,$4,$5,$6) AS data',
      [auth.userId,params.id,key(request.header('Idempotency-Key')),body,staff,requestId]));
  }
  return router;
}
