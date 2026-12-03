import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import request from 'supertest';
import { createApp } from '../../src/app.js';
import { UnauthorizedError } from '../../src/core/errors.js';
import { createTestDatabase, type TestPostgresContext } from '../helpers/pgliteDb.js';

describe('Backend API Foundation & Auth Boundaries', () => {
  let ctx: TestPostgresContext;
  const userId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1';
  const orgId = 'cccccccc-cccc-4ccc-8ccc-ccccccccccc1';
  const otherOrgId = 'cccccccc-cccc-4ccc-8ccc-ccccccccccc9';

  beforeAll(async () => {
    ctx = await createTestDatabase();
    await ctx.pg.exec(`
      INSERT INTO auth.users (id, email) VALUES ('${userId}', 'asha@tailorpath.test');
      INSERT INTO public.profiles (id, full_name, email) VALUES ('${userId}', 'Asha Tailor', 'asha@tailorpath.test');
      INSERT INTO public.user_roles (user_id, role_id)
      SELECT '${userId}', id FROM public.roles WHERE code = 'tailor_owner';
      INSERT INTO public.organizations (id, org_type, legal_name, trade_name, slug, verification_status, owner_user_id)
      VALUES
        ('${orgId}', 'tailor_business', 'Asha Stitch', 'Asha Boutique', 'asha-stitch', 'approved', '${userId}'),
        ('${otherOrgId}', 'tailor_business', 'Second Studio', 'Second Studio', 'second-studio', 'approved', '${userId}');
      INSERT INTO public.organization_members (organization_id, user_id, member_role, status)
      VALUES ('${orgId}', '${userId}', 'owner', 'active');
      INSERT INTO public.user_roles (user_id, role_id, organization_id)
      SELECT '${userId}', id, '${orgId}' FROM public.roles WHERE code = 'vendor_owner';
    `);
  });

  afterAll(async () => {
    await ctx?.pg.close();
  });

  function buildTestApp() {
    return createApp({
      dbOverride: ctx.db,
      authDeps: {
        verifyJwt: async (token: string) => {
          if (token === 'valid-token') {
            return { sub: userId, email: 'asha@tailorpath.test', aud: 'authenticated' };
          }
          throw new UnauthorizedError('Bad token');
        },
      },
    });
  }

  it('serves /api/v1/health, /api/v1/ready, /api/v1/version, and /api/v1/openapi.json with correlation headers', async () => {
    const app = buildTestApp();

    const healthRes = await request(app).get('/api/v1/health').set('X-Request-Id', 'req-test-123');
    expect(healthRes.status).toBe(200);
    expect(healthRes.headers['x-request-id']).toBe('req-test-123');
    expect(healthRes.body.data.status).toBe('ok');
    expect(healthRes.body.requestId).toBe('req-test-123');

    const readyRes = await request(app).get('/api/v1/ready');
    expect(readyRes.status).toBe(200);
    expect(readyRes.body.data.status).toBe('ready');
    expect(readyRes.body.data.database.connected).toBe(true);

    const openApiRes = await request(app).get('/api/v1/openapi.json');
    expect(openApiRes.status).toBe(200);
    expect(openApiRes.body.openapi).toBe('3.1.0');
    expect(openApiRes.body.paths['/health']).toBeDefined();
  });

  it('rejects unauthenticated and unauthorized workspace requests safely', async () => {
    const app = buildTestApp();

    const unauth = await request(app).get('/api/v1/auth/session');
    expect(unauth.status).toBe(401);
    expect(unauth.body.error.code).toBe('UNAUTHORIZED');

    const valid = await request(app)
      .get('/api/v1/auth/session')
      .set('Authorization', 'Bearer valid-token')
      .set('X-Organization-Id', orgId);
    expect(valid.status).toBe(200);
    expect(valid.body.data.userId).toBe(userId);
    expect(valid.body.data.roles).toContain('tailor_owner');
    expect(valid.body.data.roles).toContain('vendor_owner');
    expect(valid.body.data.activeOrganizationId).toBe(orgId);

    // Without active X-Organization-Id, org-scoped vendor_owner role must NOT leak globally
    const globalOnly = await request(app)
      .get('/api/v1/auth/session')
      .set('Authorization', 'Bearer valid-token');
    expect(globalOnly.status).toBe(200);
    expect(globalOnly.body.data.roles).toContain('tailor_owner');
    expect(globalOnly.body.data.roles).not.toContain('vendor_owner');

    const forbiddenWorkspace = await request(app)
      .get('/api/v1/auth/session')
      .set('Authorization', 'Bearer valid-token')
      .set('X-Organization-Id', otherOrgId);
    expect(forbiddenWorkspace.status).toBe(403);
    expect(forbiddenWorkspace.body.error.code).toBe('FORBIDDEN');

    const blockedOrigin = await request(app)
      .get('/api/v1/health')
      .set('Origin', 'https://evil.example.com');
    expect(blockedOrigin.status).toBe(403);
    expect(blockedOrigin.body.error.code).toBe('FORBIDDEN');
    expect(blockedOrigin.headers['x-request-id']).toBeTruthy();
  });

  it('keeps database diagnostics out of readiness responses and bounds client correlation identifiers', async () => {
    const unavailable = createApp({ dbOverride: {
      query: async () => { throw new Error('Private database connection diagnostics'); },
    } });
    const response = await request(unavailable).get('/api/v1/ready').set('X-Request-Id', 'x'.repeat(129)).expect(503);
    expect(response.body.data).toEqual({ status: 'degraded', database: { connected: false } });
    expect(response.headers['x-request-id']).toMatch(/^req_[0-9a-f-]{36}$/);
    await request(createApp({ dbOverride: null })).get('/api/v1/ready').expect(503);
  });

  it('computes deterministic CAD preview and validates out-of-range measurements cleanly as 422', async () => {
    const app = buildTestApp();

    const ok = await request(app)
      .post('/api/v1/cad/templates/princess_blouse_v1/preview')
      .send({
        measurementsCm: {
          bust_cm: 91.5,
          waist_cm: 76.0,
          shoulder_cm: 37.0,
          length_cm: 37.0,
          armhole_cm: 41.0,
          sleeve_length_cm: 23.0,
          apex_cm: 25.5,
        },
      });
    expect(ok.status).toBe(200);
    expect(ok.body.data.computedMetricsCm.quarter_bust_with_ease_cm).toBe(24.13);
    expect(ok.body.data.pieces).toHaveLength(4);

    const outOfRange = await request(app)
      .post('/api/v1/cad/templates/princess_blouse_v1/preview')
      .send({
        measurementsCm: {
          bust_cm: 10,
        },
      });
    expect(outOfRange.status).toBe(422);
    expect(outOfRange.body.error.code).toBe('VALIDATION_ERROR');

    const experimental = await request(app)
      .post('/api/v1/cad/templates/classic_shirt_v1/preview')
      .send({ measurementsCm: { bust_cm: 100 } });
    expect(experimental.status).toBe(404);
  });
});
