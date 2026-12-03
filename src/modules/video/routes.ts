import { Router } from 'express';
import type { DatabaseClient } from '../../database/pool.js';
import { configuredVideoProvider,type VideoProvider } from '../../integrations/video.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { routeAuthentication,routeOptionalAuthentication } from '../identity/http.js';
import { mountVideoDiscovery } from './discovery.js';
import { mountMedia } from './media.js';
import { mountVideoOperations } from './operations.js';
import { mountVideoCommunity } from './community.js';
import { mountCreatorStudio } from './studio.js';

export function createVideoRouter(authenticate:ReturnType<typeof createAuthenticateMiddleware>,db?:DatabaseClient|null,
  provider:VideoProvider|null=configuredVideoProvider) {
  const router=Router();
  routeAuthentication.set(router,authenticate());
  routeOptionalAuthentication.set(router,authenticate({optional:true}));
  mountVideoCommunity(router,db);
  mountVideoOperations(router,db);
  mountMedia(router,db,provider);
  mountVideoDiscovery(router,db);
  mountCreatorStudio(router,db);
  return router;
}
