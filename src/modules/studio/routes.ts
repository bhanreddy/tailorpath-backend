import { randomUUID } from 'node:crypto';
import { Router } from 'express';
import { ForbiddenError,ServiceUnavailableError } from '../../core/errors.js';
import type { AuthContext } from '../../core/express.d.js';
import type { DatabaseClient } from '../../database/pool.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { entity,id,page,pageSchema,pagination,record,result,route,routeAuthentication,rows } from '../identity/http.js';
import { bucketClient,catalogBucket,deleteObject,invoiceBucket,uploadObject,validateFile } from '../identity/storage.js';
import { marketMutation } from '../marketplace/repository.js';
import { z } from 'zod';
import * as schema from './contracts.js';

const tag = 'Tailor Studio';
const path = '/studio';
const array = z.array(entity);
const organization = (auth: AuthContext) => {
  if (!auth.activeOrganizationId) throw new ForbiddenError('Select an approved Tailor Studio workspace.');
  return auth.activeOrganizationId;
};
const key = (header: string | undefined) => id.parse(header);
const pair = (auth: AuthContext) => [auth.userId,organization(auth)] as const;
async function business(db: DatabaseClient, auth: AuthContext, permission: string | null = null) {
  return (await record(db,'SELECT public.studio_business($1,$2,$3) id',[...pair(auth),permission ? 'studio.'+permission : null])).id as string | null;
}
const customerProjection = 'id,full_name AS name,phone_e164 AS phone,email,locality,notes,preferences,version';
const orderScope = `(public.identity_org_permission($1,$2,'studio.orders') OR public.identity_org_permission($1,$2,'studio.assignments')
  OR public.identity_org_permission($1,$2,'studio.finance') OR (public.identity_org_permission($1,$2,'studio.production') AND EXISTS(
  SELECT 1 FROM public.tailoring_order_items g WHERE g.tailoring_order_id=o.id AND public.studio_assigned($1,g.id,NULL))))`;

