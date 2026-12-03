import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { performance } from 'node:perf_hooks';
import { SignJWT } from 'jose';
import { Pool } from 'pg';
import request from 'supertest';
import { createApp } from '../src/app.js';
import { createDefaultJwtVerifier } from '../src/middleware/authenticate.js';

const url = process.env.ADMIN_TEST_DATABASE_URL;
if (!url) throw new Error('Set ADMIN_TEST_DATABASE_URL to a disposable PostgreSQL instance.');
const databaseName = 'tailorpath_admin_' + randomUUID().replaceAll('-', '');
const databaseUrl = new URL(url);
databaseUrl.pathname = '/' + databaseName;
const control = new Pool({ connectionString: url });
const db = new Pool({ connectionString: databaseUrl.toString() });
const apiDb = new Pool({ connectionString: databaseUrl.toString(), options: '-c role=tailorpath_api' });
const issuer = 'https://phase12-fixture.example';
const secret = 'disposable-integration-test-jwt-key';
const app = createApp({ dbOverride: apiDb, authDeps: { verifyJwt: createDefaultJwtVerifier({
  SUPABASE_URL: issuer, SUPABASE_JWT_SECRET: secret,
}) } });
const go = (method: 'get' | 'post', path: string, token: string) =>
  request(app)[method]('/api/v1' + path).set('Authorization', 'Bearer ' + token);
const endpoint = '/admin/security';
const workflow = endpoint + '/role-changes';
const read = (path: string) => readFile(new URL(path, import.meta.url), 'utf8');
let created = false;

type Actor = { user: string; session: string; token: string };
async function sign(user: string, session: string, assurance = 'aal2', totpAge = 0) {
  return new SignJWT({
    session_id: session, aal: assurance,
    amr: [{ method: assurance === 'aal2' ? 'totp' : 'oauth', timestamp: Math.floor(Date.now()/1000) - totpAge }],
    user_metadata: { role: 'super_admin', permissions: ['admin.roles.execute','commerce.finance'] },
  }).setSubject(user).setIssuer(issuer + '/auth/v1').setAudience('authenticated')
    .setProtectedHeader({ alg: 'HS256' }).setIssuedAt().setExpirationTime('1h').sign(new TextEncoder().encode(secret));
}
async function actor(role = 'customer', label = role): Promise<Actor> {
  const user = randomUUID();
  const session = randomUUID();
  await db.query('INSERT INTO auth.users(id,email) VALUES($1,$2)', [user, label + '@example.test']);
  await db.query('INSERT INTO auth.sessions(id,user_id) VALUES($1,$2)', [session, user]);
  await db.query("INSERT INTO auth.mfa_factors(user_id,factor_type,status) VALUES ($1,'totp','verified')", [user]);
  const token = await sign(user,session);
  await go('get','/profile',token).expect(200);
  await db.query('INSERT INTO public.user_roles(user_id,role_id) SELECT $1,id FROM public.roles WHERE code=$2 ON CONFLICT DO NOTHING', [user,role]);
  return { user, session, token };
}
function requestChange(actor: Actor, body: object, key = randomUUID()) {
  return go('post',workflow,actor.token).set('Idempotency-Key',key).send(body);
}
function transition(actor: Actor, id: string, action: string) {
  return go('post',workflow+'/'+id+'/transition',actor.token).send({ action, reason: 'Reviewed disposable fixture' });
}

