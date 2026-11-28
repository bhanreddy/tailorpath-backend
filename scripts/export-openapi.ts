import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { env } from '../src/config/env.js';
import { buildOpenApiDocument } from '../src/core/openapi.js';
import { createApiV1Router } from '../src/modules/index.js';

createApiV1Router();

const __dirname = dirname(fileURLToPath(import.meta.url));
const outPath = join(__dirname, '..', 'openapi.json');

const doc = buildOpenApiDocument(env.APP_VERSION);
writeFileSync(outPath, JSON.stringify(doc, null, 2) + '\n', 'utf8');
console.log(`Exported OpenAPI 3.1 spec to ${outPath}`);
