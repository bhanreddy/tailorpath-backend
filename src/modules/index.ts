import type { VideoProvider } from '../integrations/video.js';
import type { RevenueCatClient } from '../integrations/revenueCat.js';
import { createVideoRouter } from './video/routes.js';
import { Router } from 'express';
import type { DatabaseClient } from '../database/pool.js';
import type { AuthenticateDeps } from '../middleware/authenticate.js';
import { createAuthenticateMiddleware } from '../middleware/authenticate.js';
import { createAuthRouter } from './auth/routes.js';
import { createB2bRouter } from './b2b/routes.js';
import { createCadGovernanceRouter } from './cad/governance.js';
import { createCadProcessingRouter } from './cad/processing.js';
import { createCadProjectRouter } from './cad/projects.js';
import { createCadRouter } from './cad/routes.js';
import { createCommerceRouter } from './commerce/routes.js';
import { createDigitalRouter } from './digital/routes.js';
import { createGeographyRouter } from './geography/routes.js';
import { createHealthRouter } from './health/routes.js';
import { createMarketplaceRouter } from './marketplace/routes.js';
import { createServiceRouter } from './service/routes.js';
import { createTailoringRouter } from './tailoring/routes.js';
import { createStudioRouter } from './studio/routes.js';
import { createIdentityRouter } from './identity/routes.js';

export interface ModuleRouterOptions {
  dbOverride?: DatabaseClient | null;
  authDeps?: AuthenticateDeps;
  videoProvider?: VideoProvider | null;
  digitalBilling?: RevenueCatClient | null;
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
  router.use(createCadProjectRouter(authenticate, options.dbOverride));
  router.use(createCadProcessingRouter(authenticate, options.dbOverride));
  router.use(createCadGovernanceRouter(authenticate, options.dbOverride));
  router.use(createGeographyRouter(options.dbOverride));
  router.use(createMarketplaceRouter(authenticate, options.dbOverride));
  router.use(createCommerceRouter(authenticate, options.dbOverride));
  router.use(createDigitalRouter(authenticate, options.dbOverride, options.digitalBilling));
  router.use(createB2bRouter(authenticate, options.dbOverride));
  router.use(createServiceRouter(authenticate, options.dbOverride));
  router.use(createStudioRouter(authenticate, options.dbOverride));
  router.use(createTailoringRouter(authenticate, options.dbOverride));
  router.use(createVideoRouter(authenticate,options.dbOverride,options.videoProvider));
  router.use(createIdentityRouter(authenticate, options.dbOverride));

  return router;
}
