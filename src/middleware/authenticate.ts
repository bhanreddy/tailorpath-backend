import type { NextFunction, Request, Response } from 'express';
import { createRemoteJWKSet, jwtVerify, type JWTPayload } from 'jose';
import { env } from '../config/env.js';
import { ForbiddenError, ServiceUnavailableError, UnauthorizedError } from '../core/errors.js';
import type { AuthContext } from '../core/express.d.js';
import type { DatabaseClient } from '../database/pool.js';
import { getPool } from '../database/pool.js';

import { z } from 'zod';

const uuid = z.uuid();
const authenticationMethods = z.array(z.object({
  method: z.string(),
  timestamp: z.number().int().nonnegative(),
})).max(32);

export type JwtVerifier = (token: string) => Promise<JWTPayload>;


export function createDefaultJwtVerifier(config: {
  SUPABASE_URL?: string; SUPABASE_JWKS_URL?: string; SUPABASE_JWT_SECRET?: string;
} = env): JwtVerifier {
  const expectedIssuer = config.SUPABASE_URL ? `${config.SUPABASE_URL.replace(/\/$/, '')}/auth/v1` : undefined;
  const jwksUrl = config.SUPABASE_JWKS_URL ?? (expectedIssuer ? `${expectedIssuer}/.well-known/jwks.json` : undefined);
  const useAsymmetric = Boolean(config.SUPABASE_JWKS_URL || (jwksUrl && !config.SUPABASE_JWT_SECRET));
  const jwks = useAsymmetric && jwksUrl ? createRemoteJWKSet(new URL(jwksUrl), {
    timeoutDuration: 3_000, cooldownDuration: 5_000, cacheMaxAge: 5 * 60_000,
  }) : null;

  return async (token: string): Promise<JWTPayload> => {
    if (!expectedIssuer) throw new UnauthorizedError('Authentication issuer is not configured.');
    if (jwks) {
      const { payload } = await jwtVerify(token, jwks, {
        algorithms: ['ES256', 'RS256'],
        issuer: expectedIssuer,
        audience: 'authenticated',
        requiredClaims: ['sub', 'exp', 'session_id'],
      });
      return payload;
    }

    if (config.SUPABASE_JWT_SECRET) {
      const secretKey = new TextEncoder().encode(config.SUPABASE_JWT_SECRET);
      const { payload } = await jwtVerify(token, secretKey, {
        algorithms: ['HS256'],
        issuer: expectedIssuer,
        audience: 'authenticated',
        requiredClaims: ['sub', 'exp', 'session_id'],
      });
      return payload;
    }

    throw new UnauthorizedError('Authentication verifier is not configured.');
  };
}

export async function loadUserAuthContext(
  db: DatabaseClient,
  userId: string,
  tokenExp?: number,
  requestedOrgId?: string
): Promise<AuthContext> {
  const profileResult = await db.query<{
    id: string;
    email: string | null;
    account_status: string;
  }>(
    `SELECT id, email, account_status FROM public.profiles WHERE id = $1 LIMIT 1`,
    [userId]
  );

  const profile = profileResult.rows[0];
  if (!profile) {
    throw new UnauthorizedError('User profile not found.');
  }
  if (profile.account_status !== 'active') {
    throw new ForbiddenError('Account is suspended or pending deletion.');
  }

  const orgRes = await db.query<{
    organization_id: string;
    org_type: string;
    member_role: string;
    trade_name: string;
    verification_status: string;
  }>(
    `SELECT om.organization_id, o.org_type, om.member_role, o.trade_name, o.verification_status
     FROM public.organization_members om
     JOIN public.organizations o ON o.id = om.organization_id
     WHERE om.user_id = $1 AND om.status = 'active' AND o.is_active = true`,
    [userId]
  );

  const organizations = orgRes.rows.map((row) => ({
    organizationId: row.organization_id,
    orgType: row.org_type,
    memberRole: row.member_role,
    name: row.trade_name,
    verificationStatus: row.verification_status,
  }));

  if (requestedOrgId) {
    const isMember = organizations.some((o) => o.organizationId === requestedOrgId);
    if (!isMember) {
      throw new ForbiddenError('Active workspace organization is not authorized for this account.');
    }
  }

  // Only global/platform roles (organization_id IS NULL) apply everywhere; org-scoped roles only apply when that verified org is active.
  const rolesRes = await db.query<{ role_code: string; perm_code: string | null }>(
    `SELECT DISTINCT r.code AS role_code, p.code AS perm_code
     FROM public.user_roles ur
     JOIN public.roles r ON r.id = ur.role_id
     LEFT JOIN public.role_permissions rp ON rp.role_id = r.id
     LEFT JOIN public.permissions p ON p.id = rp.permission_id
     WHERE ur.user_id = $1
       AND ur.is_active = true AND ur.grant_status = 'approved'
       AND (
         ur.organization_id IS NULL
         OR ($2::uuid IS NOT NULL AND ur.organization_id = $2::uuid AND r.scope = 'organization')
       )`,
    [userId, requestedOrgId ?? null]
  );

  const roles = new Set<string>();
  if (requestedOrgId) {
    roles.add('organization_staff');
    const orgPermissions = await db.query<{ code: string }>(
      `SELECT p.code FROM public.permissions p
       WHERE (p.code LIKE 'organization.%' OR p.code LIKE 'studio.%' AND p.code<>'studio.manage' OR p.code LIKE 'marketplace.%' AND p.code<>'marketplace.manage' OR p.code IN ('orders.manage','finance.view','commerce.fulfill'))
         AND p.code <> 'organization.create' AND public.identity_org_permission($1,$2,p.code)`,
      [userId, requestedOrgId]
    );
    for (const { code } of orgPermissions.rows) {
      if (code) rolesRes.rows.push({ role_code: 'organization_staff', perm_code: code });
    }
  }
  const permissions = new Set<string>();
  for (const row of rolesRes.rows) {
    roles.add(row.role_code);
    if (row.perm_code) {
      permissions.add(row.perm_code);
    }
  }

  return {
    userId: profile.id,
    email: profile.email ?? undefined,
    roles: [...roles],
    permissions: [...permissions],
    organizations,
    activeOrganizationId: requestedOrgId,
    tokenExpiresAt: tokenExp,
  };
}

