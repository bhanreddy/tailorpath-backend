import { Router, type Request, type Response } from 'express';
import { z } from 'zod';
import { ForbiddenError, UnauthorizedError } from '../../core/errors.js';
import { sendSuccess } from '../../core/http.js';
import { openApiRegistry } from '../../core/openapi.js';
import { requireAuth } from '../../middleware/authorize.js';
import { validateRequest } from '../../middleware/validate.js';

export const SessionResponseSchema = z.object({
  userId: z.string().uuid(),
  email: z.string().email().optional(),
  roles: z.array(z.string()),
  permissions: z.array(z.string()),
  organizations: z.array(
    z.object({
      organizationId: z.string().uuid(),
      orgType: z.string(),
      memberRole: z.string(),
      name: z.string(),
      verificationStatus: z.string(),
    })
  ),
  activeOrganizationId: z.string().uuid().optional(),
  tokenExpiresAt: z.number().optional(),
});

const SwitchWorkspaceBodySchema = z.object({
  organizationId: z.string().uuid().nullable(),
});

openApiRegistry.registerPath({
  method: 'get',
  path: '/auth/session',
  tags: ['Auth'],
  summary: 'Introspect verified caller session, roles, permissions, and authorized workspaces',
  security: [{ BearerAuth: [] }],
  responses: {
    200: {
      description: 'Authenticated session context',
      content: { 'application/json': { schema: z.object({ data: SessionResponseSchema, requestId: z.string() }) } },
    },
    401: { description: 'Unauthorized' },
  },
});


openApiRegistry.registerPath({
  method: 'post', path: '/auth/workspace/validate', tags: ['Auth'],
  summary: 'Validate access to a target organization', security: [{ BearerAuth: [] }],
  request: { body: { required: true, content: { 'application/json': { schema: SwitchWorkspaceBodySchema } } } },
  responses: {
    200: { description: 'Authorized workspace', content: { 'application/json': { schema: z.object({
      data: z.object({ mode: z.enum(['personal','organization']), organizationId: z.uuid().nullable(),
        orgType: z.string().optional(), memberRole: z.string().optional() }), requestId: z.string(),
    }) } } },
    401: { description: 'Authentication required' }, 403: { description: 'Unauthorized organization' },
  },
});

export function createAuthRouter(authenticateMiddleware: ReturnType<typeof import('../../middleware/authenticate.js').createAuthenticateMiddleware>): Router {
  const router = Router();

  router.get('/session', authenticateMiddleware(), requireAuth, (req: Request, res: Response) => {
    if (!req.auth) {
      throw new UnauthorizedError();
    }
    res.set('Cache-Control', 'private, no-store');
    sendSuccess(req, res, {
      userId: req.auth.userId,
      email: req.auth.email,
      roles: req.auth.roles,
      permissions: req.auth.permissions,
      organizations: req.auth.organizations,
      activeOrganizationId: req.auth.activeOrganizationId,
      tokenExpiresAt: req.auth.tokenExpiresAt,
    });
  });

  router.post(
    '/workspace/validate',
    authenticateMiddleware(),
    requireAuth,
    validateRequest({ body: SwitchWorkspaceBodySchema }),
    (req: Request, res: Response) => {
      if (!req.auth) {
        throw new UnauthorizedError();
      }
      const { organizationId } = req.body as z.infer<typeof SwitchWorkspaceBodySchema>;
      if (organizationId === null) {
        sendSuccess(req, res, { mode: 'personal', organizationId: null });
        return;
      }
      const org = req.auth.organizations.find((item) => item.organizationId === organizationId);
      if (!org) {
        throw new ForbiddenError('Requested workspace organization is not authorized for your account.');
      }
      sendSuccess(req, res, {
        mode: 'organization',
        organizationId: org.organizationId,
        orgType: org.orgType,
        memberRole: org.memberRole,
      });
    }
  );

  return router;
}
