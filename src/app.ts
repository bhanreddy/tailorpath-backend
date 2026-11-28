import cors from 'cors';
import express, { type Express, type Request, type Response } from 'express';
import helmet from 'helmet';
import { env, getAllowedOrigins } from './config/env.js';
import { ForbiddenError } from './core/errors.js';
import { buildOpenApiDocument } from './core/openapi.js';
import type { DatabaseClient } from './database/pool.js';
import type { AuthenticateDeps } from './middleware/authenticate.js';
import { errorHandler, notFoundHandler } from './middleware/errorHandler.js';
import { standardRateLimiter } from './middleware/rateLimit.js';
import { requestContextMiddleware } from './middleware/requestContext.js';
import { createApiV1Router } from './modules/index.js';

export interface CreateAppOptions {
  dbOverride?: DatabaseClient | null;
  authDeps?: AuthenticateDeps;
}

export function createApp(options: CreateAppOptions = {}): Express {
  const app = express();
  const allowedOrigins = getAllowedOrigins();

  app.disable('x-powered-by');
  app.set('trust proxy', 1);
  app.use(requestContextMiddleware);
  app.use(helmet());
  app.use(
    cors({
      origin: (origin, callback) => {
        if (!origin) {
          callback(null, true);
          return;
        }
        if (allowedOrigins.includes(origin)) {
          callback(null, true);
          return;
        }
        callback(new ForbiddenError('Origin not permitted by CORS policy.'));
      },
      credentials: true,
    })
  );

  // Capture raw unparsed body strictly on payment webhook routes for HMAC signature verification
  app.use(
    '/api/v1/webhooks',
    express.raw({ type: 'application/json', limit: '512kb' }),
    (req: Request, _res, next) => {
      if (Buffer.isBuffer(req.body)) {
        req.rawBody = req.body;
      }
      next();
    }
  );

  app.use(express.json({ limit: '1mb' }));
  app.use((req, res, next) => {
    // Do not exhaust browse IP quota on infra probes or signed payment webhooks
    if (
      req.path === '/api/v1/health' ||
      req.path === '/api/v1/ready' ||
      req.path.startsWith('/api/v1/webhooks')
    ) {
      next();
      return;
    }
    standardRateLimiter(req, res, next);
  });

  const apiRouter = createApiV1Router(options);
  const openApiDoc = buildOpenApiDocument(env.APP_VERSION);
  app.get('/api/v1/openapi.json', (_req: Request, res: Response) => {
    res.json(openApiDoc);
  });

  app.use('/api/v1', apiRouter);

  app.use(notFoundHandler);
  app.use(errorHandler);

  return app;
}