export function createStudioRouter(authenticate: ReturnType<typeof createAuthenticateMiddleware>, dbOverride?: DatabaseClient | null) {
  const router = Router();
  routeAuthentication.set(router,authenticate());
  route(router,dbOverride,{ method:'get',path:path+'/workspace',title:'Read active Studio workspace',tag },async ({ db,auth }) => {
    const active = await business(db,auth);
    const settings = active ? await record(db,`SELECT id,business_name AS name,city,pin_code AS pin,default_measurement_unit AS unit,
      CASE WHEN public.identity_org_permission($2,$3,'studio.settings') THEN invoice_prefix END AS "invoicePrefix",
      CASE WHEN public.identity_org_permission($2,$3,'studio.settings') THEN studio_settings
       ELSE jsonb_build_object('locale',studio_settings->>'locale') END AS settings
      FROM public.tailor_businesses WHERE id=$1`,[active,...pair(auth)]) : null;
    const permissions = await rows<{ name:string; allowed:boolean }>(db,`SELECT name,public.identity_org_permission($1,$2,'studio.'||name) AS allowed
      FROM unnest($3::text[]) AS name`,[...pair(auth),schema.permissions]);
    return { id:organization(auth),business:settings,permissions:permissions.filter((item) => item.allowed).map((item) => item.name) };
  });
  route(router,dbOverride,{ method:'patch',path:path+'/workspace',title:'Save Studio settings',tag,body:schema.settings },({ db,auth,body,requestId }) =>
    marketMutation(db,'SELECT public.studio_settings($1,$2,$3,$4) AS data',[...pair(auth),body,requestId]));
  route(router,dbOverride,{ method:'get',path:path+'/dashboard',title:'Read scoped production totals',tag },async ({ db,auth }) => {
    const active = await business(db,auth);
    return record(db,`SELECT count(*)::int AS orders,count(*) FILTER(WHERE o.status NOT IN ('draft','delivered','cancelled')
      AND o.delivery_due_at<now())::int AS overdue,count(*) FILTER(WHERE o.status IN ('ready','partially_ready'))::int AS ready,
      count(*) FILTER(WHERE o.status='in_production')::int AS "inProduction" FROM public.tailoring_orders o
      WHERE o.tailor_business_id=$3 AND o.commercial_snapshot IS NOT NULL AND ${orderScope}`,[...pair(auth),active]);
  });
  route(router,dbOverride,{method:'get',path:path+'/alerts',title:'Read your workspace operations alerts',tag,output:array},
    async ({db,auth}) => rows(db,`SELECT alert.id,alert.kind,alert.resource_id AS "resourceId",alert.created_at AS "createdAt",
      CASE alert.kind WHEN 'trial_soon' THEN 'Trial within 24 hours' WHEN 'order_overdue' THEN 'Order past its due date' ELSE 'Business stock is below threshold' END AS title
      FROM public.studio_alerts alert WHERE alert.business_id=$3
        AND EXISTS(SELECT 1 FROM public.tailor_businesses b WHERE b.id=$3 AND COALESCE((b.studio_settings->>'internalAlerts')::boolean,true))
        AND (
        (alert.kind='trial_soon' AND public.identity_org_permission($1,$2,'studio.calendar') AND EXISTS(
         SELECT 1 FROM public.appointments a WHERE a.id=alert.resource_id AND a.status='scheduled' AND a.scheduled_at>=now())) OR
        (alert.kind='order_overdue' AND public.identity_org_permission($1,$2,'studio.orders') AND EXISTS(
         SELECT 1 FROM public.tailoring_orders o WHERE o.id=alert.resource_id AND o.status NOT IN ('draft','delivered','cancelled') AND o.delivery_due_at<now())) OR
        (alert.kind='low_stock' AND alert.occurrence=(now() AT TIME ZONE 'Asia/Kolkata')::date::text
         AND public.identity_org_permission($1,$2,'studio.inventory') AND EXISTS(
         SELECT 1 FROM public.tailor_inventory i WHERE i.id=alert.resource_id AND i.qty_on_hand-i.reserved_qty<=i.reorder_level)))
      ORDER BY alert.created_at DESC,alert.id LIMIT 20`,[...pair(auth),await business(db,auth)]));
  route(router,dbOverride,{ method:'get',path:path+'/customers',title:'List Studio customers',tag,query:schema.search,output:pageSchema },async ({ db,auth,query }) =>
    page(db,`SELECT ${customerProjection} FROM public.tailor_customers WHERE tailor_business_id=$1 AND deleted_at IS NULL AND ($2::uuid IS NULL OR id>$2)
      AND ($3::text IS NULL OR strpos(lower(full_name),lower($3))>0 OR strpos(phone_e164,$3)>0) ORDER BY id LIMIT $4`,
    [await business(db,auth,'customers'),query.cursor??null,query.search??null],query.limit));
  route(router,dbOverride,{ method:'get',path:path+'/customers/:id',title:'Read Studio customer',tag },async ({ db,auth,params }) =>
    record(db,`SELECT ${customerProjection} FROM public.tailor_customers WHERE tailor_business_id=$1 AND id=$2 AND deleted_at IS NULL`,
      [await business(db,auth,'customers'),params.id]));
  route(router,dbOverride,{method:'get',path:path+'/customers/:id/activity',title:'Read customer order and appointment history',tag},
    async ({db,auth,params}) => {
      const active=await business(db,auth,'customers');
      return result(db,`SELECT jsonb_build_object('orders',COALESCE((SELECT jsonb_agg(to_jsonb(q)) FROM (
        SELECT o.id,o.order_number AS number,o.status,o.delivery_due_at AS "dueAt" FROM public.tailoring_orders o
        WHERE o.tailor_business_id=c.tailor_business_id AND o.tailor_customer_id=c.id AND o.commercial_snapshot IS NOT NULL
          AND public.identity_org_permission($3,$4,'studio.orders') ORDER BY o.created_at DESC,o.id LIMIT 25
      ) q),'[]'),'appointments',COALESCE((SELECT jsonb_agg(to_jsonb(q)) FROM (
        SELECT a.id,a.appointment_type AS type,a.status,a.scheduled_at AS "startsAt" FROM public.appointments a
        WHERE a.tailor_business_id=c.tailor_business_id AND a.tailor_customer_id=c.id
          AND public.identity_org_permission($3,$4,'studio.calendar') ORDER BY a.scheduled_at DESC,a.id LIMIT 25
      ) q),'[]')) AS data FROM public.tailor_customers c WHERE c.tailor_business_id=$1 AND c.id=$2`,[active,params.id,...pair(auth)]);
    });
  route(router,dbOverride,{ method:'post',path:path+'/customers',title:'Create Studio customer',tag,body:schema.newCustomer,idempotency:true,status:201 },
    ({ db,auth,body,request,requestId }) => marketMutation(db,'SELECT public.studio_customer_save($1,$2,NULL,$3,$4,$5) AS data',
      [...pair(auth),key(request.header('Idempotency-Key')),body,requestId]));
  route(router,dbOverride,{ method:'patch',path:path+'/customers/:id',title:'Update or archive Studio customer',tag,body:schema.changeCustomer,idempotency:true },
    ({ db,auth,params,body,request,requestId }) => marketMutation(db,'SELECT public.studio_customer_save($1,$2,$3,$4,$5,$6) AS data',
      [...pair(auth),params.id,key(request.header('Idempotency-Key')),body,requestId]));
  route(router,dbOverride,{ method:'get',path:path+'/garments',title:'List garment types and workspace prices',tag,output:array },async ({ db,auth }) =>
    rows(db,`SELECT g.id,g.name,g.code,CASE WHEN public.identity_org_permission($1,$2,'studio.orders')
      OR public.identity_org_permission($1,$2,'studio.settings') THEN COALESCE(p.unit_price_minor,g.default_base_price_minor)::text END AS "priceMinor"
      FROM public.garment_types g LEFT JOIN public.studio_price_list p ON p.garment_type_id=g.id AND p.business_id=$3
      WHERE g.is_active ORDER BY g.name LIMIT 100`,[...pair(auth),await business(db,auth)]));
  route(router,dbOverride,{ method:'get',path:path+'/templates',title:'List available measurement templates',tag,query:pagination,output:pageSchema },async ({ db,auth,query }) =>
    page(db,`SELECT id,garment_type_id AS "garmentTypeId",name,fields,unit,template_version AS version,is_system AS "isSystem"
      FROM public.measurement_templates WHERE (tailor_business_id=$1 OR (is_system AND tailor_business_id IS NULL))
      AND ($2::uuid IS NULL OR id>$2) ORDER BY id LIMIT $3`,[await business(db,auth,'measurements'),query.cursor??null],query.limit));
  route(router,dbOverride,{ method:'post',path:path+'/templates',title:'Create or revise a measurement template',tag,body:schema.template,status:201 },
    ({ db,auth,body,requestId }) => marketMutation(db,'SELECT public.studio_save_template($1,$2,$3,$4) AS data',[...pair(auth),body,requestId]));
  route(router,dbOverride,{ method:'get',path:path+'/customers/:id/measurements',title:'List customer measurements',tag,query:pagination,output:pageSchema },async ({ db,auth,params,query }) => {
    const active = await business(db,auth,'measurements');
    await record(db,'SELECT id FROM public.tailor_customers WHERE id=$1 AND tailor_business_id=$2',[params.id,active]);
    return page(db,`SELECT m.id,m.label,m.unit,m.notes,m.template_id AS "templateId",m.values,m.measured_on AS "measuredOn",
      m.garment_type_id AS "garmentTypeId",m.current_version AS version,v.id AS "versionId"
      FROM public.customer_measurements m LEFT JOIN public.measurement_versions v ON v.measurement_id=m.id AND v.version_number=m.current_version
      WHERE m.tailor_business_id=$1 AND m.tailor_customer_id=$2 AND ($3::uuid IS NULL OR m.id>$3) ORDER BY m.id LIMIT $4`,
    [active,params.id,query.cursor??null],query.limit);
  });
  route(router,dbOverride,{ method:'get',path:path+'/customers/:id/measurements/:measurementId/versions',title:'Read immutable measurement revisions',tag,query:pagination,output:pageSchema },
    async ({ db,auth,params,query }) => {
      const active = await business(db,auth,'measurements');
      await record(db,'SELECT id FROM public.customer_measurements WHERE id=$1 AND tailor_customer_id=$2 AND tailor_business_id=$3',
        [params.measurementId,params.id,active]);
      return page(db,`SELECT id,version_number AS version,unit,values,template_snapshot AS template,measured_on AS "measuredOn",
        change_notes AS "changeNote",notes,created_at AS "createdAt" FROM public.measurement_versions WHERE measurement_id=$1 AND ($2::uuid IS NULL OR id>$2)
        ORDER BY id LIMIT $3`,[params.measurementId,query.cursor??null],query.limit);
    });
  route(router,dbOverride,{ method:'post',path:path+'/customers/:id/measurements',title:'Create a customer measurement',tag,body:schema.measurement,idempotency:true,status:201 },
    ({ db,auth,params,body,request,requestId }) => marketMutation(db,'SELECT public.studio_measurement_save($1,$2,$3,NULL,$4,$5,$6) AS data',
      [...pair(auth),params.id,key(request.header('Idempotency-Key')),body,requestId]));
  route(router,dbOverride,{ method:'post',path:path+'/customers/:id/measurements/:measurementId/versions',title:'Append a measurement revision',tag,body:schema.reviseMeasurement,idempotency:true,status:201 },
    ({ db,auth,params,body,request,requestId }) => marketMutation(db,'SELECT public.studio_measurement_save($1,$2,$3,$4,$5,$6,$7) AS data',
      [...pair(auth),params.id,params.measurementId,key(request.header('Idempotency-Key')),body,requestId]));
  route(router,dbOverride,{ method:'get',path:path+'/orders',title:'List authorized Studio orders',tag,query:pagination,output:pageSchema },async ({ db,auth,query }) =>
    page(db,`SELECT o.id,o.order_number AS number,o.priority,o.status,o.delivery_due_at AS "dueAt",
      CASE WHEN public.identity_org_permission($1,$2,'studio.orders') THEN c.full_name END AS customer,
      EXISTS(SELECT 1 FROM public.tailoring_requests r WHERE r.converted_tailoring_order_id=o.id AND r.marketplace_version IS NOT NULL) AS marketplace
      FROM public.tailoring_orders o JOIN public.tailor_customers c ON c.id=o.tailor_customer_id
      WHERE o.tailor_business_id=$3 AND o.commercial_snapshot IS NOT NULL AND ($4::uuid IS NULL OR o.id>$4) AND ${orderScope} ORDER BY o.id LIMIT $5`,
    [...pair(auth),await business(db,auth),query.cursor??null],query.limit));
  route(router,dbOverride,{ method:'post',path:path+'/orders',title:'Create a multi-garment order draft',tag,body:schema.draft,status:201,idempotency:true },
    ({ db,auth,body,request,requestId }) => marketMutation(db,'SELECT public.studio_create_order($1,$2,$3,$4,$5) AS data',
      [...pair(auth),key(request.header('Idempotency-Key')),body,requestId]));
  route(router,dbOverride,{ method:'get',path:path+'/orders/:id',title:'Read authorized order and garment projections',tag },
    ({ db,auth,params }) => result(db,`SELECT public.studio_order_view($1,$2,$3)||jsonb_build_object('marketplace',EXISTS(
       SELECT 1 FROM public.tailoring_requests r WHERE r.converted_tailoring_order_id=$3 AND r.marketplace_version IS NOT NULL)) AS data`,[...pair(auth),params.id]));
  route(router,dbOverride,{ method:'post',path:path+'/orders/:id/confirm',title:'Confirm a priced order draft',tag,body:schema.confirm },
    ({ db,auth,params,body,requestId }) => marketMutation(db,'SELECT public.studio_confirm_order($1,$2,$3,$4,$5) AS data',
      [...pair(auth),params.id,body.version,requestId]));
  route(router,dbOverride,{ method:'post',path:path+'/orders/:id/garments/:garmentId/stage',title:'Transition one versioned garment',tag,body:schema.stage },
    ({ db,auth,params,body,requestId }) => marketMutation(db,'SELECT public.studio_garment_update($1,$2,$3,$4,$5,$6) AS data',
      [...pair(auth),params.id,params.garmentId,body,requestId]));
  route(router,dbOverride,{ method:'post',path:path+'/orders/:id/garments/:garmentId/assignment',title:'Assign a garment stage',tag,body:schema.assignment,status:201 },
    ({ db,auth,params,body,requestId }) => marketMutation(db,'SELECT public.studio_assign($1,$2,$3,$4,$5,$6) AS data',
      [...pair(auth),params.id,params.garmentId,body,requestId]));
  route(router,dbOverride,{ method:'get',path:path+'/orders/:id/garments/:garmentId/cad-context',title:'Read the frozen CAD handoff contract',tag },
    ({ db,auth,params }) => result(db,`SELECT jsonb_build_object('schemaVersion',1,'organizationId',$2::uuid,'orderId',$3::uuid,
      'garmentId',$4::uuid,'garmentTypeId',g->'garmentTypeId','measurement',g->'measurement','specification',g->'spec',
      'geometryStatus','not_generated') AS data
      FROM jsonb_array_elements(public.studio_order_view($1,$2,$3)->'garments') g
      WHERE g->>'id'=$4::uuid::text AND g->>'measurement' IS NOT NULL`,[...pair(auth),params.id,params.garmentId]));

  route(router,dbOverride,{method:'get',path:'/public/tailors/:id',title:'Read an owner-published tailor profile',tag,guest:true,publicMaxAge:60},
    ({db,params}) => record(db,`SELECT name,city,description FROM public.market_tailors WHERE id=$1`,[params.id]));
  mountOperations(router,dbOverride);
  mountDocuments(router,dbOverride);
  mountDesignMedia(router,dbOverride);
  const quotes=path+'/orders/:id/quotes';
  route(router,dbOverride,{method:'get',path:quotes,title:'Read order quotation history',tag,query:pagination,output:pageSchema},async ({db,auth,params,query}) =>
    page(db,`SELECT q.id,q.version,q.terms,q.valid_until AS "validUntil",
      CASE WHEN q.status IN ('draft','shared') AND q.valid_until<=now() THEN 'expired' ELSE q.status END AS status,
      q.snapshot->>'totalMinor' AS "totalMinor",q.approval_note AS "approvalNote"
      FROM public.studio_quotes q JOIN public.tailoring_orders o ON o.id=q.order_id
      WHERE o.tailor_business_id=$1 AND q.order_id=$2 AND ($3::uuid IS NULL OR q.id>$3) ORDER BY q.id LIMIT $4`,
    [await business(db,auth,'orders'),params.id,query.cursor??null],query.limit));
  route(router,dbOverride,{method:'post',path:quotes,title:'Create, share or record a customer decision on a quotation',tag,body:schema.quote,idempotency:true},
    ({db,auth,params,body,request,requestId}) => marketMutation(db,'SELECT public.studio_quote_command($1,$2,$3,$4,$5,$6) AS data',
      [...pair(auth),params.id,key(request.header('Idempotency-Key')),body,requestId]));
  return router;
}

