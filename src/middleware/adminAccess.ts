import { AppError, ForbiddenError } from '../core/errors.js';
import type { AuthContext } from '../core/express.d.js';
import type { DatabaseClient } from '../database/pool.js';

const stepUpLifetimeSeconds = 5 * 60;

export async function adminSession(db: DatabaseClient, auth: AuthContext, requireStepUp = false) {
  const { rows: [session] } = await db.query<{ issued_at: Date; expires_at: Date; totp_verified: boolean }>(
    'SELECT issued_at,expires_at,totp_verified FROM public.admin_session_state($1,$2)', [auth.userId, auth.sessionId ?? null]
  );
  if (!session) throw new AppError({
    code: 'ADMIN_SESSION_INACTIVE', statusCode: 403,
    message: 'Administrative access is unavailable for this session. Sign in again or contact your access administrator.',
  });
  if (!session.totp_verified || auth.assuranceLevel !== 'aal2' || auth.lastTotpAt === undefined) throw new AppError({
    code: 'ADMIN_MFA_REQUIRED', statusCode: 403,
    message: 'Verify a code from your authenticator to access administration.',
  });
  const stepUpExpiresAt = new Date((auth.lastTotpAt + stepUpLifetimeSeconds) * 1000);
  if (requireStepUp && stepUpExpiresAt.getTime() <= Date.now()) throw new AppError({
    code: 'ADMIN_STEP_UP_REQUIRED', statusCode: 403,
    message: 'Verify a new authenticator code to continue.',
  });
  return { issuedAt: session.issued_at, expiresAt: session.expires_at, stepUpExpiresAt };
}

export async function hasAdminPermission(db: DatabaseClient, actorId: string, permission: string, organizationId?: string) {
  const { rows } = await db.query<{ allowed: boolean }>(
    'SELECT public.admin_has_permission($1,$2,$3) AS allowed', [actorId, permission, organizationId ?? null]
  );
  return rows[0]?.allowed === true;
}

export async function requireAnyAdminPermission(db: DatabaseClient, actorId: string, permissions: readonly string[]) {
  const { rows } = await db.query<{ allowed: boolean }>(`
    SELECT EXISTS (
      SELECT 1 FROM unnest($2::text[]) AS requested(code) WHERE public.admin_has_permission($1,requested.code)
    ) AS allowed`, [actorId, permissions]);
  if (!rows[0]?.allowed) throw new ForbiddenError();
}
