import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const target = new URL(process.env.TAILORPATH_TEST_DATABASE_URL ?? '');
if (!['postgres:', 'postgresql:'].includes(target.protocol) || !['127.0.0.1', '[::1]'].includes(target.hostname)) {
  throw new Error('Set TAILORPATH_TEST_DATABASE_URL to a disposable PostgreSQL server on loopback.');
}

const workingDirectory = fileURLToPath(new URL('..', import.meta.url));
const suites = ['admin', 'marketplace', 'commerce', 'service', 'studio', 'hyperlocal', 'video', 'digital', 'b2b'];
for (const suite of suites) {
  const result = spawnSync(process.execPath, ['--import', 'tsx', `scripts/verify-${suite}-postgres.ts`], {
    cwd: workingDirectory,
    env: {
      CI: 'true', NODE_ENV: 'test', TZ: 'UTC', RATE_LIMIT_MAX: '500',
      DOTENV_CONFIG_PATH: '/dev/null',
      [`${suite.toUpperCase()}_TEST_DATABASE_URL`]: target.toString(),
    },
    stdio: 'inherit',
    timeout: 120_000,
  });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`${suite} PostgreSQL verification failed with status ${result.status}.`);
}