function mountOperations(router: Router,dbOverride?: DatabaseClient | null) {
  const lists = [
    ['staff','assignments',`SELECT id,staff_name AS name,role_title AS role,is_active AS active FROM public.tailor_staff WHERE tailor_business_id=$1`],
    ['appointments','calendar',`SELECT a.id,a.appointment_type AS type,a.status,a.scheduled_at AS "startsAt",a.duration_minutes AS minutes,a.version,c.full_name AS customer
      FROM public.appointments a JOIN public.tailor_customers c ON c.id=a.tailor_customer_id WHERE a.tailor_business_id=$1`],
    ['expenses','finance',`SELECT id,category,amount_minor::text AS "amountMinor",expense_date AS date,description,paid
      FROM public.business_expenses WHERE tailor_business_id=$1 AND archived_at IS NULL`],
    ['designs','designs',`SELECT id,name,description,garment_type_id AS "garmentTypeId",reference_path IS NOT NULL AS "hasReference" FROM public.studio_designs WHERE business_id=$1 AND archived_at IS NULL`],
    ['stock','inventory',`SELECT id,item_name AS name,category,unit,qty_on_hand::text AS "onHand",reserved_qty::text AS reserved,
      (qty_on_hand-reserved_qty)::text AS available,reorder_level::text AS reorder FROM public.tailor_inventory WHERE tailor_business_id=$1`],
  ] as const;
  for (const [resource,permission,projection] of lists) {
    route(router,dbOverride,{ method:'get',path:path+'/'+resource,title:'List Studio '+resource,tag,query:pagination,output:pageSchema },async ({ db,auth,query }) =>
      page(db,`SELECT * FROM (${projection}) scoped WHERE ($2::uuid IS NULL OR id>$2) ORDER BY id LIMIT $3`,
        [await business(db,auth,permission),query.cursor??null],query.limit));
  }

  route(router,dbOverride,{method:'get',path:path+'/staff/members',title:'List active member accounts for staff linking',tag,query:pagination,output:pageSchema},
    async ({db,auth,query}) => {
      await business(db,auth,'assignments');
      return page(db,`SELECT m.user_id AS id,p.full_name AS name,m.member_role AS role
        FROM public.organization_members m JOIN public.profiles p ON p.id=m.user_id
        WHERE m.organization_id=$1 AND m.status='active' AND p.account_status='active'
          AND ($2::uuid IS NULL OR m.user_id>$2) ORDER BY m.user_id LIMIT $3`,
      [organization(auth),query.cursor??null],query.limit);
    });

  const operations = [
    ['staff','staff',schema.staff],['appointments','appointment',schema.appointment],['expenses','expense',schema.expense],
    ['prices','price',schema.price],['designs','design',schema.design],
  ] as const;
  for (const [resource,operation,contract] of operations) {
    route(router,dbOverride,{ method:'post',path:path+'/'+resource,title:'Save Studio '+operation,tag,body:contract as z.ZodType,idempotency:true },
      ({ db,auth,body,request,requestId }) => marketMutation(db,'SELECT public.studio_save_operation($1,$2,$3,$4,$5,$6) AS data',
        [...pair(auth),operation,key(request.header('Idempotency-Key')),body,requestId]));
  }
  route(router,dbOverride,{ method:'get',path:path+'/finance',title:'Read Studio receivables and operating totals',tag,query:schema.range },
    ({ db,auth,query }) => result(db,'SELECT public.studio_finance_summary($1,$2,$3,$4) AS data',[...pair(auth),query.start,query.end]));
  route(router,dbOverride,{ method:'post',path:path+'/stock',title:'Create a business stock item',tag,body:schema.stock,status:201 },
    ({ db,auth,body,requestId }) => marketMutation(db,'SELECT public.studio_stock_create($1,$2,$3,$4) AS data',[...pair(auth),body,requestId]));
  route(router,dbOverride,{ method:'post',path:path+'/stock/:id/movements',title:'Record a version-safe business stock movement',tag,body:schema.stockMove,idempotency:true },
    ({ db,auth,params,body,request,requestId }) => marketMutation(db,'SELECT public.studio_stock_move($1,$2,$3,$4,$5,$6) AS data',
      [...pair(auth),params.id,key(request.header('Idempotency-Key')),body,requestId]));
  route(router,dbOverride,{method:'get',path:path+'/procurement',title:'Find delivered marketplace purchases eligible for receipt',tag,query:pagination,output:pageSchema},
    async ({db,auth,query}) => {
      await business(db,auth,'inventory');
      return page(db,`SELECT i.id,i.title_snapshot AS title,i.stock_quantity::text AS quantity,o.order_number AS reference,
        CASE i.commerce_snapshot->>'inventory_unit' WHEN 'meter' THEN 'meters' ELSE i.commerce_snapshot->>'inventory_unit' END AS unit
        FROM public.order_items i JOIN public.orders o ON o.id=i.order_id JOIN public.vendor_orders v ON v.id=i.vendor_order_id AND v.order_id=o.id
        WHERE o.user_id=$1 AND o.checkout_session_id IS NOT NULL AND v.status='delivered' AND i.cancelled_at IS NULL AND i.stock_quantity IS NOT NULL
          AND NOT EXISTS(SELECT 1 FROM public.studio_procurement_receipts r WHERE r.order_item_id=i.id)
          AND NOT EXISTS(SELECT 1 FROM public.return_items ri JOIN public.return_requests r ON r.id=ri.return_request_id
            WHERE ri.order_item_id=i.id AND r.status<>'rejected')
          AND ($2::uuid IS NULL OR i.id>$2) ORDER BY i.id LIMIT $3`,[auth.userId,query.cursor??null],query.limit);
    });
  route(router,dbOverride,{ method:'post',path:path+'/procurement/:id',title:'Receive a delivered marketplace line once',tag,body:schema.procurement },
    ({ db,auth,params,body,requestId }) => marketMutation(db,'SELECT public.studio_procure($1,$2,$3,$4,$5) AS data',[...pair(auth),params.id,body.stockId,requestId]));
  route(router,dbOverride,{ method:'get',path:path+'/orders/:id/custody',title:'List customer-owned material balances',tag,query:pagination,output:pageSchema },
    async ({ db,auth,params,query }) => page(db,`SELECT m.id,m.name,m.unit,m.condition,m.received::text,m.reserved::text,m.used::text,m.returned::text,
      (m.received-m.reserved-m.used-m.returned)::text AS remaining FROM public.studio_customer_materials m
      JOIN public.tailoring_orders o ON o.id=m.order_id WHERE o.tailor_business_id=$1 AND o.id=$2 AND ($3::uuid IS NULL OR m.id>$3) ORDER BY m.id LIMIT $4`,
      [await business(db,auth,'inventory'),params.id,query.cursor??null],query.limit));
  route(router,dbOverride,{ method:'post',path:path+'/orders/:id/custody',title:'Record a customer-owned material event',tag,body:schema.custody,idempotency:true },
    ({ db,auth,params,body,request,requestId }) => marketMutation(db,'SELECT public.studio_custody($1,$2,$3,$4,$5,$6) AS data',
      [...pair(auth),params.id,key(request.header('Idempotency-Key')),body,requestId]));
  route(router,dbOverride,{ method:'get',path:path+'/orders/:id/receipts',title:'Read order receipts and payment balance',tag },async ({ db,auth,params }) => {
    const active = await business(db,auth,'finance');
    return result(db,`SELECT jsonb_build_object('orderId',o.id,'recordedMinor',(o.advance_paid_minor+payments.paid)::text,
      'outstandingMinor',GREATEST(lines.amount-payments.paid-o.advance_paid_minor,0)::text,'items',payments.items) AS data
    FROM public.tailoring_orders o JOIN LATERAL (
      SELECT COALESCE(sum((g.pricing_snapshot->>'totalMinor')::bigint),0) amount
      FROM public.tailoring_order_items g WHERE g.tailoring_order_id=o.id AND g.item_status<>'cancelled'
    ) lines ON true JOIN LATERAL (
      SELECT COALESCE(sum(amount_minor) FILTER(WHERE reversed_at IS NULL),0) paid,
        COALESCE(jsonb_agg(jsonb_build_object('id',r.id,'amountMinor',r.amount_minor::text,'method',r.method,'reference',r.external_reference,
          'recordedAt',r.recorded_at,'reversedAt',r.reversed_at) ORDER BY r.recorded_at,r.id),'[]') items
      FROM public.studio_receipts r WHERE r.order_id=o.id
    ) payments ON true WHERE o.id=$1 AND o.tailor_business_id=$2 AND o.commercial_snapshot IS NOT NULL`,[params.id,active]);
  });
  route(router,dbOverride,{ method:'post',path:path+'/orders/:id/receipts',title:'Record or reverse a manual instalment',tag,body:schema.receipt,idempotency:true },
    ({ db,auth,params,body,request,requestId }) => marketMutation(db,'SELECT public.studio_record_receipt($1,$2,$3,$4,$5,$6) AS data',
      [...pair(auth),params.id,key(request.header('Idempotency-Key')),body,requestId]));
}

