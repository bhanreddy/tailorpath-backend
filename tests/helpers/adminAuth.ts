import { randomUUID } from 'node:crypto';
import type { DatabaseClient } from '../../src/database/pool.js';
import type { JwtVerifier } from '../../src/middleware/authenticate.js';

export function createAssuredFixtureVerifier(db: DatabaseClient): JwtVerifier {
  const sessions = new Map<string, Promise<string>>();
  return async (userId) => {
    let session = sessions.get(userId);
    if (!session) {
      const id = randomUUID();
      session = db.query(`WITH enrolled AS (INSERT INTO auth.mfa_factors(user_id,factor_type,status)
        VALUES ($2,'totp','verified'))
        INSERT INTO auth.sessions(id,user_id) VALUES ($1,$2)`, [id, userId]).then(() => id);
      sessions.set(userId, session);
    }
    return { sub: userId, session_id: await session, aal: 'aal2', amr: [{ method: 'totp', timestamp: Math.floor(Date.now() / 1000) }] };
  };
}
