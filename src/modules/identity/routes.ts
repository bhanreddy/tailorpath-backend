import { Router } from 'express';
import type { DatabaseClient } from '../../database/pool.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { mountAdminFoundation } from '../admin/routes.js';
import { mountGuestDiscovery } from './discovery.js';
import { mountAdminRoutes } from './admin.js';
import { mountOrganizationRoutes } from './organizations.js';
import { mountPartnerRoutes } from './partners.js';
import { mountProfileRoutes } from './profiles.js';
import { mountNotificationDevices } from './notificationDevices.js';

export function createIdentityRouter(authenticate: ReturnType<typeof createAuthenticateMiddleware>, db?: DatabaseClient | null) {
  const router = Router();
  router.use(
    ['/profile', '/identity', '/auth/permissions', '/auth/workspaces', '/preferences', '/addresses',
      '/organizations', '/partner', '/admin', '/account', '/notifications'],
    (_request, response, next) => { response.set('Cache-Control', 'private, no-store'); next(); },
    authenticate()
  );
  mountGuestDiscovery(router, db);
  mountProfileRoutes(router, db);
  mountNotificationDevices(router, db);
  mountOrganizationRoutes(router, db);
  mountPartnerRoutes(router, db);
  mountAdminRoutes(router, db);
  mountAdminFoundation(router, db);
  return router;
}
