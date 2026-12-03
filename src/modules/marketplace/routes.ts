import { mountPartnerStores } from './stores.js';
import { Router } from 'express';
import type { DatabaseClient } from '../../database/pool.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { routeAuthentication } from '../identity/http.js';
import { mountMarketplaceAdmin } from './admin.js';
import { mountMarketplaceCustomer } from './customer.js';
import { mountMarketplaceImports } from './imports.js';
import { mountMarketplaceMedia } from './media.js';
import { mountMarketplacePublic } from './public.js';
import { mountMarketplaceVendor } from './workspaces.js';

export function createMarketplaceRouter(authenticate: ReturnType<typeof createAuthenticateMiddleware>, db?: DatabaseClient | null) {
  const publicRoutes = Router();
  mountMarketplacePublic(publicRoutes,db);
  const protectedRoutes = Router();
  routeAuthentication.set(protectedRoutes, authenticate());
  mountMarketplaceCustomer(protectedRoutes,db);
  mountMarketplaceVendor(protectedRoutes,db);
  mountMarketplaceAdmin(protectedRoutes,db);
  mountPartnerStores(protectedRoutes,db);
  mountMarketplaceImports(protectedRoutes,db);
  mountMarketplaceMedia(publicRoutes,db, protectedRoutes);
  const router = Router();
  router.use(publicRoutes);
  // Run identity only on marketplace matches, so the existing Phase 02 routers retain their own access middleware.
  router.use(protectedRoutes);
  return router;
}
