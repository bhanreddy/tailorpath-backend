import { Router } from 'express';
import type { DatabaseClient } from '../database/pool.js';
import type { AuthenticateDeps } from '../middleware/authenticate.js';
import { createAuthenticateMiddleware } from '../middleware/authenticate.js';
import { createAuthRouter } from './auth/routes.js';
import { createCadRouter } from './cad/routes.js';
import { createHealthRouter } from './health/routes.js';
import { createIdentityRouter } from './identity/routes.js';

export interface ModuleRouterOptions {
  dbOverride?: DatabaseClient | null;
  authDeps?: AuthenticateDeps;
}

export function createApiV1Router(options: ModuleRouterOptions = {}): Router {
  const router = Router();
  const authenticate = createAuthenticateMiddleware({
    db: options.dbOverride,
    verifyJwt: options.authDeps?.verifyJwt,
  });

  // Implemented foundation domain routers
  router.use('/', createHealthRouter(options.dbOverride));
  router.use('/auth', createAuthRouter(authenticate));
  router.use('/cad', createCadRouter());
  router.use(createIdentityRouter(authenticate, options.dbOverride));

  return router;
}
