import cors from 'cors';
import express, { type Express, type Request, type Response } from 'express';
import helmet from 'helmet';
import { env, getAllowedOrigins } from './config/env.js';
import { ForbiddenError } from './core/errors.js';
import { buildOpenApiDocument } from './core/openapi.js';
import type { DatabaseClient } from './database/pool.js';
import type { RevenueCatClient } from './integrations/revenueCat.js';
import type { VideoProvider } from './integrations/video.js';
import type { AuthenticateDeps } from './middleware/authenticate.js';
import { errorHandler, notFoundHandler } from './middleware/errorHandler.js';
import { standardRateLimiter, webhookRateLimiter } from './middleware/rateLimit.js';
import { requestContextMiddleware } from './middleware/requestContext.js';
import { createApiV1Router } from './modules/index.js';

export interface CreateAppOptions {
  dbOverride?: DatabaseClient | null;
  authDeps?: AuthenticateDeps;
  videoProvider?: VideoProvider | null;
  digitalBilling?: RevenueCatClient | null;
}

export function createApp(options: CreateAppOptions = {}): Express {
  const app = express();
  const allowedOrigins = getAllowedOrigins();

  app.disable('x-powered-by');
  app.set('trust proxy', env.TRUST_PROXY_HOPS);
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

  app.use((req, res, next) => {
    if (req.path === '/api/v1/health' || req.path === '/api/v1/ready' ||
        req.path.startsWith('/api/v1/webhooks/')) {
      next();
      return;
    }
    standardRateLimiter(req, res, next);
  });

  // Capture raw unparsed body on signed provider webhook routes for HMAC signature verification
  app.use(
    '/api/v1/webhooks',
    webhookRateLimiter,
    express.raw({ type: 'application/json', limit: '512kb' }),
    (req: Request, _res, next) => {
      if (Buffer.isBuffer(req.body)) {
        req.rawBody = req.body;
      }
      next();
    }
  );

  app.use(express.json({ limit: '1mb' }));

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
