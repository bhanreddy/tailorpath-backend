import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, readdirSync, unlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import ts from 'typescript';

const backend = fileURLToPath(new URL('..', import.meta.url));
const source = join(backend, 'src/modules/cad/engine');
const destination = join(backend, '../frontend/src/features/cad/engine-generated');
const outputs = new Map();
const compilerOptions = {
  module: ts.ModuleKind.ESNext,
  moduleResolution: ts.ModuleResolutionKind.Bundler,
  target: ts.ScriptTarget.ES2022,
  lib: ['lib.es2022.d.ts'],
  types: [],
  strict: true,
  noUncheckedIndexedAccess: true,
  declaration: true,
  noEmitOnError: true,
  rootDir: source,
  outDir: destination,
  newLine: ts.NewLineKind.LineFeed,
};
const program = ts.createProgram([join(source, 'index.ts')], compilerOptions);
const result = program.emit(undefined, (path, contents) => {
  if (!path.startsWith(destination + '/')) throw new Error('Unexpected CAD build output location.');
  outputs.set(path.slice(destination.length + 1), contents);
});
if (result.emitSkipped) {
  const diagnostics = ts.getPreEmitDiagnostics(program);
  throw new Error(ts.formatDiagnosticsWithColorAndContext(diagnostics, {
    getCanonicalFileName: (path) => path,
    getCurrentDirectory: () => backend,
    getNewLine: () => '\n',
  }));
}

const digest = (content) => createHash('sha256').update(content).digest('hex');
const version = /^export const CAD_ENGINE_VERSION = '([0-9.]+)';$/m.exec(outputs.get('version.js'))?.[1];
if (!version) throw new Error('Missing CAD engine version.');
const files = Object.fromEntries([...outputs.keys()].sort().map((name) => [name, digest(outputs.get(name))]));
outputs.set('manifest.json', JSON.stringify({ version, files }, null, 2) + '\n');

const existing = existsSync(destination) ? readdirSync(destination) : [];
if (process.argv.includes('--check')) {
  const stale = [...new Set([...existing, ...outputs.keys()])].filter((name) =>
    !outputs.has(name) || !existing.includes(name) ||
    readFileSync(join(destination, name), 'utf8') !== outputs.get(name));
  if (stale.length) throw new Error('CAD engine artifacts need synchronization. Run pnpm cad:sync. Stale files: ' + stale.join(', '));
} else {
  mkdirSync(destination, { recursive: true });
  for (const name of existing) {
    if (!outputs.has(name) && /\.js$|\.d\.ts$/.test(name)) unlinkSync(join(destination, name));
  }
  for (const [name, content] of outputs) writeFileSync(join(destination, name), content);
}
console.log(`CAD engine ${version}: ${Object.keys(files).length} artifacts, ${digest(outputs.get('manifest.json'))}`);
