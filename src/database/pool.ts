import { Pool, type PoolClient, type QueryResult, type QueryResultRow } from 'pg';
import { env } from '../config/env.js';
import { logger } from '../core/logger.js';

export interface DatabaseClient {
  query<T extends QueryResultRow = QueryResultRow>(
    text: string,
    params?: readonly unknown[]
  ): Promise<QueryResult<T>>;
}

let poolInstance: Pool | null = null;

export function getPool(): Pool | null {
  if (!env.DATABASE_URL) {
    return null;
  }
  if (!poolInstance) {
    poolInstance = new Pool({
      connectionString: env.DATABASE_URL,
      max: 20,
      idleTimeoutMillis: 30_000,
      connectionTimeoutMillis: 5_000,
    });

    poolInstance.on('error', (err) => {
      logger.error({ err }, 'Unexpected PostgreSQL pool error');
    });
  }
  return poolInstance;
}

export async function closePool(): Promise<void> {
  if (poolInstance) {
    await poolInstance.end();
    poolInstance = null;
  }
}

export async function checkDatabaseReadiness(overrideClient?: DatabaseClient): Promise<{
  connected: boolean;
  latencyMs?: number;
  error?: string;
}> {
  const client = overrideClient ?? getPool();
  if (!client) {
    return { connected: false, error: 'DATABASE_URL not configured' };
  }
  const started = Date.now();
  try {
    await client.query('SELECT 1 AS ok');
    return { connected: true, latencyMs: Date.now() - started };
  } catch (err) {
    return {
      connected: false,
      error: err instanceof Error ? err.message : 'Database readiness probe failed',
    };
  }
}

export async function withTransaction<T>(
  fn: (client: PoolClient) => Promise<T>,
  pool: Pool | null = getPool()
): Promise<T> {
  if (!pool) {
    throw new Error('PostgreSQL connection pool is not configured');
  }
  const client = await pool.connect();
  try {
    await client.query('BEGIN');
    const result = await fn(client);
    await client.query('COMMIT');
    return result;
  } catch (err) {
    await client.query('ROLLBACK');
    throw err;
  } finally {
    client.release();
  }
}

export async function withUserTransaction<T>(
  userId: string,
  fn: (client: PoolClient) => Promise<T>,
  pool: Pool | null = getPool()
): Promise<T> {
  return withTransaction(async (client) => {
    await client.query("SELECT set_config('app.current_user_id', $1, true)", [userId]);
    return fn(client);
  }, pool);
}
