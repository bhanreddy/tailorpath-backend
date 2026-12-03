import { createAssuredFixtureVerifier } from '../helpers/adminAuth.js';
import { randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import request from 'supertest';
import { afterAll,beforeAll,describe,expect,it } from 'vitest';
import { createApp } from '../../src/app.js';
import { env } from '../../src/config/env.js';
import { createTestDatabase,type TestPostgresContext } from '../helpers/pgliteDb.js';

const buyer='e3000000-0000-4000-8000-000000000004';
const outsider='e3000000-0000-4000-8000-000000000002';
const technician='e3000000-0000-4000-8000-000000000001';
const operator='e3000000-0000-4000-8000-000000000003';
const address='e5000000-0000-4000-8000-000000000005';

describe('Service marketplace API',()=>{
  let ctx:TestPostgresContext;
  let app:ReturnType<typeof createApp>;
  let service:string,day:string,booking:string;
  const previous=env.SERVICE_BOOKINGS_ENABLED;
  function call(path:string,actor:string,method:'get'|'post'='get') {
    return request(app)[method]('/api/v1'+path).set('Authorization','Bearer '+actor);
  }
  beforeAll(async()=>{
    ctx=await createTestDatabase();
    const fixture=async(file:string)=>readFile(new URL('../../supabase/fixtures/'+file,import.meta.url),'utf8');
    await ctx.pg.exec("SET app.allow_marketplace_fixtures='on';\n"+await fixture('marketplace.sql'));
    await ctx.pg.exec("SET app.allow_service_fixtures='on';\n"+await fixture('service.sql'));
    service=(await ctx.db.query<{id:string}>(`UPDATE public.services SET service_policy=service_policy||'{"payment":"no_charge"}'
      WHERE slug='doorstep-machine-inspection' RETURNING id`)).rows[0]!.id;
    day=(await ctx.db.query<{day:string}>("SELECT ((now() AT TIME ZONE 'Asia/Kolkata')::date+1)::text AS day")).rows[0]!.day;
    env.SERVICE_BOOKINGS_ENABLED='true';
    app=createApp({ dbOverride:ctx.db,authDeps:{verifyJwt: createAssuredFixtureVerifier(ctx.db)} });
  });
  afterAll(async()=>{
    env.SERVICE_BOOKINGS_ENABLED=previous;
    await ctx?.pg.close();
  });
  const appointmentQuery=()=>'/services/catalog/'+service+'/appointments?addressId='+address+'&brand=Usha&machineClass=domestic&day='+day;

  it('discloses only configured public services and restricts appointment discovery to the address owner',async()=>{
    const publicList=await request(app).get('/api/v1/services/catalog').expect(200);
    expect(publicList.body.data.items.some((service:{name:string})=>service.name==='Doorstep Sewing Machine Inspection')).toBe(true);
    await request(app).get('/api/v1'+appointmentQuery()).expect(401);
    await call(appointmentQuery(),outsider).expect(404);
    const slots=await call(appointmentQuery(),buyer).expect(200);
    expect(slots.body.data).toMatchObject({state:'available',price:{dueMinor:'0',currency:'INR'}});
  });

  it('deduplicates booking commands and discloses the address only after acceptance',async()=>{
    const options=(await call(appointmentQuery(),buyer).expect(200)).body.data;
    const body={serviceId:service,addressId:address,brand:'Usha',machineClass:'domestic',issue:'Needle misses stitches.',
      start:options.slots[0].start,priceToken:options.priceToken};
    const key=randomUUID();
    const submit=()=>call('/services/bookings',buyer,'post').set('Idempotency-Key',key);
    const first=await submit().send(body).expect(201);
    booking=first.body.data.id;
    expect((await submit().send(body).expect(201)).body.data.id).toBe(booking);
    await submit().send({...body,issue:'A different machine issue.'}).expect(409);
    const offer=await call('/technician/jobs/'+booking,technician).expect(200);
    expect(offer.body.data.address).toBeNull();
    await call('/services/bookings/'+booking,outsider).expect(404);
    await call('/technician/jobs/'+booking+'/actions',technician,'post').send({action:'accept'}).expect(200);
    const confirmed=await call('/technician/jobs/'+booking,technician).expect(200);
    expect(confirmed.body.data).toMatchObject({status:'scheduled',address:{pin:'560001'}});
  });

  it('denies cross-role review and report downloads before an eligible completion',async()=>{
    await call('/services/bookings/'+booking+'/feedback',buyer,'post').set('Idempotency-Key',randomUUID())
      .send({action:'review',rating:5}).expect(409);
    await call('/services/bookings/'+booking+'/report-download',outsider).expect(404);
    await call('/admin/service-bookings/'+booking,buyer).expect(403);
    await call('/technician/jobs/'+booking+'/arrival',outsider,'post').send({code:'111111'}).expect(404);
  });

  it('keeps urgent service tickets private and returns completed and paid metrics separately',async()=>{
    const created=await call('/services/bookings/'+booking+'/support',buyer,'post').set('Idempotency-Key',randomUUID())
      .send({category:'safety',subject:'Machine casing concern',message:'The machine casing became unusually hot.'}).expect(200);
    const ticket=created.body.data.id;
    await call('/services/support/'+ticket+'/messages',outsider).expect(404);
    const queue=await call('/admin/service-support',operator).expect(200);
    expect(queue.body.data.items).toContainEqual(expect.objectContaining({id:ticket,priority:'urgent'}));
    await call('/admin/service-support/'+ticket+'/messages',operator,'post').set('Idempotency-Key',randomUUID())
      .send({message:'The service team is reviewing the report.'}).expect(200);
    const conversation=await call('/services/support/'+ticket+'/messages',buyer).expect(200);
    expect(conversation.body.data.items.map((message:{fromSupport:boolean})=>message.fromSupport)).toEqual([false,true]);
    const today=(await ctx.db.query<{today:string}>("SELECT (now() AT TIME ZONE 'Asia/Kolkata')::date::text AS today")).rows[0]!.today;
    const metrics='/admin/service-metrics?from='+today+'&to='+today;
    await call(metrics,buyer).expect(403);
    const result=await call(metrics,operator).expect(200);
    expect(result.body.data).toMatchObject({bookings:{total:1,confirmed:1,completed:0},payment:{paid_bookings:0}});
  });
});
