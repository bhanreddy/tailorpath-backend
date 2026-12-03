import { readFileSync, readdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { PGlite } from '@electric-sql/pglite';
import { btree_gist } from '@electric-sql/pglite/contrib/btree_gist';
import { pg_trgm } from '@electric-sql/pglite/contrib/pg_trgm';
import type { QueryResult, QueryResultRow } from 'pg';
import type { DatabaseClient } from '../../src/database/pool.js';

const __dirname = dirname(fileURLToPath(import.meta.url));
const backendRoot = join(__dirname, '..', '..');

export interface TestPostgresContext {
  pg: PGlite;
  db: DatabaseClient;
}

export async function createTestDatabase(beforeMigration?: (name:string,db:PGlite)=>Promise<void>): Promise<TestPostgresContext> {
  const pg = await PGlite.create({
    extensions: { pg_trgm, btree_gist },
  });

  // Minimal Supabase auth & role shim so full schema.sql + RLS tests execute inside PGlite
  await pg.exec(readFileSync(join(__dirname, 'supabase-shim.sql'), 'utf8'));

  const migrations = join(backendRoot, 'supabase', 'migrations');
  for (const file of readdirSync(migrations).filter((name) => name.endsWith('.sql')).sort()) {
    await beforeMigration?.(file,pg);
    await pg.exec(readFileSync(join(migrations, file), 'utf8'));
  }

  const seedSql = readFileSync(join(backendRoot, 'seed.sql'), 'utf8');
  await pg.exec(seedSql);

  const db: DatabaseClient = {
    async query<T extends QueryResultRow = QueryResultRow>(
      text: string,
      params?: readonly unknown[]
    ): Promise<QueryResult<T>> {
      const result = await pg.query<T>(text, params ? [...params] : undefined);
      return {
        rows: result.rows,
        rowCount: result.affectedRows ?? result.rows.length,
        command: 'SELECT',
        oid: 0,
        fields: [],
      };
    },
  };

  return { pg, db };
}
