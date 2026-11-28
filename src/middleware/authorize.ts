import type { NextFunction, Request, Response } from 'express';
import { ForbiddenError, UnauthorizedError } from '../core/errors.js';

export function requireAuth(req: Request, _res: Response, next: NextFunction): void {
  if (!req.auth) {
    next(new UnauthorizedError());
    return;
  }
  next();
}

export function requirePermission(permissionCode: string) {
  return (req: Request, _res: Response, next: NextFunction): void => {
    if (!req.auth) {
      next(new UnauthorizedError());
      return;
    }
    const isSuperAdmin = req.auth.roles.includes('super_admin');
    if (isSuperAdmin || req.auth.permissions.includes(permissionCode)) {
      next();
      return;
    }
    next(new ForbiddenError(`Missing required permission: ${permissionCode}`));
  };
}

export function requireAnyRole(allowedRoles: readonly string[]) {
  return (req: Request, _res: Response, next: NextFunction): void => {
    if (!req.auth) {
      next(new UnauthorizedError());
      return;
    }
    const hasMatch = req.auth.roles.some((role) => allowedRoles.includes(role));
    if (!hasMatch) {
      next(new ForbiddenError('Your role does not permit access to this resource.'));
      return;
    }
    next();
  };
}

export function requireActiveOrganization(req: Request, _res: Response, next: NextFunction): void {
  if (!req.auth) {
    next(new UnauthorizedError());
    return;
  }
  if (!req.auth.activeOrganizationId) {
    next(new ForbiddenError('An authorized X-Organization-Id header is required for workspace operations.'));
    return;
  }
  next();
}
