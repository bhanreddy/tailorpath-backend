import { createAssuredFixtureVerifier } from '../tests/helpers/adminAuth.js';
import { strict as assert } from 'node:assert';
import { randomBytes, randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { Pool } from 'pg';
import request from 'supertest';
import { createApp } from '../src/app.js';

const url = process.env.B2B_TEST_DATABASE_URL;
if (!url) throw new Error('Set B2B_TEST_DATABASE_URL to a disposable PostgreSQL cluster.');
const databaseName = 'tailorpath_b2b_' + randomBytes(8).toString('hex');
const target = new URL(url);
target.pathname = '/' + databaseName;
const control = new Pool({ connectionString: url, max: 1 });
const db = new Pool({ connectionString: target.toString(), max: 10 });
const read = (path: string) => readFile(new URL(path, import.meta.url), 'utf8');
const app = createApp({ dbOverride: db, authDeps: { verifyJwt: createAssuredFixtureVerifier(db) } });
const owner = randomUUID(), approver = randomUUID(), lowLimit = randomUUID(), finance = randomUUID(), outsider = randomUUID(), admin = randomUUID();
let created = false;
let buyerOrg: string;

const api = (method: 'get' | 'post' | 'patch', path: string, actor: string, org?: string) => {
  const call = request(app)[method]('/api/v1' + path).set('Authorization', 'Bearer ' + actor);
  return org ? call.set('X-Organization-Id', org) : call;
};
const command = (path: string, data: object, actor: string = owner, key: string = randomUUID(), org = buyerOrg, method: 'post' | 'patch' = 'post') =>
  api(method, path, actor, org).set('Idempotency-Key', key).send(data);
const date = (days: number) => new Date(Date.now() + days * 86400000).toISOString().slice(0, 10);

try {
  await control.query('CREATE DATABASE "' + databaseName + '"');
  created = true;
  await db.query(`DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_api') THEN CREATE ROLE tailorpath_api NOLOGIN; END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_worker') THEN CREATE ROLE tailorpath_worker NOLOGIN; END IF;
  END $$`);
  for (const file of ['../tests/helpers/supabase-shim.sql', '../schema.sql', '../seed.sql']) await db.query(await read(file));
  for (const user of [owner, approver, lowLimit, finance, outsider, admin]) {
    await db.query('INSERT INTO auth.users(id,email) VALUES($1,$2)', [user, user + '@example.test']);
    await api('get', '/profile', user).expect(200);
  }
  await db.query("INSERT INTO public.user_roles(user_id,role_id) SELECT $1,id FROM public.roles WHERE code='super_admin'", [admin]);

  const createOrg = async (name: string, actor: string) => (await api('post', '/organizations', actor)
    .send({ org_type: 'institution', trade_name: name, legal_name: name, business_address: {
      label: 'Institution accounts', recipient_name: 'Accounts office', phone_e164: '+919999999999',
      line1: 'Verification campus', city: 'Bengaluru', state: 'Karnataka', pin_code: '560001', latitude: null, longitude: null,
    } }).expect(201)).body.data.id as string;
  buyerOrg = await createOrg('Local school verification', owner);
  const otherOrg = await createOrg('Independent campus verification', outsider);
  await api('get', '/b2b/dashboard', owner, buyerOrg).expect(404);
  const application = (await api('post', '/partner/applications', owner).send({
    partner_type: 'institution', organization_id: buyerOrg, creation_key: randomUUID(),
    data: { name: 'Local school verification', description: 'Institutional verification fixture', institution_type: 'school',
      contact_phone: '+919999999999', city: 'Bengaluru', state: 'Karnataka', pin_code: '560001' },
  }).expect(201)).body.data.id;
  await api('post', '/partner/applications/' + application + '/submit', owner).expect(200);
  const review = '/admin/partner-applications/' + application + '/review';
  await api('post', review, admin).send({ action: 'start_review' }).expect(200);
  await api('post', review, admin).send({ action: 'approve', reason: 'Verified disposable fixture' }).expect(200);
  await api('get', '/b2b/dashboard', owner, buyerOrg).expect(200);
  await api('get', '/b2b/dashboard', outsider, buyerOrg).expect(403);

  const profile = { buyerType: 'education', procurementEmail: 'procure@example.test', financeEmail: 'finance@example.test' };
  await command('/b2b/profile', profile).expect(200);
  const unit = async (body: object) => (await command('/b2b/units', body).expect(200)).body.data.id as string;
  const department = await unit({ kind: 'department', code: 'UNIFORMS', name: 'Uniforms' });
  const campus = await unit({ kind: 'campus', code: 'NORTH', name: 'North campus' });
  const location = await unit({ kind: 'delivery_location', code: 'NORTH-DOCK', name: 'North receiving',
    parentId: campus, deliveryAddress: { line1: 'Verification road', city: 'Bengaluru', state: 'Karnataka', pinCode: '560001' } });
  const secondLocation = await unit({ kind: 'delivery_location', code: 'SOUTH-DOCK', name: 'South receiving',
    deliveryAddress: { line1: 'Second verification road', city: 'Bengaluru', state: 'Karnataka', pinCode: '560002' } });
  const secondDepartment = await unit({ kind: 'department', code: 'FACILITIES', name: 'Facilities' });
  await command('/b2b/budgets', { startsOn: date(-1), endsBefore: date(30), limitMinor: '100000' }).expect(200);
  await command('/b2b/budgets', { departmentId: department, startsOn: date(-1), endsBefore: date(30), limitMinor: '100000' }).expect(200);
  await command('/b2b/budgets', { startsOn: date(1), endsBefore: date(40), limitMinor: '100000' }).expect(409);
  await command('/b2b/approval-policies', {
    departmentId: department, category: 'uniforms', expiresInDays: 7, stages: [['authorized_approver']],
  }).expect(200);
  await command('/b2b/approval-policies', {
    departmentId: department, category: 'uniforms', minimumMinor: '80000', expiresInDays: 7,
    stages: [['authorized_approver'], ['finance_manager']],
  }).expect(200);

  const addMember = async (user: string) => (await db.query<{ id: string }>(`INSERT INTO public.organization_members
    (organization_id,user_id,member_role,joined_at) VALUES($1,$2,'staff',now()) RETURNING id`, [buyerOrg, user])).rows[0]!.id;
  const approverMembership = await addMember(approver);
  for (const [member, role, limit] of [
    [approverMembership, 'authorized_approver', '120000'],
    [await addMember(lowLimit), 'authorized_approver', '50000'],
    [await addMember(finance), 'finance_manager', '120000'],
  ]) await command('/b2b/role-assignments', { membershipId: member, departmentId: department, role, approvalLimitMinor: limit }).expect(200);
  await command('/b2b/role-assignments', {
    membershipId: approverMembership, departmentId: department, role: 'procurement_manager',
  }).expect(200);

  const draft = (estimatedMinor: string, title = 'Garments for two campuses') => ({
    departmentId: department, category: 'uniforms', title, purpose: 'Term uniform purchase', estimatedMinor, targetDelivery: date(14),
    lines: [
      { title: 'School uniforms', quantity: '1200', unit: 'piece', locationId: location, sizes: { M: 800, L: 400 }, requiresSample: true },
      { title: 'School uniforms', quantity: '800', unit: 'piece', locationId: secondLocation, sizes: { M: 300, L: 500 } },
    ],
  });
  const create = async (amount: string, actor = owner, title?: string) => (await command('/b2b/requisitions', draft(amount, title), actor).expect(201)).body.data.id as string;
  const readReq = async (id: string, actor = owner) => (await api('get', '/b2b/requisitions/' + id, actor, buyerOrg).expect(200)).body.data;
  const submit = (id: string, actor = owner, revision = 1) => command('/b2b/requisitions/' + id + '/submit', { revision }, actor).expect(200);
  const decide = (step: string, actor = approver, key = randomUUID()) => command('/b2b/approvals/' + step + '/approve', {}, actor, key);
  const first = await create('60000');
  const second = await create('60000');
  await submit(first);
  await submit(second);
  const firstSteps = (await readReq(first)).steps;
  const secondSteps = (await readReq(second)).steps;
  await decide(firstSteps[0].id, lowLimit).expect(403);
  await decide(firstSteps[0].id, owner).expect(403);
  await api('get', '/b2b/requisitions/' + first, outsider, otherOrg).expect(404);
  const keys = [randomUUID(), randomUUID()];
  const outcomes = await Promise.all([decide(firstSteps[0].id, approver, keys[0]), decide(secondSteps[0].id, approver, keys[1])]);
  assert.deepEqual(outcomes.map(res => res.status).sort(), [200, 409]);
  const succeeded = outcomes[0]!.status === 200 ? 0 : 1;
  const won = [first, second][succeeded]!;
  const step = [firstSteps, secondSteps][succeeded][0].id as string;
  await decide(step, approver, keys[succeeded]).expect(200);
  const budgets = (await api('get', '/b2b/budgets', owner, buyerOrg).expect(200)).body.data.items;
  assert.deepEqual(budgets.map((row: { reservedMinor: string }) => row.reservedMinor), ['60000', '60000']);
  assert.equal((await db.query('SELECT count(*)::int AS count FROM public.b2b_approval_decisions')).rows[0]?.count, 1);
  await command('/b2b/requisitions/' + won + '/withdraw', { revision: 1 }).expect(200);
  const released = (await api('get', '/b2b/budgets', owner, buyerOrg).expect(200)).body.data.items;
  assert.deepEqual(released.map((row: { reservedMinor: string }) => row.reservedMinor), ['0', '0']);

  const self = await create('60000', approver);
  await submit(self, approver);
  await decide((await readReq(self)).steps[0].id, approver).expect(403);
  const high = await create('90000');
  await submit(high);
  const higher = (await readReq(high)).steps;
  await decide(higher[1].id, finance).expect(409);
  assert.equal((await decide(higher[0].id).expect(200)).body.data.status, 'pending');
  assert.equal((await decide(higher[1].id, finance).expect(200)).body.data.status, 'approved');
  assert.equal((await readReq(high)).version.requirements[0].sizes.M, 800);
  assert.equal((await readReq(high)).version.requirements[1].locationId, secondLocation);
  await command('/b2b/requisitions/' + high, { ...draft('90000'), revision: 1 }, owner, randomUUID(), buyerOrg, 'patch').expect(409);

  const changes = await create('70000');
  await submit(changes);
  const stale = (await readReq(changes)).steps[0].id;
  await command('/b2b/approvals/' + stale + '/request_changes', { reason: 'Confirm garment sizes' }, approver).expect(200);
  await command('/b2b/requisitions/' + changes, { ...draft('70000', 'Updated sizes'), revision: 1 }, owner, randomUUID(), buyerOrg, 'patch').expect(200);
  await submit(changes, owner, 2);
  await decide(stale).expect(409);
  assert.equal((await api('get', '/b2b/requisitions/' + changes + '?revision=1', owner, buyerOrg).expect(200)).body.data.version.title, 'Garments for two campuses');
  await command('/b2b/requisitions', { ...draft('70000'), departmentId: secondDepartment }, approver).expect(403);

  const roles = await db.query(`SELECT has_table_privilege('authenticated','public.b2b_requisition_versions','SELECT') AS public_records,
    has_table_privilege('anon','public.institutional_quotes','SELECT') AS legacy_bids,
    has_function_privilege('authenticated','public.b2b_decide(uuid,uuid,uuid,uuid,text,text,text)','EXECUTE') AS approvals,
    has_table_privilege('tailorpath_api','public.b2b_budgets','UPDATE') AS database_mutation`);
  assert.deepEqual(roles.rows[0], { public_records: false, legacy_bids: false, approvals: false, database_mutation: false });
  const apiConnection = await db.connect();
  try {
    await apiConnection.query('BEGIN');
    await apiConnection.query('SET LOCAL ROLE tailorpath_api');
    assert.equal((await apiConnection.query('SELECT public.b2b_requisition_get($1,$2,$3,NULL) AS data', [owner, buyerOrg, high])).rows[0]?.data.status, 'approved');
    assert.equal((await apiConnection.query('SELECT public.b2b_requisition_get($1,$2,$3,NULL) AS data', [outsider, buyerOrg, high])).rows[0]?.data, null);
  } finally {
    await apiConnection.query('ROLLBACK');
    apiConnection.release();
  }
  console.log('PASS: verified institutional onboarding, tenant and department boundaries, capped independent approvals, revision history, budget contention and idempotent reservation release.');

  const suppliers: { actor: string; org: string }[] = [];
  for (let index = 0; index < 4; index += 1) {
    const actor = randomUUID();
    await db.query('INSERT INTO auth.users(id,email) VALUES($1,$2)', [actor, actor + '@example.test']);
    await api('get', '/profile', actor).expect(200);
    const title = 'Fixture supplier ' + index;
    const org = (await api('post', '/organizations', actor)
      .send({ org_type: 'vendor', trade_name: title, legal_name: title }).expect(201)).body.data.id as string;
    await db.query("UPDATE public.organizations SET verification_status='approved' WHERE id=$1", [org]);
    await db.query(`INSERT INTO public.vendors(organization_id,display_name,dispatch_pin_code,dispatch_state,verification_status,is_active)
      VALUES($1,$2,'560001','Karnataka','approved',true)`, [org, title]);
    suppliers.push({ actor, org });
  }
  const [one, two, three, uninvited] = suppliers as [typeof suppliers[number], typeof suppliers[number], typeof suppliers[number], typeof suppliers[number]];
  const ahead = (hours: number) => new Date(Date.now() + hours * 3_600_000).toISOString();
  const rfqRequest = { requisitionId: high, requisitionRevision: 1, visibility: 'restricted',
    supplierIds: [one.org, two.org, three.org], quoteDeadline: ahead(2), commercialTerms: 'Include packaging and transport in the line price.' };
  const rfq = (await command('/b2b/rfqs', rfqRequest).expect(201)).body.data.id as string;
  const buyerPath = '/b2b/rfqs/' + rfq, supplierPath = '/partner/b2b/rfqs/' + rfq;
  await api('get', supplierPath, one.actor, one.org).expect(404);
  await command(buyerPath + '/publish', { version: 1 }).expect(200);
  const supplierDetail = (await api('get', supplierPath, one.actor, one.org).expect(200)).body.data;
  assert.equal(supplierDetail.lines[0].deliveryPin, '560001');
  assert.equal(supplierDetail.lines[0].locationId, undefined);
  await api('get', supplierPath, uninvited.actor, uninvited.org).expect(404);
  const quoteInput = (version: number, unitMinor = '20') => ({
    rfqVersion: version, validUntil: ahead(20), leadDays: 7, paymentTerms: 'Pay after accepted delivery.',
    lines: [{ lineNo: 1, quantity: '1200', unitMinor, taxBps: 500 }, { lineNo: 2, quantity: '800', unitMinor, taxBps: 500 }],
  });
  const submitQuote = (supplier: typeof one, input: object) =>
    command(supplierPath + '/quotations', input, supplier.actor, randomUUID(), supplier.org);
  const quote1 = (await submitQuote(one, quoteInput(1)).expect(201)).body.data.id as string;
  const quote2 = (await submitQuote(two, quoteInput(1, '21')).expect(201)).body.data.id as string;
  const quote3 = (await submitQuote(three, quoteInput(1, '9000')).expect(201)).body.data.id as string;
  const quotationPath = '/partner/b2b/quotations/';
  await api('get', quotationPath + quote1, two.actor, two.org).expect(404);
  assert.equal((await api('get', buyerPath + '/comparison', owner, buyerOrg).expect(200)).body.data.items.length, 0);
  await command(buyerPath + '/threads/' + one.org, { message: 'Please confirm grading approach.' }).expect(200);
  await command(buyerPath + '/threads/' + one.org, { message: 'Confirmed. See revised quotation.' },
    one.actor, randomUUID(), one.org).expect(200);
  assert.equal((await api('get', buyerPath + '/threads/' + one.org, two.actor, two.org).expect(200)).body.data.items.length, 0);
  await command(buyerPath + '/amend', { version: 1, quoteDeadline: ahead(3), reason: 'Updated material specification',
    specifications: [{ lineNo: 1, specification: 'Cotton twill, approved shade sample required' }] }).expect(200);
  const historical = await api('get', supplierPath + '?version=1', one.actor, one.org).expect(200);
  assert.equal(historical.body.data.lines[0].specification, undefined);
  await command(quotationPath + quote1 + '/revise', { ...quoteInput(1), quoteVersion: 1 }, one.actor, randomUUID(), one.org).expect(409);
  for (const [supplier, quoteId, price] of [[one, quote1, '20'], [two, quote2, '21'], [three, quote3, '9000']] as const) {
    await command(quotationPath + quoteId + '/revise', { ...quoteInput(2, price), quoteVersion: 1,
      ...(supplier === three ? { deviations: 'Separate swatch approval needed' } : {}) }, supplier.actor, randomUUID(), supplier.org).expect(200);
  }
  assert.equal((await api('get', quotationPath + quote1 + '?version=1', one.actor, one.org).expect(200)).body.data.rfqVersion, 1);
  await assert.rejects(db.query('UPDATE public.b2b_quote_versions SET payment_terms=$2 WHERE quote_id=$1', [quote1, 'tamper']));
  await db.query("UPDATE public.institutional_requests SET quote_deadline=now()-interval '1 minute' WHERE id=$1", [rfq]);
  assert.equal((await db.query('SELECT public.b2b_expire_rfqs() AS count')).rows[0]?.count, 1);
  await command(quotationPath + quote2 + '/revise', { ...quoteInput(2), quoteVersion: 2 }, two.actor, randomUUID(), two.org).expect(409);
  assert.equal((await api('get', buyerPath + '/comparison', owner, buyerOrg).expect(200)).body.data.items.length, 3);

  const award = (quoteId: string, version: number, lines: { lineNo: number; quantity: string; sizes?: Record<string, number> }[], key = randomUUID(), actor = approver) =>
    command(buyerPath + '/awards', { rfqVersion: 2, quoteId, quoteVersion: version, reason: 'Verified specification and delivery offer', lines }, actor, key);
  await award(quote1, 1, [{ lineNo: 1, quantity: '1' }]).expect(409);
  const deviatingAward = { rfqVersion: 2, quoteId: quote3, quoteVersion: 2, reason: 'Verified specification and delivery offer',
    lines: [{ lineNo: 1, quantity: '20', sizes: { M: 20 } }] };
  const missingConsent = await command(buyerPath + '/awards', deviatingAward, approver).expect(409);
  assert.match(missingConsent.body.error.message, /Explicitly accept/);
  const exceedsBudget = await command(buyerPath + '/awards', { ...deviatingAward, acceptDeviations: true }, approver).expect(409);
  assert.match(exceedsBudget.body.error.message, /approved requisition amount/);
  const allocations = [{ lineNo: 1, quantity: '800', sizes: { M: 800 } }];
  const awardKeys = [randomUUID(), randomUUID()] as const;
  const awarders = [owner, approver] as const;
  const attempts = await Promise.all([award(quote1, 2, allocations, awardKeys[0], owner), award(quote2, 2, allocations, awardKeys[1], approver)]);
  assert.deepEqual(attempts.map(res => res.status).sort(), [201, 409]);
  const winner = attempts[0]!.status === 201 ? 0 : 1;
  const awardQuoteIds = [quote1, quote2] as const;
  const replay = await award(awardQuoteIds[winner]!, 2, allocations, awardKeys[winner]!, awarders[winner]!).expect(201);
  assert.equal(replay.body.data.id, attempts[winner]!.body.data.id);
  const remaining = [{ lineNo: 1, quantity: '400' }, { lineNo: 2, quantity: '800' }];
  assert.equal((await award(awardQuoteIds[1 - winner]!, 2, remaining).expect(201)).body.data.status, 'awarded');
  const tally = await db.query(`SELECT sum(l.quantity)::text AS quantity FROM public.b2b_rfq_award_lines l
    JOIN public.b2b_rfq_awards a ON a.id=l.award_id WHERE a.rfq_id=$1`, [rfq]);
  assert.equal(tally.rows[0]?.quantity, '2000.000');
  assert.equal((await api('get', supplierPath + '/awards', one.actor, one.org).expect(200)).body.data.items.length, 1);
  assert.equal((await api('get', supplierPath + '/awards', three.actor, three.org).expect(200)).body.data.items.length, 0);
  await command(buyerPath + '/cancel', { version: 2, reason: 'Already allocated' }).expect(409);
  assert.equal((await api('get', '/b2b/budgets', one.actor, one.org).expect(200)).body.data.items.length, 0);
  console.log('PASS: restricted RFQ visibility, sealed competing bids, private clarification, immutable amendments, late submission denial and concurrent multi-supplier awards totaling 2,000 units.');

  const winningSupplier = [one, two][winner]!;
  const otherSupplier = [one, two][1 - winner]!;
  const poKey = randomUUID();
  const openPo = () => command('/b2b/purchase-orders', { awardId: replay.body.data.id }, owner, poKey);
  const po = (await openPo().expect(201)).body.data.id as string;
  assert.equal((await openPo().expect(201)).body.data.id, po);
  await command('/b2b/purchase-orders', { awardId: replay.body.data.id }).expect(409);
  const poPath = '/b2b/purchase-orders/' + po, partnerPo = '/partner/b2b/purchase-orders/' + po;
  await api('get', partnerPo, winningSupplier.actor, winningSupplier.org).expect(404);
  await command(poPath + '/issue', {}).expect(409);
  await command(poPath + '/submit', {}).expect(200);
  await command(poPath + '/approve', {}).expect(403);
  await command(poPath + '/approve', {}, finance).expect(200);
  await command(poPath + '/issue', {}).expect(200);
  await api('get', partnerPo, otherSupplier.actor, otherSupplier.org).expect(404);
  await command(partnerPo + '/acknowledge', {}, winningSupplier.actor, randomUUID(), winningSupplier.org).expect(200);
  const getPo = async () => (await api('get', poPath, owner, buyerOrg).expect(200)).body.data;
  const document = await getPo();
  assert.equal(document.status, 'acknowledged');
  assert.equal(document.sampleGateSatisfied, false);
  assert.deepEqual(document.commercialSnapshot.lines[0].sizes, { M: 800 });
  assert.equal(document.commercialSnapshot.lines[0].deliveryAddress.line1, 'Verification road');
  await assert.rejects(db.query('UPDATE public.b2b_purchase_order_versions SET commercial_snapshot=$2 WHERE order_id=$1',
    [po, { totalMinor: '1' }]));
  const sampleRequest = { purchaseOrderId: po, lineNo: 1, quantity: 1, dueAt: ahead(8) };
  await command('/b2b/samples', { ...sampleRequest, kind: 'fabric_swatch' }).expect(422);
  const sample = (await command('/b2b/samples', { ...sampleRequest, kind: 'preproduction_garment' }).expect(201)).body.data.id as string;
  const samplePath = '/b2b/samples/' + sample;
  const submitSample = (supplier: typeof one, revision: number, physicalReference: string) =>
    command('/partner' + samplePath + '/submit', { revision, physicalReference }, supplier.actor, randomUUID(), supplier.org);
  await submitSample(otherSupplier, 0, 'WRONG SUPPLIER').expect(404);
  await submitSample(winningSupplier, 0, 'PHYSICAL-SAMPLE-01').expect(200);
  await command(samplePath + '/review', { revision: 1, decision: 'approved', observations: 'Review skipped' }).expect(409);
  await command(samplePath + '/inspect', { revision: 1 }).expect(200);
  await command(samplePath + '/review', { revision: 1, decision: 'rejected', observations: 'Shade outside the approved reference' }).expect(200);
  assert.equal((await getPo()).sampleGateSatisfied, false);
  await submitSample(winningSupplier, 1, 'PHYSICAL-SAMPLE-02').expect(200);
  await command(samplePath + '/inspect', { revision: 2 }).expect(200);
  await command(samplePath + '/review', { revision: 2, decision: 'approved', observations: 'Physical sample matched fabric and stitching criteria' }).expect(200);
  assert.equal((await getPo()).sampleGateSatisfied, true);
  assert.equal((await db.query('SELECT count(*)::int AS count FROM public.b2b_sample_reviews WHERE sample_id=$1', [sample])).rows[0]?.count, 2);
  console.log('PASS: exact price and size snapshots, independent PO approval, scoped supplier acknowledgement, and rejected-sample gating across resubmission.');

  const aggregate = await create('5000', owner, 'Snapshot import check');
  const importPath = '/b2b/requisitions/' + aggregate + '/size-import/';
  const csv = 'line_number,size,quantity\n1,M,700\n1,L,500\n2,M,360\n2,L,440\n';
  await command(importPath + 'preview', { revision: 1, csv: csv.replace('1,L,500', '1,M,500') }).expect(422);
  await command(importPath + 'preview', { revision: 1, csv: csv.replace('1,L,500', '1,=L,500') }).expect(422);
  await command(importPath + 'preview', { revision: 1, csv: csv.replace('1,L,500', '1,L,499') }).expect(422);
  const preview = await command(importPath + 'preview', { revision: 1, csv }).expect(200);
  assert.equal(preview.body.data.lines[0].sizes.M, 700);
  assert.equal((await readReq(aggregate)).version.requirements[0].sizes.M, 800);
  const importKey = randomUUID();
  const apply = () => command(importPath + 'apply', { revision: 1, csv }, owner, importKey);
  assert.equal((await apply().expect(200)).body.data.revision, 2);
  assert.equal((await apply().expect(200)).body.data.revision, 2);
  assert.equal((await readReq(aggregate)).version.requirements[0].sizes.M, 700);
  assert.equal((await api('get', '/b2b/requisitions/' + aggregate + '?revision=1', owner, buyerOrg).expect(200)).body.data.version.requirements[0].sizes.M, 800);
  console.log('PASS: aggregate size CSV dry run, duplicate and formula-label rejection, exact quantities and idempotent versioned import.');

  const durations = [];
  for (let index = 0; index < 40; index += 1) {
    const started = performance.now();
    await api('get', index % 2 === 0 ? buyerPath + '/comparison' : poPath, owner, buyerOrg).expect(200);
    durations.push(performance.now() - started);
  }
  durations.sort((left, right) => left - right);
  console.log(JSON.stringify({ workload: 'localhost RFQ comparison and PO detail, fixture data', samples: durations.length,
    p50Ms: Number(durations[19]!.toFixed(3)), p95Ms: Number(durations[37]!.toFixed(3)) }));
} finally {
  await db.end();
  if (created) await control.query('DROP DATABASE "' + databaseName + '"');
  await control.end();
}