try {
  await control.query('CREATE DATABASE "' + databaseName + '"');
  created = true;
  await db.query(`DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_api') THEN CREATE ROLE tailorpath_api NOLOGIN BYPASSRLS; END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_worker') THEN CREATE ROLE tailorpath_worker NOLOGIN BYPASSRLS; END IF;
  END $$`);
  for (const file of ['../tests/helpers/supabase-shim.sql', '../schema.sql', '../seed.sql']) await db.query(await read(file));

  const [requester, reviewer, executor, target, support, finance, superAdmin] = await Promise.all([
    actor('admin_access_requester'), actor('admin_access_reviewer'), actor('admin_access_executor'),
    actor('customer', 'target-verified-contact'), actor('support_agent'), actor('finance_operator'), actor('super_admin'),
  ]);

  await request(app).get('/api/v1/admin/security/session').expect(401);
  const aal1 = await sign(superAdmin.user, superAdmin.session, 'aal1');
  assert.equal((await go('get','/admin/users',aal1).expect(403)).body.error.code, 'ADMIN_MFA_REQUIRED');
  const staleTotp = await sign(requester.user,requester.session,'aal2',301);
  await go('get', endpoint + '/session', staleTotp).expect(200);
  assert.equal((await go('post',workflow,staleTotp).send({}).expect(403)).body.error.code,'ADMIN_STEP_UP_REQUIRED');
  await go('get','/admin/payments',support.token).expect(403);
  await go('get','/admin/payments',finance.token).expect(200);
  await go('get','/studio/orders',superAdmin.token).expect(403);
  await go('get',endpoint+'/session',target.token).expect(403);
  const grantedBefore = await go('get',endpoint+'/session',superAdmin.token).expect(200);
  assert(!grantedBefore.body.data.permissions.includes('admin.roles.execute'));

  await db.query(`INSERT INTO public.roles(code,name,description,scope) VALUES
    ('masked_identity_reader','Fixture masked identity reader','Testing field masking','platform_ops')`);
  await db.query(`INSERT INTO public.role_permissions(role_id,permission_id)
    SELECT r.id,p.id FROM public.roles r CROSS JOIN public.permissions p
    WHERE r.code='masked_identity_reader' AND p.code IN ('admin.access','users.read')`);
  const maskedReader = await actor('masked_identity_reader');
  const maskedDetail = await go('get','/admin/users/'+target.user,maskedReader.token).expect(200);
  assert.equal(maskedDetail.body.data.email,null);
  assert.equal(maskedDetail.body.data.phone_e164,null);
  assert.equal((await go('get','/admin/users?search=target-verified-contact',maskedReader.token).expect(200)).body.data.items.length,0);
  assert.equal((await go('get','/admin/users?search=target-verified-contact',superAdmin.token).expect(200)).body.data.items[0].id,target.user);

  const orgs = [randomUUID(),randomUUID()];
  for (const id of orgs) await db.query(`INSERT INTO public.organizations(id,org_type,legal_name,trade_name,slug,owner_user_id)
    VALUES ($1,'vendor','Internal name','Public trade name',$2,$3)`, [id, id, target.user]);
  const body = { targetUserId: target.user, role: 'admin_org_reviewer', organizationId: orgs[0], operation: 'grant', reason: 'Assigned organization' };
  const key = randomUUID();
  const requests = await Promise.all(Array.from({ length: 4 }, () => requestChange(requester,body,key).expect(201)));
  const approvalId = requests[0]!.body.data.id as string;
  assert(requests.every((response) => response.body.data.id===approvalId));
  await requestChange(requester,{...body,organizationId:orgs[1]},key).expect(409);
  await requestChange(requester,{...body,role:'super_admin'}).expect(422);
  await transition(requester,approvalId,'approve').expect(403);
  await transition(executor,approvalId,'execute').expect(409);
  await transition(reviewer,approvalId,'review').expect(200);
  await Promise.all([transition(reviewer,approvalId,'approve').expect(200),transition(reviewer,approvalId,'approve').expect(200)]);
  await transition(reviewer,approvalId,'execute').expect(403);
  await db.query('DELETE FROM auth.mfa_factors WHERE user_id=$1',[target.user]);
  await transition(executor,approvalId,'execute').expect(409);
  await db.query("INSERT INTO auth.mfa_factors(user_id,factor_type,status) VALUES ($1,'totp','verified')",[target.user]);
  const executions = await Promise.all(Array.from({ length: 4 }, () => transition(executor,approvalId,'execute').expect(200)));
  assert(executions.every((res) => res.body.data.status==='executed' && res.body.data.executedBy===executor.user));
  const scope = await go('get',endpoint+'/organizations/'+orgs[0],target.token).expect(200);
  assert.deepEqual(Object.keys(scope.body.data).sort(), ['active','id','organizationType','tradeName','verificationStatus'].sort());
  await go('get',endpoint+'/organizations/'+orgs[1],target.token).expect(404);
  await go('get','/admin/users',target.token).expect(403);
  await go('get',endpoint+'/organizations/'+orgs[1],target.token).set('X-Organization-Id',orgs[1]!).expect(403);
  const log = await go('get',endpoint+'/audit?entityId='+approvalId,superAdmin.token).expect(200);
  assert.equal(log.body.data.items.filter((row: {action:string}) => row.action==='admin.role_change.executed').length,1);
  await go('get',endpoint+'/audit?entityId='+approvalId,support.token).expect(403);

  const revokeBody = {...body,operation:'revoke'};
  const approve = async (data: object) => {
    const id = (await requestChange(requester,data).expect(201)).body.data.id as string;
    await transition(reviewer,id,'review').expect(200);
    await transition(reviewer,id,'approve').expect(200);
    return id;
  };
  const prior = await approve(revokeBody);
  await assert.rejects(db.query('UPDATE public.admin_role_changes SET target_user_id=$2 WHERE id=$1',[prior,finance.user]),{code:'TP409'});
  const fixtureClock = await db.connect();
  try {
    await fixtureClock.query('BEGIN');
    await fixtureClock.query('ALTER TABLE public.admin_role_changes DISABLE TRIGGER trg_admin_protect_role_change_terms');
    await fixtureClock.query("UPDATE public.admin_role_changes SET expires_at=now()-interval '1 second' WHERE id=$1",[prior]);
    await fixtureClock.query('ALTER TABLE public.admin_role_changes ENABLE TRIGGER trg_admin_protect_role_change_terms');
    await fixtureClock.query('COMMIT');
  } catch (problem) {
    await fixtureClock.query('ROLLBACK');
    throw problem;
  } finally {
    fixtureClock.release();
  }
  await transition(executor,prior,'execute').expect(409);
  const revokedId = await approve(revokeBody);
  await transition(executor,revokedId,'execute').expect(200);
  await go('get', endpoint+'/organizations/'+orgs[0],target.token).expect(403);
  await go('get','/profile',target.token).expect(200);

  const staleId = await approve({...body,organizationId:orgs[1]});
  await db.query(`INSERT INTO public.role_permissions(role_id,permission_id) SELECT r.id,p.id
    FROM public.roles r CROSS JOIN public.permissions p WHERE r.code='admin_org_reviewer' AND p.code='users.read'`);
  assert.equal((await transition(executor,staleId,'execute').expect(200)).body.data.status,'stale');

  const selfChecker = await actor('admin_access_requester','both-permissions');
  await db.query("INSERT INTO public.user_roles(user_id,role_id) SELECT $1,id FROM public.roles WHERE code='admin_access_reviewer'",[selfChecker.user]);
  const selfId = (await requestChange(selfChecker,{...body,organizationId:orgs[1]}).expect(201)).body.data.id as string;
  await transition(selfChecker,selfId,'review').expect(403);
  await transition(reviewer,selfId,'request_revision').expect(200);
  await transition(reviewer,selfId,'approve').expect(409);

  await assert.rejects(apiDb.query('DELETE FROM public.audit_logs WHERE entity_id=$1',[approvalId]),{code:'42501'});
  await assert.rejects(apiDb.query('UPDATE public.user_roles SET is_active=false WHERE user_id=$1',[executor.user]),{code:'42501'});
  await assert.rejects(apiDb.query('SELECT * FROM public.admin_role_changes'),{code:'42501'});

  const dataApi = await db.connect();
  try {
    await dataApi.query('BEGIN');
    await dataApi.query('SET LOCAL ROLE authenticated');
    await dataApi.query('SELECT set_config(\'request.jwt.claim.sub\',$1,true)',[superAdmin.user]);
    await dataApi.query('SAVEPOINT before_private_read');
    await assert.rejects(dataApi.query('SELECT id FROM public.profiles WHERE id=$1',[target.user]),{code:'42501'});
    await dataApi.query('ROLLBACK TO SAVEPOINT before_private_read');
    await assert.rejects(dataApi.query('SELECT public.admin_has_permission($1,$2,$3)',[superAdmin.user,'users.read',null]),{code:'42501'});
    await dataApi.query('ROLLBACK');
  } finally {
    dataApi.release();
  }

  const suspend = (dbClient: Pool, enabled: boolean) => dbClient.query(
    'SELECT public.admin_set_access_suspension($1,$2,$3,$4,$5) AS changed',
    [superAdmin.user,support.user,enabled,'Disposable incident verification','phase12-test']);
  await assert.rejects(suspend(apiDb,true),{code:'42501'});
  assert.equal((await suspend(db,true)).rows[0]?.changed,true);
  await go('get',endpoint+'/session',support.token).expect(403);
  await go('get','/profile',support.token).expect(200);
  assert.equal((await suspend(db,false)).rows[0]?.changed,true);
  await go('get',endpoint+'/session',support.token).expect(403);
  const recoverySession = randomUUID();
  await db.query('INSERT INTO auth.sessions(id,user_id) VALUES($1,$2)',[recoverySession,support.user]);
  await go('get',endpoint+'/session',await sign(support.user,recoverySession)).expect(200);
  await go('post',endpoint+'/session/revoke',reviewer.token).send({ reason:'End verified fixture session' }).expect(200);
  assert.equal((await go('get',endpoint+'/session',reviewer.token).expect(403)).body.error.code,'ADMIN_SESSION_INACTIVE');
  await go('get','/profile',reviewer.token).expect(200);
  await db.query('UPDATE auth.sessions SET created_at=now()-interval \'9 hours\' WHERE id=$1',[superAdmin.session]);
  await go('get','/admin/users',superAdmin.token).expect(403);
  await db.query('DELETE FROM auth.mfa_factors WHERE user_id=$1',[finance.user]);
  assert.equal((await go('get','/admin/payments',finance.token).expect(403)).body.error.code,'ADMIN_MFA_REQUIRED');
  await db.query('DELETE FROM auth.sessions WHERE id=$1',[finance.session]);
  await go('get','/admin/payments',finance.token).expect(401);

  const durations: number[] = [];
  for (let i=0;i<25;i++) {
    const start = performance.now();
    await go('get',endpoint+'/session',executor.token).expect(200);
    durations.push(performance.now()-start);
  }
  durations.sort((a,b) => a-b);
  console.log('Administrative session HTTP latency on the disposable local database, 25 sequential calls:',
    { medianMs: Number(durations[12]!.toFixed(2)), p95Ms: Number(durations[23]!.toFixed(2)) });
  console.log('Administrative identity, permission revocation, scoped resources, field masking, maker-checker, concurrent retries, and audit protection passed.');
} finally {
  await apiDb.end();
  await db.end();
  try { if (created) await control.query('DROP DATABASE "' + databaseName + '"'); }
  finally { await control.end(); }
}