function mountDocuments(router:Router,dbOverride?:DatabaseClient|null) {
  const documents=path+'/orders/:id/documents';
  route(router,dbOverride,{method:'post',path:documents,title:'Issue an immutable Studio document',tag,body:schema.document,status:202,sensitive:true},
    ({db,auth,params,body,requestId}) => marketMutation(db,'SELECT public.studio_issue_document($1,$2,$3,$4,$5) AS data',
      [...pair(auth),params.id,body,requestId]));
  route(router,dbOverride,{method:'get',path:documents,title:'List private Studio documents',tag,query:pagination,output:pageSchema},
    async ({db,auth,params,query}) => page(db,`SELECT id,number,kind,status,created_at AS "createdAt" FROM public.studio_documents
      WHERE business_id=$1 AND order_id=$2 AND ($3::uuid IS NULL OR id>$3) ORDER BY id LIMIT $4`,
    [await business(db,auth,'finance'),params.id,query.cursor??null],query.limit));
  route(router,dbOverride,{method:'get',path:documents+'/:documentId/download',title:'Create a short-lived Studio document link',tag,sensitive:true},
    async ({db,auth,params}) => {
      const doc=await record(db,`SELECT d.storage_path FROM public.studio_documents d WHERE d.business_id=$1 AND d.order_id=$2 AND d.id=$3 AND d.status='ready'
        AND NOT EXISTS(SELECT 1 FROM public.studio_receipts r WHERE d.kind='payment_receipt' AND r.order_id=d.order_id
          AND r.id::text=d.document_key AND r.reversed_at IS NOT NULL)`,[await business(db,auth,'finance'),params.id,params.documentId]);
      const {data,error}=await bucketClient(invoiceBucket).createSignedUrl(z.string().parse(doc.storage_path),120);
      if(error||!data) throw new ServiceUnavailableError('Studio document storage is unavailable.');
      return {url:data.signedUrl,expiresIn:120};
    });
}


