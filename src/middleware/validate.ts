import type { NextFunction, Request, Response } from 'express';
import { type ZodType } from 'zod';
import { ValidationError, type ValidationDetail } from '../core/errors.js';

interface ValidationSchemas {
  body?: ZodType;
  query?: ZodType;
  params?: ZodType;
}

export function validateRequest(schemas: ValidationSchemas) {
  return (req: Request, _res: Response, next: NextFunction): void => {
    const details: ValidationDetail[] = [];

    if (schemas.params) {
      const parsed = schemas.params.safeParse(req.params);
      if (!parsed.success) {
        for (const issue of parsed.error.issues) {
          details.push({ path: ['params', ...issue.path].join('.'), message: issue.message });
        }
      } else {
        Object.assign(req.params as Record<string, unknown>, parsed.data);
      }
    }

    if (schemas.query) {
      const parsed = schemas.query.safeParse(req.query);
      if (!parsed.success) {
        for (const issue of parsed.error.issues) {
          details.push({ path: ['query', ...issue.path].join('.'), message: issue.message });
        }
      } else {
        req.validatedQuery = parsed.data as Record<string, unknown>;
      }
    }

    if (schemas.body) {
      const parsed = schemas.body.safeParse(req.body);
      if (!parsed.success) {
        for (const issue of parsed.error.issues) {
          details.push({ path: ['body', ...issue.path].join('.'), message: issue.message });
        }
      } else {
        req.body = parsed.data;
      }
    }

    if (details.length > 0) {
      next(new ValidationError(details));
      return;
    }
    next();
  };
}
