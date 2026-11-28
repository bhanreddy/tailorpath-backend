import { env } from './config/env.js';
import { logger } from './core/logger.js';
import { closePool, getPool } from './database/pool.js';
import { createApp } from './app.js';

const app = createApp();

// Initialize pool lazily if configured
getPool();

const server = app.listen(env.PORT, () => {
  logger.info({ port: env.PORT, env: env.NODE_ENV }, 'TailorPath API listening');
});

server.requestTimeout = 30_000;
server.headersTimeout = 35_000;

async function shutdown(signal: string): Promise<void> {
  logger.info({ signal }, 'Graceful shutdown initiated');
  server.closeIdleConnections?.();
  server.close(async () => {
    await closePool();
    logger.info('HTTP server and PostgreSQL pool closed cleanly');
    process.exit(0);
  });

  setTimeout(() => {
    logger.error('Forced shutdown after timeout');
    process.exit(1);
  }, 10_000).unref();
}

process.on('SIGTERM', () => void shutdown('SIGTERM'));
process.on('SIGINT', () => void shutdown('SIGINT'));