async function signedReference(raw:unknown) {
  const object=z.string().regex(/^studio-design\/[a-f0-9-]{36}\/[a-f0-9-]{36}\/[a-f0-9-]{36}$/).parse(raw);
  const {data,error}=await bucketClient(catalogBucket).createSignedUrl(object,120);
  if(error||!data) throw new ServiceUnavailableError('The design reference could not be opened.');
  return {url:data.signedUrl,expiresIn:120};
}

function mountDesignMedia(router:Router,dbOverride?:DatabaseClient|null) {
  const design=path+'/designs/:id/reference';
  route(router,dbOverride,{method:'post',path:design,title:'Attach a private reference image to a design',tag,raw:'avatar',status:201},
    async ({db,auth,params,request,requestId}) => {
      const active=await business(db,auth,'designs');
      await record(db,'SELECT id FROM public.studio_designs WHERE id=$1 AND business_id=$2 AND archived_at IS NULL',[params.id,active]);
      const file=validateFile(request,catalogBucket);
      const media=randomUUID();
      const object='studio-design/'+active+'/'+params.id+'/'+media;
      await uploadObject(catalogBucket,object,file);
      try {
        return await marketMutation(db,'SELECT public.studio_design_reference($1,$2,$3,$4,$5) AS data',[...pair(auth),params.id,media,requestId]);
      } catch (error) {
        // If the database response was lost, keep a committed image available.
        const [stored]=await db.query<{reference_path:string|null}>('SELECT reference_path FROM public.studio_designs WHERE id=$1 AND business_id=$2',
          [params.id,active]).then((result)=>result.rows).catch(()=>[]);
        if(stored&&stored.reference_path!==object) await deleteObject(catalogBucket,object);
        throw error;
      }
    });
  route(router,dbOverride,{method:'get',path:design,title:'Resolve a private studio design reference',tag,sensitive:true},async ({db,auth,params}) => {
    const d=await record(db,'SELECT reference_path FROM public.studio_designs WHERE id=$1 AND business_id=$2 AND reference_path IS NOT NULL',
      [params.id,await business(db,auth,'designs')]);
    return signedReference(d.reference_path);
  });
  route(router,dbOverride,{method:'get',path:path+'/orders/:id/garments/:garmentId/design-reference',title:'Resolve a pinned garment design reference',tag,sensitive:true},
    async ({db,auth,params}) => {
      const d=await record(db,`SELECT d.reference_path FROM jsonb_array_elements(public.studio_order_view($1,$2,$3)->'garments') AS g
        JOIN public.studio_designs d ON d.id=(g->'spec'->'design'->>'id')::uuid WHERE g->>'id'=$4::uuid::text
        AND g->'spec'->'design'->'hasReference'='true'::jsonb AND d.reference_path IS NOT NULL`,[...pair(auth),params.id,params.garmentId]);
      return signedReference(d.reference_path);
    });
}
