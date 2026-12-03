import { randomUUID } from 'node:crypto';
import { SignJWT } from 'jose';
import request from 'supertest';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { createApp } from '../../src/app.js';
import { createDefaultJwtVerifier } from '../../src/middleware/authenticate.js';
import { createTestDatabase, type TestPostgresContext } from '../helpers/pgliteDb.js';

const issuer = 'https://identity-test.example/auth/v1';
const secret = 'fixture-only-secret-64b29b2cca1e4d48';
const key = new TextEncoder().encode(secret);

async function token(user: { id: string; session: string }, options?: { issuer?: string; expired?: boolean; audience?: string; secret?: string }) {
  return new SignJWT({ session_id: user.session, aal: 'aal2', amr: [{ method: 'totp', timestamp: Math.floor(Date.now() / 1000) }], user_metadata: { role: 'super_admin', phone_verified: true } })
    .setProtectedHeader({ alg: 'HS256' })
    .setSubject(user.id).setIssuer(options?.issuer ?? issuer).setAudience(options?.audience ?? 'authenticated')
    .setExpirationTime(options?.expired ? Math.floor(Date.now() / 1000) - 60 : '1h')
    .sign(options?.secret ? new TextEncoder().encode(options.secret) : key);
}

describe('Identity and workspace authorization through the real API', () => {
  let ctx: TestPostgresContext;
  let app: ReturnType<typeof createApp>;
  const owner = { id: randomUUID(), session: randomUUID(), email: 'owner@example.test', token: '' };
  const staff = { id: randomUUID(), session: randomUUID(), email: 'staff@example.test', token: '' };
  const other = { id: randomUUID(), session: randomUUID(), email: 'other@example.test', token: '' };
  const admin = { id: randomUUID(), session: randomUUID(), email: 'operator@example.test', token: '' };
  const unverified = { id: randomUUID(), session: randomUUID(), email: 'unverified@example.test', token: '' };
  const send = (method: 'get' | 'post' | 'patch' | 'delete', path: string, bearer = owner.token) =>
    request(app)[method](`/api/v1${path}`).set('Authorization', `Bearer ${bearer}`);
  const orgBody = { org_type: 'tailor_business', trade_name: 'Lotus Tailoring', legal_name: 'Lotus Tailoring' };

  beforeAll(async () => {
    ctx = await createTestDatabase();
    for (const user of [owner,staff,other,admin,unverified]) {
      await ctx.db.query('INSERT INTO auth.users(id,email,email_confirmed_at,phone) VALUES ($1,$2,CASE WHEN $3 THEN now() END,$4)',
        [user.id,user.email,user !== unverified,'919876543210']);
      await ctx.db.query('INSERT INTO auth.sessions(id,user_id) VALUES($1,$2)', [user.session,user.id]);
      user.token = await token(user);
    }
    app = createApp({ dbOverride: ctx.db, authDeps: { verifyJwt: createDefaultJwtVerifier({
      SUPABASE_URL: issuer.replace('/auth/v1',''), SUPABASE_JWT_SECRET: secret,
    }) } });
    await send('get','/profile',admin.token).expect(200);
    await ctx.db.query("INSERT INTO auth.mfa_factors(user_id,factor_type,status) VALUES ($1,'totp','verified')", [admin.id]);
    await ctx.db.query(`INSERT INTO public.user_roles(user_id,role_id)
      SELECT $1,id FROM public.roles WHERE code='admin'`, [admin.id]);
  });
  afterAll(async () => { await ctx?.pg.close(); });

  it('pins issuer, audience, signature and expiration and rejects missing and revoked authentication', async () => {
    await request(app).get('/api/v1/profile').expect(401);
    for (const opts of [{ issuer: 'https://unrelated.example/auth/v1' }, { expired: true }, { audience: 'anon' }, { secret: 'bad-test-secret' }]) {
      await send('get','/auth/session', await token(owner,opts)).expect(401);
    }
    const appSession = await send('get','/auth/session');
    expect(appSession.status).toBe(200);
    expect(appSession.body.data.roles).toEqual(['customer']);
    await send('get','/auth/session',await token({ ...owner, session: randomUUID() })).expect(401);
  });

  it('initializes profile, baseline role and preferences exactly once on concurrent requests', async () => {
    const calls = await Promise.all(Array.from({ length: 6 }, () => send('get','/profile',staff.token)));
    expect(calls.every((response) => response.status === 200)).toBe(true);
    expect(calls[0]?.body.data).toMatchObject({ email: staff.email, phone_e164: null, phone_verified: false, onboarding_completed: false });
    const check = await ctx.db.query(`SELECT (SELECT count(*)::int FROM public.profiles WHERE id=$1) AS profiles,
      (SELECT count(*)::int FROM public.user_roles WHERE user_id=$1) AS roles,
      (SELECT count(*)::int FROM public.user_preferences WHERE user_id=$1) AS preferences,
      (SELECT count(*)::int FROM public.notification_preferences WHERE user_id=$1) AS notifications`, [staff.id]);
    expect(check.rows[0]).toEqual({ profiles: 1, roles: 1, preferences: 1, notifications: 1 });
    const profile = await send('get','/profile',unverified.token).expect(200);
    expect(profile.body.data.email).toBe(null);
  });

  it('records onboarding consent once without assigning selected interests as roles', async () => {
    const body = { full_name: 'Asha Tailor', preferred_language: 'kn', interests: ['sell','technician'],
      consent: { version: '2026-11-phase02', terms: true, privacy: true } };
    for (const response of await Promise.all([send('post','/profile/onboarding/complete').send(body),
      send('post','/profile/onboarding/complete').send(body)])) expect(response.status).toBe(200);
    await send('patch','/profile').send({ account_status: 'active', role: 'super_admin', phone_verified: true }).expect(422);
    await send('get',`/profile/${staff.id}`).expect(404);
    await send('get','/admin/users').expect(403);
    const consents = await ctx.db.query('SELECT consent_type FROM public.consent_records WHERE user_id=$1 ORDER BY consent_type', [owner.id]);
    expect(consents.rows).toEqual([{ consent_type: 'privacy_policy' },{ consent_type: 'terms_of_service' }]);
  });

  it('sends Android queue work only for the current installation owner and enabled categories', async () => {
    const device = { installationId: randomUUID(), token: `fixture:${randomUUID()}` };
    await request(app).post('/api/v1/notifications/devices').send(device).expect(401);
    await send('post', '/notifications/devices').send(device).expect(200);
    await send('post', '/notifications/devices').send(device).expect(200);
    await send('post', '/notifications/devices', staff.token).send(device).expect(200);
    const staleRevoke = await send('delete', `/notifications/devices/${device.installationId}`).expect(200);
    expect(staleRevoke.body.data.revoked).toBe(false);

    await send('patch', '/preferences', staff.token).send({ notifications: { order_updates: false } }).expect(200);
    const { rows } = await ctx.db.query<{ id: string }>(`INSERT INTO public.notifications (user_id, category, title, body, payload)
      VALUES ($1,'system','Test','Test','{}'), ($2,'order','Test','Test','{}'),
        ($2,'system','Test','Test','{"marketing":true}'), ($2,'partner','Test','Test','{}') RETURNING id`, [owner.id, staff.id]);
    const queued = await ctx.db.query(`SELECT payload->>'notificationId' AS id FROM public.background_jobs
      WHERE job_type='notifications.android_delivery' AND payload->>'notificationId'=ANY($1::text[])`, [rows.map(({ id }) => id)]);
    expect(queued.rows).toEqual([{ id: rows[3]!.id }]);

    const revoked = await send('delete', `/notifications/devices/${device.installationId}`, staff.token).expect(200);
    expect(revoked.body.data.revoked).toBe(true);
  });

  it('isolates organizations, verifies invite recipients, prevents expiry/replay and protects the owner', async () => {
    const made = await send('post','/organizations').send(orgBody).expect(201);
    const org = made.body.data.id as string;
    await send('get',`/organizations/${org}`,other.token).expect(404);
    await send('get','/auth/session',other.token).set('X-Organization-Id',org).expect(403);
    await send('patch',`/organizations/${org}`,other.token).send({ trade_name: 'No' }).expect(403);
    await send('post',`/organizations/${org}/invitations`).send({ email: staff.email,target_role: 'owner' }).expect(422);
    const first = await send('post',`/organizations/${org}/invitations`).send({ email: staff.email,target_role: 'staff' }).expect(201);
    expect(first.body.data.invitation.token_hash).toBeUndefined();
    await send('post','/organizations/invitations/accept',other.token).send({ token: first.body.data.token }).expect(404);
    await ctx.db.query("UPDATE public.organization_invitations SET expires_at=now()-interval '1 hour' WHERE id=$1", [first.body.data.invitation.id]);
    await send('post','/organizations/invitations/accept',staff.token).send({ token: first.body.data.token }).expect(409);
    const second = await send('post',`/organizations/${org}/invitations`).send({ email: staff.email,target_role: 'staff' }).expect(201);
    await send('post','/organizations/invitations/accept',staff.token).send({ invitation_id: second.body.data.invitation.id }).expect(200);
    await send('post','/organizations/invitations/accept',staff.token).send({ token: second.body.data.token }).expect(409);
    const members = (await send('get',`/organizations/${org}/members`).expect(200)).body.data.items;
    const ownerMembership = members.find((item: { member_role: string }) => item.member_role === 'owner');
    const staffMembership = members.find((item: { member_role: string }) => item.member_role === 'staff');
    await send('delete',`/organizations/${org}/members/${ownerMembership.id}`,staff.token).expect(403);
    await send('delete',`/organizations/${org}/members/${ownerMembership.id}`).expect(409);
    await send('post',`/organizations/${org}/ownership-transfer`).send({ member_id: staffMembership.id,confirm: true }).expect(200);
    const changed = await send('get',`/organizations/${org}`,staff.token).expect(200);
    expect(changed.body.data.owner_user_id).toBe(staff.id);
    await send('post',`/admin/organizations/${org}/suspend`,admin.token).send({ reason: 'Test status' }).expect(200);
    await send('get',`/organizations/${org}`,staff.token).expect(404);
  });

  it('enforces address ownership, PIN formatting and concurrent delivery/service uniqueness', async () => {
    const details = { label: 'Home', recipient_name: 'Asha', phone_e164: '+919876543210', line1: '3 Silk Road',
      city: 'Bengaluru', state: 'Karnataka', pin_code: '560001', latitude: null, longitude: null };
    await send('post','/addresses').send({ ...details, pin_code: '000001' }).expect(422);
    const first = (await send('post','/addresses').send(details).expect(201)).body.data.id as string;
    const second = (await send('post','/addresses').send({ ...details,label: 'Studio' }).expect(201)).body.data.id as string;
    await send('get',`/addresses/${first}`,staff.token).expect(404);
    await send('delete',`/addresses/${first}`,staff.token).expect(404);
    const results = await Promise.all([
      send('patch',`/addresses/${first}/default`).send({ use: 'both' }),
      send('patch',`/addresses/${second}/default`).send({ use: 'both' }),
    ]);
    expect(results.map((item) => item.status)).toEqual([200,200]);
    const list = (await send('get','/addresses').expect(200)).body.data.items;
    expect(list.filter((row: { is_default: boolean }) => row.is_default)).toHaveLength(1);
    expect(list.filter((row: { is_service_default: boolean }) => row.is_service_default)).toHaveLength(1);
    await send('patch',`/addresses/${second}`).send({ ...details,label: 'Updated' }).expect(200);
    await send('delete',`/addresses/${second}`).expect(200);
    await send('get',`/addresses/${second}`).expect(404);
  });

  it('reviews applications transactionally and removes suspended roles from a still-valid session', async () => {
    const data = { name: 'Asha Repairs', description: 'Machine repairs and service', contact_phone: '+919812345678',
      years: 5, specialties: 'Mechanical', brands: 'Brother', service_areas: 'Bengaluru', availability: 'Weekdays' };
    const body = { partner_type: 'technician', creation_key: randomUUID(), data };
    const first = await send('post','/partner/applications').send(body).expect(201);
    const replay = await send('post','/partner/applications').send(body).expect(201);
    const id = first.body.data.id as string;
    expect(replay.body.data.id).toBe(id);
    const base = `/partner/applications/${id}`;
    const review = `/admin/partner-applications/${id}/review`;
    await send('get',base,other.token).expect(404);
    const submissions = await Promise.all([send('post',`${base}/submit`),send('post',`${base}/submit`)]);
    expect(submissions.map((item) => item.status)).toEqual([200,200]);
    await send('post',review).send({ action: 'approve',reason: 'Verified business scope' }).expect(403);
    await send('post',review,admin.token).send({ action: 'approve',reason: 'Verified business scope' }).expect(409);
    await send('post',review,admin.token).send({ action: 'start_review' }).expect(200);
    await send('post',review,admin.token).send({ action: 'request_changes',reason: 'Specify coverage' }).expect(200);
    await send('patch',base).send({ data: { service_areas: 'Bengaluru East' } }).expect(200);
    await send('post',`${base}/submit`).expect(200);
    await send('post',review,admin.token).send({ action: 'start_review' }).expect(200);
    await send('post',review,admin.token).send({ action: 'approve',reason: 'Coverage confirmed' }).expect(200);
    const workspaces = await send('get','/auth/workspaces').expect(200);
    expect(workspaces.body.data.workspaces.map((item: { id: string }) => item.id)).toContain('technician');
    const perms = await send('get','/auth/permissions').expect(200);
    expect(perms.body.data.permissions).toContain('bookings.accept');
    const history = await send('get',base).expect(200);
    expect(history.body.data.history.filter((item: { next_status: string }) => item.next_status === 'submitted')).toHaveLength(1);
    await send('post',review,admin.token).send({ action: 'suspend',reason: 'Test revocation' }).expect(200);
    const after = await send('get','/auth/permissions').expect(200);
    expect(after.body.data.permissions).not.toContain('bookings.accept');
    const audit = await ctx.db.query("SELECT action FROM public.audit_logs WHERE entity_id=$1 AND action='application.approved'", [id]);
    expect(audit.rows).toHaveLength(1);
  });

  it('blocks private document access at both API and Storage policy boundaries', async () => {
    const created = await send('post','/partner/applications',staff.token)
      .send({ partner_type: 'creator', creation_key: randomUUID() }).expect(201);
    const appId = created.body.data.id as string;
    await send('post',`/partner/applications/${appId}/documents?kind=certificate`,staff.token)
      .set('Content-Type','application/pdf').send(Buffer.from('invalid')).expect(422);
    const docId = randomUUID();
    const path = `${staff.id}/${appId}/${docId}`;
    await ctx.db.query(`INSERT INTO public.verification_documents(id,application_id,object_path,document_kind,file_type,file_size,status)
      VALUES($1,$2,$3,'certificate','application/pdf',32,'available')`, [docId,appId,path]);
    await ctx.db.query("INSERT INTO storage.objects(bucket_id,name) VALUES('verification-documents',$1)", [path]);
    await send('post',`/partner/applications/${appId}/documents/${docId}/access`,other.token).expect(404);
    await send('post',`/admin/partner-applications/${appId}/documents/${docId}/access`,other.token).expect(403);
    await ctx.pg.exec('BEGIN; SET LOCAL ROLE authenticated');
    try {
      await ctx.pg.query("SELECT set_config('request.jwt.claim.sub',$1,true)",[staff.id]);
      const objects = await ctx.pg.query("SELECT id FROM storage.objects WHERE bucket_id='verification-documents'");
      expect(objects.rows).toEqual([]);
      await expect(ctx.pg.query('SELECT * FROM public.verification_documents')).rejects.toThrow(/permission denied/);
    } finally { await ctx.pg.exec('ROLLBACK'); }
  });

  it('blocks account suspension bypass and persists privacy requests through operator processing', async () => {
    const body = { reason: 'Account access review' };
    await send('post',`/admin/users/${other.id}/suspend`,other.token).send(body).expect(403);
    await send('post',`/admin/users/${other.id}/suspend`,admin.token).send(body).expect(200);
    await send('get','/profile',other.token).expect(403);
    await send('post',`/admin/users/${other.id}/reactivate`,admin.token).send(body).expect(200);
    const first = await send('post','/account/deletion-request',other.token).expect(202);
    const again = await send('post','/account/deletion-request',other.token).expect(202);
    expect(again.body.data.id).toBe(first.body.data.id);
    const exp = await send('post','/account/data-export-request',other.token).expect(202);
    const base = `/admin/privacy-requests/${exp.body.data.id}/process`;
    await send('post',base,admin.token).send({ action: 'review',reason: 'Reviewed request' }).expect(200);
    await send('post',base,admin.token).send({ action: 'prepare',reason: 'Identity export prepared' }).expect(200);
    const exportPath = `/account/privacy-requests/${exp.body.data.id}/export`;
    await send('get',exportPath,owner.token).expect(404);
    const result = await send('get',exportPath,other.token).expect(200);
    expect(result.body.data.profile).toMatchObject({ id: other.id });
  });

  it('requires retention review and records real Auth erasure before completing a deletion', async () => {
    const user = { id: randomUUID(), session: randomUUID() };
    await ctx.db.query('INSERT INTO auth.users(id,email) VALUES($1,$2)', [user.id,'delete-fixture@example.test']);
    await ctx.db.query('INSERT INTO auth.sessions(id,user_id) VALUES($1,$2)', [user.session,user.id]);
    const bearer = await token(user);
    const item = await send('post','/account/deletion-request',bearer).expect(202);
    const id = item.body.data.id as string;
    const base = `/admin/privacy-requests/${id}/process`;
    const reason = 'Disposable retention workflow';
    await send('post',base,admin.token).send({ action: 'finalize',reason }).expect(409);
    await send('post',base,admin.token).send({ action: 'review',reason }).expect(200);
    const review = await send('post',base,admin.token).send({ action: 'anonymize',reason }).expect(200);
    expect(review.body.data.status).toBe('retention_review');
    await send('get','/profile',bearer).expect(403);
    for (const attempt of [1,2]) {
      const queued = await send('post',base,admin.token).send({ action: 'finalize',reason }).expect(200);
      expect(queued.body.data.status, `finalization attempt ${attempt}`).toBe('auth_erasure_queued');
    }
    const jobs = await ctx.db.query("SELECT id FROM public.background_jobs WHERE job_type='identity.auth_erasure' AND payload->>'requestId'=$1", [id]);
    expect(jobs.rows).toHaveLength(1);
    const pending = await ctx.db.query('SELECT public.identity_auth_erasure_complete($1) AS complete', [id]);
    expect(pending.rows[0]?.complete).toBe(false);
    // Stand in for the managed Auth side effect. The real remote API requires staging credentials.
    await ctx.db.query('UPDATE auth.users SET deleted_at=now() WHERE id=$1', [user.id]);
    const completed = await ctx.db.query('SELECT public.identity_auth_erasure_complete($1) AS complete', [id]);
    expect(completed.rows[0]?.complete).toBe(true);
    await send('get','/profile',bearer).expect(401);
  });

  it('serves public discovery without credentials and exposes a generated documented route', async () => {
    const categories = await request(app).get('/api/v1/public/service-categories').expect(200);
    expect(categories.body.data.items.length).toBeGreaterThan(0);
    await request(app).get('/api/v1/public/stores').expect(200);
    await request(app).get('/api/v1/public/tutorials').expect(200);
    const contract = await request(app).get('/api/v1/openapi.json').expect(200);
    expect(contract.body.paths['/public/service-categories'].get.security).toEqual([]);
    expect(contract.body.paths['/admin/partner-applications/{id}/review'].post.security).toHaveLength(1);
  });
});
