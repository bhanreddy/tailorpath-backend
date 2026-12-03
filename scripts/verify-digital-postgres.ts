import { strict as assert } from 'node:assert';
import { createHmac, randomBytes, randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { Pool, type PoolClient } from 'pg';
import request from 'supertest';
import { createApp } from '../src/app.js';
import { RevenueCatClient } from '../src/integrations/revenueCat.js';
import { reconcileDigitalAccount } from '../src/modules/digital/reconciliation.js';
import { claimNextJob, completeJob } from '../src/jobs/queue.js';

const url = process.env.DIGITAL_TEST_DATABASE_URL;
if (!url) throw new Error('Set DIGITAL_TEST_DATABASE_URL to a disposable PostgreSQL cluster with CREATE DATABASE privileges.');
const databaseName = 'tailorpath_digital_' + randomBytes(8).toString('hex');
const databaseUrl = new URL(url);
databaseUrl.pathname = '/' + databaseName;
const control = new Pool({ connectionString: url, max: 1 });
const db = new Pool({ connectionString: databaseUrl.toString(), max: 12 });
const read = (path: string) => readFile(new URL(path, import.meta.url), 'utf8');
let created = false;
const buyer = randomUUID(), other = randomUUID(), creator = randomUUID();
const purchasedCourse = randomUUID(), subscriptionOnlyCourse = randomUUID(), organizationCourse = randomUUID();
const courseProductId = randomUUID(), membershipId = randomUUID(), unconfiguredId = randomUUID();
const courseSkuId = randomUUID(), membershipSkuId = randomUUID();
const project = 'proj_digital_fixture', iosApp = 'app_digital_ios', androidApp = 'app_digital_android';
const secret = 'only-used-in-local-digital-tests';
const productRows = new Map<string, unknown>([
  ['prod_course_fixture', { id: 'prod_course_fixture', app_id: iosApp, store_identifier: 'course_fixture',
    state: 'active', type: 'one_time', one_time: { is_consumable: false } }],
  ['prod_membership_fixture', { id: 'prod_membership_fixture', app_id: androidApp, store_identifier: 'academy:monthly',
    state: 'active', type: 'subscription' }],
  ['prod_wrong_app', { id: 'prod_wrong_app', app_id: androidApp, store_identifier: 'invalid_fixture',
    state: 'active', type: 'non_consumable' }],
]);
const remote = new Map<string, { purchases: unknown[]; subscriptions: unknown[] }>();
let invalidPage = false;
const provider = new RevenueCatClient({
  projectId: project, environment: 'sandbox', apiSecret: secret, webhookSecret: secret,
  apps: { app_store: iosApp, play_store: androidApp }, salesEnabled: true,
}, async input => {
  const target = new URL(String(input));
  assert.equal(target.origin, 'https://api.revenuecat.com');
  const [, , , configuredProject, kind, id, collection] = target.pathname.split('/');
  assert.equal(configuredProject, project);
  if (kind === 'products') {
    const product = productRows.get(id!);
    return product ? Response.json(product) : new Response(null, { status: 404 });
  }
  assert.equal(kind, 'customers');
  assert.equal(target.searchParams.get('environment'), 'sandbox');
  const history = remote.get(id!);
  if (!history) return new Response(null, { status: 404 });
  const items = collection === 'purchases' ? history.purchases : history.subscriptions;
  return Response.json({ items, next_page: invalidPage ? 'https://untrusted.example.test/otp' : null });
});
const app = createApp({ dbOverride: db, digitalBilling: provider, authDeps: { verifyJwt: async token => ({ sub: token }) } });

function get(path: string, user = buyer) {
  return request(app).get('/api/v1' + path).set('Authorization', 'Bearer ' + user);
}

function post(path: string, user = buyer) {
  return request(app).post('/api/v1' + path).set('Authorization', 'Bearer ' + user);
}

async function data<T>(sql: string, parameters: unknown[] = [], client: Pool | PoolClient = db): Promise<T> {
  return (await client.query<{ data: T }>(sql, parameters)).rows[0]!.data;
}

async function inRole<T>(role: 'anon' | 'authenticated' | 'tailorpath_api' | 'tailorpath_worker', run: (client: PoolClient) => Promise<T>) {
  const client = await db.connect();
  try {
    await client.query('BEGIN');
    await client.query('SET LOCAL ROLE ' + role);
    return await run(client);
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
}

const isAllowed = (user: string, resource: string) => data<boolean>('SELECT public.digital_has_access($1,$2,$3,$4) AS data', [user, project, 'sandbox', resource]);
const timestamp = () => data<string>('SELECT clock_timestamp()::text AS data');
const runSnapshot = (account: string) => reconcileDigitalAccount(db, provider, account, randomUUID());

function notify(account: string, eventId: string, options: { appId?: string; env?: string; age?: number; valid?: boolean } = {}) {
  const payload = JSON.stringify({ api_version: '1.0', event: {
    id: eventId, type: 'NON_RENEWING_PURCHASE', app_id: options.appId ?? iosApp, store: 'APP_STORE',
    environment: options.env ?? 'SANDBOX', app_user_id: account, original_app_user_id: account,
  } });
  const time = Math.floor(Date.now() / 1000) - (options.age ?? 0);
  const signature = createHmac('sha256', options.valid === false ? 'incorrect' : secret).update(time + '.' + payload).digest('hex');
  return request(app).post('/api/v1/webhooks/revenuecat').set('Content-Type', 'application/json')
    .set('X-RevenueCat-Webhook-Signature', 't=' + time + ',v1=' + signature).send(payload);
}

try {
  await control.query('CREATE DATABASE "' + databaseName + '"');
  created = true;
  await db.query(`DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_api') THEN CREATE ROLE tailorpath_api NOLOGIN; END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_worker') THEN CREATE ROLE tailorpath_worker NOLOGIN; END IF;
  END $$`);
  const schema = await read('../schema.sql');
  const migrationStart = schema.indexOf('-- >>> BEGIN MIGRATION: 0058_digital_commerce_foundation.sql');
  assert.ok(migrationStart > 0, 'Regenerate schema.sql from the ordered migrations.');
  await db.query(await read('../tests/helpers/supabase-shim.sql'));
  await db.query(schema.slice(0, migrationStart));
  await db.query(await read('../seed.sql'));
  for (const user of [buyer, other, creator]) {
    await db.query('INSERT INTO auth.users(id,email) VALUES($1,$2)', [user, user + '@example.test']);
    await get('/profile', user).expect(200);
  }
  const instructor = await data<string>(`INSERT INTO public.creator_profiles(user_id,handle,display_name)
    VALUES($1,'verification_instructor','Verification instructor') RETURNING id AS data`, [creator]);
  for (const [index, course] of [purchasedCourse, subscriptionOnlyCourse, organizationCourse].entries()) {
    await db.query(`INSERT INTO public.courses(id,creator_id,slug,title,description,level,moderation_status)
      VALUES ($1,$2,$3,$4,'Fixture description','beginner','published')`, [course, instructor, 'fixture-' + index, 'Fixture ' + index]);
  }
  await db.query(`INSERT INTO public.content_entitlements(user_id,entitlement_type,target_id,source_channel,external_transaction_id)
    VALUES ($1,'course',$2,'web_gateway','legacy-unverified-fixture')`, [buyer, purchasedCourse]);
  await db.query(schema.slice(migrationStart));
  assert.equal(await data<number>('SELECT count(*)::int AS data FROM public.content_entitlements WHERE user_id=$1', [buyer]), 1);
  assert.equal(await isAllowed(buyer, purchasedCourse), false);
  for (const course of [purchasedCourse, subscriptionOnlyCourse, organizationCourse]) {
    await db.query('INSERT INTO public.digital_resources(id,course_id) VALUES($1,$1)', [course]);
  }
  await db.query(`INSERT INTO public.digital_products(id,code,kind,label,active) VALUES
    ($1,'fixture-course','course','Fixture Course',true),
    ($2,'fixture-membership','membership','Fixture Membership',true),
    ($3,'fixture-unconfigured','course','Fixture Unconfigured',true)`, [courseProductId, membershipId, unconfiguredId]);
  await db.query(`INSERT INTO public.digital_product_resources(product_id,resource_id) VALUES
    ($1,$3),($2,$3),($2,$4)`, [courseProductId, membershipId, purchasedCourse, subscriptionOnlyCourse]);
  await db.query(`INSERT INTO public.digital_store_skus(id,product_id,project_id,environment,store,provider_app_id,provider_product_id,store_sku,base_plan,sale_enabled)
    VALUES($1,$2,$3,'sandbox','app_store',$4,'prod_course_fixture','course_fixture',NULL,true),
          ($5,$6,$3,'sandbox','play_store',$7,'prod_membership_fixture','academy','monthly',true)`,
  [courseSkuId, courseProductId, project, iosApp, membershipSkuId, membershipId, androidApp]);
  await db.query("INSERT INTO public.digital_sku_storefronts VALUES($1,'IN','INR'),($2,'IN','INR')", [courseSkuId, membershipSkuId]);
  await assert.rejects(db.query('DELETE FROM public.digital_product_resources WHERE product_id=$1', [courseProductId]), { code: '23514' });
  await assert.rejects(db.query("UPDATE public.digital_store_skus SET store_sku='repurposed' WHERE id=$1", [courseSkuId]), { code: '23514' });
  const offer = (product: string, channel: string, country = 'IN') => get('/digital/products/' + product + '?channel=' + channel + '&country=' + country);
  assert.equal((await offer(courseProductId, 'ios').expect(200)).body.data.offer.sku, 'course_fixture');
  assert.equal((await offer(membershipId, 'android').expect(200)).body.data.offer.basePlan, 'monthly');
  for (const res of [
    await offer(courseProductId, 'web').expect(200), await offer(courseProductId, 'ios', 'US').expect(200),
    await offer(unconfiguredId, 'ios').expect(200), await offer(courseProductId, 'android').expect(200),
  ]) assert.equal(res.body.data.offer, null);
  const invalidProduct = randomUUID(), invalidSku = randomUUID();
  await db.query("INSERT INTO public.digital_products(id,code,kind,label,active) VALUES($1,'fixture-invalid','course','Fixture invalid',true)", [invalidProduct]);
  await db.query('INSERT INTO public.digital_product_resources(product_id,resource_id) VALUES($1,$2)', [invalidProduct, organizationCourse]);
  await db.query(`INSERT INTO public.digital_store_skus
    (id,product_id,project_id,environment,store,provider_app_id,provider_product_id,store_sku,sale_enabled)
    VALUES($1,$2,$3,'sandbox','app_store',$4,'prod_wrong_app','invalid_fixture',true)`, [invalidSku, invalidProduct, project, iosApp]);
  await db.query("INSERT INTO public.digital_sku_storefronts VALUES($1,'IN','INR')", [invalidSku]);
  assert.equal((await offer(invalidProduct, 'ios').expect(200)).body.data.offer, null);
  assert.equal(await isAllowed(buyer, purchasedCourse), false);
  assert.equal(await isAllowed(other, purchasedCourse), false);

  await request(app).post('/api/v1/digital/billing/session').send({}).expect(401);
  await post('/digital/purchases/verify').send({ success: true, productId: courseProductId }).expect(422);
  const account = (await post('/digital/billing/session').send({}).expect(200)).body.data.appUserId as string;
  const otherAccount = (await post('/digital/billing/session', other).send({}).expect(200)).body.data.appUserId as string;
  assert.notEqual(account, buyer);
  assert.notEqual(account, otherAccount);
  assert.equal((await post('/digital/billing/session').send({}).expect(200)).body.data.appUserId, account);

  const eventId = randomUUID();
  await notify(account, eventId, { valid: false }).expect(401);
  await notify(account, eventId, { age: 400 }).expect(401);
  await notify(account, eventId, { env: 'PRODUCTION' }).expect(202);
  await notify(account, eventId, { appId: 'app_unrelated' }).expect(202);
  assert.equal(await data<number>('SELECT count(*)::int AS data FROM public.digital_billing_events'), 0);

  await Promise.all(Array.from({ length: 8 }, () => notify(account, eventId).expect(202)));
  assert.equal(await data<number>('SELECT count(*)::int AS data FROM public.digital_billing_events'), 1);
  assert.equal(await data<number>("SELECT count(*)::int AS data FROM public.background_jobs WHERE job_type='digital.reconcile'"), 1);
  assert.equal(await isAllowed(buyer, purchasedCourse), false);
  const payment = {
    id: 'purch_course_fixture', customer_id: account, original_customer_id: account, product_id: 'prod_course_fixture',
    purchased_at: Date.now() - 60_000, status: 'owned', store_purchase_identifier: '100000000001', store: 'app_store',
    ownership: 'purchased', environment: 'sandbox', quantity: 1,
  };
  const subscription = {
    id: 'sub_fixture', customer_id: account, original_customer_id: account, product_id: 'prod_membership_fixture',
    current_period_starts_at: Date.now() - 60_000, current_period_ends_at: Date.now() + 60_000 * 60,
    gives_access: true, status: 'active', auto_renewal_status: 'will_not_renew',
    store_subscription_identifier: 'GPA.fixture.renewal1', store: 'play_store', ownership: 'purchased', environment: 'sandbox',
  };
  remote.set(account, { purchases: [payment], subscriptions: [subscription] });
  const pending = await claimNextJob(db, 'digital-verification');
  assert.equal(pending?.job_type, 'digital.reconcile');
  assert.equal(pending?.payload.billingAccountId, account);
  await runSnapshot(account);
  await completeJob(db, pending!.id);
  await Promise.all(Array.from({ length: 8 }, () => runSnapshot(account)));

  assert.equal(await isAllowed(buyer, purchasedCourse), true);
  assert.equal(await isAllowed(buyer, subscriptionOnlyCourse), true);
  assert.equal(await isAllowed(other, purchasedCourse), false);
  assert.equal(await data<boolean>('SELECT public.digital_has_access($1,$2,$3,$4) AS data',
    [buyer, project, 'production', purchasedCourse]), false);
  assert.equal(await data<number>('SELECT count(*)::int AS data FROM public.digital_store_records'), 2);
  assert.equal(await data<number>("SELECT count(*)::int AS data FROM public.audit_logs WHERE action='digital.provider_state.changed'"), 2);
  const first = (await get('/digital/entitlements?limit=1').expect('Cache-Control', 'private, no-store').expect(200)).body.data;
  assert.equal(first.items.length, 1);
  const rest = (await get('/digital/entitlements?limit=2&cursor=' + first.nextCursor).expect(200)).body.data;
  assert.equal(rest.items.length, 2);
  assert.equal(rest.nextCursor, null);
  assert.equal((await get('/digital/subscriptions').expect(200)).body.data.items[0].autoRenewal, 'will_not_renew');
  assert.equal((await get('/digital/purchases', other).expect(200)).body.data.items.length, 0);
  console.log('PASS: signed event retries created one job, one purchase record and one source per mapped benefit.');

  const durations: number[] = [];
  for (let index = 0; index < 60; index += 1) {
    const started = performance.now();
    const allowed = await isAllowed(index % 2 === 0 ? buyer : other, purchasedCourse);
    durations.push(performance.now() - started);
    assert.equal(allowed, index % 2 === 0);
  }
  durations.sort((a, b) => a - b);
  const percentile = (fraction: number) => Number(durations[Math.ceil(durations.length * fraction) - 1]!.toFixed(3));
  console.log(JSON.stringify({ case: 'local PostgreSQL entitlement lookup with fixture data',
    samples: durations.length, p50Ms: percentile(0.5), p95Ms: percentile(0.95) }));

  // Cross-account restore rejects provider records whose original owner is someone else.
  remote.set(otherAccount, { purchases: [{ ...payment, customer_id: otherAccount }], subscriptions: [] });
  const attempt = await post('/digital/purchases/restore', other).send({}).expect(202);
  assert.equal(attempt.body.data.queued, true);
  assert.equal((await post('/digital/purchases/restore', other).send({}).expect(202)).body.data.queued, false);
  await runSnapshot(otherAccount);
  assert.equal(await isAllowed(other, purchasedCourse), false);
  // Even a newly presented provider record cannot claim an already linked store transaction.
  remote.set(otherAccount, { purchases: [{ ...payment, id: 'purch_alias_fixture', customer_id: otherAccount,
    original_customer_id: otherAccount }], subscriptions: [] });
  await runSnapshot(otherAccount);
  assert.equal(await isAllowed(other, purchasedCourse), false);
  assert.equal(await data<number>('SELECT count(*)::int AS data FROM public.digital_store_records'), 2);
  console.log('PASS: cross-account restoration denied for transferred ownership and duplicate store transaction.');

  remote.set(otherAccount, { purchases: [{ ...payment, id: 'purch_pending_fixture', status: 'pending',
    customer_id: otherAccount, original_customer_id: otherAccount, store_purchase_identifier: '100000000002' }], subscriptions: [] });
  await runSnapshot(otherAccount);
  assert.equal(await isAllowed(other, purchasedCourse), false);
  assert.equal((await get('/digital/purchases', other).expect(200)).body.data.items[0].active, false);
  await post('/digital/purchases/verify', other).send({}).expect(202);
  remote.set(otherAccount, { purchases: [{ ...payment, id: 'purch_pending_fixture',
    customer_id: otherAccount, original_customer_id: otherAccount, store_purchase_identifier: '100000000002' }], subscriptions: [] });
  await runSnapshot(otherAccount);
  assert.equal(await isAllowed(other, purchasedCourse), true);
  console.log('PASS: a pending purchase stays locked and can be recovered after the provider reports ownership.');

  invalidPage = true;
  await assert.rejects(runSnapshot(account), /invalid pagination link/);
  invalidPage = false;
  assert.equal(await isAllowed(buyer, purchasedCourse), true);
  const delayedSnapshot = await timestamp();
  const expired = { ...subscription, status: 'expired', gives_access: false, current_period_ends_at: Date.now() - 1 };
  remote.set(account, { purchases: [payment], subscriptions: [expired] });
  await runSnapshot(account);
  assert.equal(await data<boolean>('SELECT public.digital_apply_snapshot($1,$2,$3,$4) AS data',
    [account, delayedSnapshot, '[]', 'stale-test']), false);
  assert.equal(await isAllowed(buyer, purchasedCourse), true);
  assert.equal(await isAllowed(buyer, subscriptionOnlyCourse), false);

  const org = await data<string>(`INSERT INTO public.organizations(org_type,slug,legal_name,trade_name,owner_user_id)
    VALUES('boutique','digital-fixture-studio','Fixture Studio LLC','Fixture studio',$1) RETURNING id AS data`, [creator]);
  await db.query("INSERT INTO public.organization_members(organization_id,user_id,member_role) VALUES($1,$2,'staff')", [org, buyer]);
  await db.query(`INSERT INTO public.digital_access_grants(user_id,resource_id,source,source_ref,organization_id,reason)
    VALUES($1,$2,'organization',$3,$3,'Disposable organization assignment')`, [buyer, organizationCourse, org]);
  assert.equal(await isAllowed(buyer, organizationCourse), true);
  assert.equal(await isAllowed(other, organizationCourse), false);
  await db.query("UPDATE public.organization_members SET status='removed' WHERE organization_id=$1 AND user_id=$2", [org, buyer]);
  assert.equal(await isAllowed(buyer, organizationCourse), false);
  assert.equal(await data<number>("SELECT count(*)::int AS data FROM public.audit_logs WHERE action='digital.access.granted'"), 1);
  await assert.rejects(db.query('DELETE FROM public.digital_access_grants WHERE resource_id=$1', [organizationCourse]), { code: '23514' });
  await db.query("UPDATE public.digital_access_grants SET revoked_at=now(),revocation_reason='Assignment ended' WHERE resource_id=$1", [organizationCourse]);
  assert.equal(await data<number>("SELECT count(*)::int AS data FROM public.audit_logs WHERE action='digital.access.revoked'"), 1);

  remote.set(account, { purchases: [payment], subscriptions: [{ ...subscription,
    store_subscription_identifier: 'GPA.fixture.renewal2', auto_renewal_status: 'will_renew' }] });
  await runSnapshot(account);
  assert.equal(await isAllowed(buyer, subscriptionOnlyCourse), true);
  assert.equal(await data<number>("SELECT count(*)::int AS data FROM public.digital_store_records WHERE kind='subscription'"), 1);
  await db.query("UPDATE public.digital_store_records SET verified_at=now()-interval '25 hours' WHERE billing_account_id=$1", [account]);
  assert.equal(await isAllowed(buyer, purchasedCourse), false);
  await runSnapshot(account);
  assert.equal(await isAllowed(buyer, purchasedCourse), true);
  await db.query('INSERT INTO public.course_enrollments(course_id,user_id) VALUES($1,$2)', [purchasedCourse, buyer]);
  remote.set(account, { purchases: [{ ...payment, status: 'refunded' }], subscriptions: [expired] });
  await runSnapshot(account);
  await runSnapshot(account);
  assert.equal(await isAllowed(buyer, purchasedCourse), false);
  assert.equal((await get('/digital/purchases').expect(200)).body.data.items[0].status, 'refunded');
  assert.equal(await data<number>('SELECT count(*)::int AS data FROM public.course_enrollments WHERE user_id=$1', [buyer]), 1);
  console.log('PASS: expiration, renewal, stale-state rejection, organization removal and duplicate refund reconciliation.');

  const session = randomUUID();
  await db.query('INSERT INTO auth.sessions(id,user_id,not_after) VALUES($1,$2,now()+interval \'1 hour\')', [session, buyer]);
  await db.query("INSERT INTO storage.objects(bucket_id,name) VALUES('course-assets',$1),('purchased-patterns',$1),('cad-exports',$1)", [buyer + '/payload.pdf']);
  for (const role of ['anon', 'authenticated'] as const) {
    await inRole(role, async client => {
      await client.query("SELECT set_config('request.jwt.claims',$1,true),set_config('request.jwt.claim.sub',$2,true)",
        [JSON.stringify({ sub: buyer, session_id: session, exp: Math.floor(Date.now() / 1000) + 3600 }), buyer]);
      if (role === 'authenticated') assert.equal(await data<string>('SELECT public.app_current_user_id() AS data', [], client), buyer);
      assert.equal(await data<number>(`SELECT count(*)::int AS data FROM storage.objects
        WHERE bucket_id IN ('course-assets','purchased-patterns')`, [], client), 0);
      assert.equal(await data<boolean>("SELECT has_table_privilege(current_user,'public.digital_store_records','SELECT') AS data", [], client), false);
      assert.equal(await data<boolean>("SELECT has_function_privilege(current_user,'public.digital_has_access(uuid,text,text,uuid)','EXECUTE') AS data", [], client), false);
    });
  }
  assert.equal(await inRole('tailorpath_api', client => data<boolean>(
    "SELECT has_function_privilege(current_user,'public.digital_apply_snapshot(uuid,timestamptz,jsonb,text)','EXECUTE') AS data", [], client)), false);
  const scheduled = await inRole('tailorpath_worker', client => data<number>(
    'SELECT public.digital_schedule_reconciliation($1,$2) AS data', [project, 'sandbox'], client));
  assert.equal(scheduled, 0);
  await db.query("UPDATE public.digital_billing_accounts SET next_refresh_at=now()-interval '1 minute' WHERE id=$1", [account]);
  const sweeps = await Promise.all(Array.from({ length: 4 }, () =>
    data<number>('SELECT public.digital_schedule_reconciliation($1,$2) AS data', [project, 'sandbox'])));
  assert.equal(sweeps.reduce((sum, count) => sum + count, 0), 1);
  console.log('PASS: direct Storage and PostgREST roles denied, snapshot writes segregated, concurrent sweeps queue once.');
} finally {
  await db.end();
  if (created) await control.query('DROP DATABASE "' + databaseName + '"');
  await control.end();
}