export interface AuthenticateDeps {
  verifyJwt?: JwtVerifier;
  db?: DatabaseClient | null;
}

export function createAuthenticateMiddleware(deps: AuthenticateDeps = {}) {
  const verifyJwt = deps.verifyJwt ?? createDefaultJwtVerifier();

  return function authenticate(options: { optional?: boolean } = {}) {
    return async (req: Request, _res: Response, next: NextFunction): Promise<void> => {
      const authHeader = req.header('authorization');
      if (!authHeader || !authHeader.startsWith('Bearer ')) {
        if (options.optional) {
          next();
          return;
        }
        next(new UnauthorizedError('Missing Bearer authentication token.'));
        return;
      }

      const token = authHeader.slice('Bearer '.length).trim();
      if (!token) {
        next(new UnauthorizedError('Empty Bearer token.'));
        return;
      }

      let payload: JWTPayload;
      try {
        payload = await verifyJwt(token);
      } catch {
        next(new UnauthorizedError('Invalid or expired authentication token.'));
        return;
      }

      try {
        const sub = typeof payload.sub === 'string' ? payload.sub : undefined;
        if (!uuid.safeParse(sub).success || !sub) {
          throw new UnauthorizedError('Token subject claim is missing.');
        }

        const db = deps.db !== undefined ? deps.db : getPool();
        const requestedOrgId = req.header('x-organization-id')?.trim();

        if (!db) {
          throw new ServiceUnavailableError('Authentication database is unavailable.');
        }

        if (requestedOrgId && !uuid.safeParse(requestedOrgId).success) {
          throw new ForbiddenError('Invalid workspace organization.');
        }
        const sessionId = payload['session_id'];
        if ((sessionId !== undefined || !deps.verifyJwt) && !uuid.safeParse(sessionId).success) {
          throw new UnauthorizedError('Invalid authentication session.');
        }
        const identity = await db.query<{ active: boolean }>(
          'SELECT public.identity_initialize($1,$2) AS active', [sub, sessionId ?? null]
        );
        if (!identity.rows[0]?.active) throw new UnauthorizedError('Authentication session has ended.');

        req.auth = await loadUserAuthContext(
          db,
          sub,
          typeof payload.exp === 'number' ? payload.exp : undefined,
          requestedOrgId
        );
        if (typeof sessionId === 'string') req.auth.sessionId = sessionId;
        if (payload.aal === 'aal1' || payload.aal === 'aal2') req.auth.assuranceLevel = payload.aal;
        const methods = authenticationMethods.safeParse(payload.amr);
        if (methods.success) {
          const now = Math.floor(Date.now() / 1000);
          const totpTimes = methods.data.filter(({ method, timestamp }) => method === 'totp' && timestamp <= now)
            .map(({ timestamp }) => timestamp);
          if (totpTimes.length) req.auth.lastTotpAt = Math.max(...totpTimes);
        }
        next();
      } catch (err) {
        if (err instanceof UnauthorizedError || err instanceof ForbiddenError || err instanceof ServiceUnavailableError) {
          next(err);
          return;
        }
        next(err);
      }
    };
  };
}
