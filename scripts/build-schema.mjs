#!/usr/bin/env node
import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const backendRoot = join(__dirname, '..');
const migrationsDir = join(backendRoot, 'supabase', 'migrations');
const outputPath = join(backendRoot, 'schema.sql');

const migrationFiles = readdirSync(migrationsDir)
  .filter((file) => file.endsWith('.sql'))
  .sort((a, b) => a.localeCompare(b));

const header = `-- ============================================================================
-- TAILORPATH MASTER POSTGRESQL SCHEMA (GENERATED FROM ORDERED MIGRATIONS)
-- DO NOT EDIT DIRECTLY — edit backend/supabase/migrations/*.sql and run:
--   pnpm db:build-schema
-- ============================================================================

`;

const parts = migrationFiles.map((file) => {
  const sql = readFileSync(join(migrationsDir, file), 'utf8').trim();
  return `-- >>> BEGIN MIGRATION: ${file}\n${sql}\n-- <<< END MIGRATION: ${file}\n`;
});

writeFileSync(outputPath, header + parts.join('\n'), 'utf8');
console.log(`Generated ${outputPath} from ${migrationFiles.length} migration files.`);
