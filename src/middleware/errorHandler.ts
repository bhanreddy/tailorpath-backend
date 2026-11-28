import type { NextFunction, Request, Response } from 'express';
import { ZodError } from 'zod';
import { AppError, ValidationError } from '../core/errors.js';
import { getRequestId } from '../core/http.js';
import { logger } from '../core/logger.js';

export function notFoundHandler(req: Request, res: Response): void {
  const requestId = getRequestId(req, res);
  res.status(404).json({
    error: {
      code: 'NOT_FOUND',
      message: `Route ${req.method} ${req.path} not found.`,
      requestId,
    },
  });
}

export function errorHandler(err: unknown, req: Request, res: Response, _next: NextFunction): void {
  const requestId = getRequestId(req, res);

  const parseError = err as { type?: string } | null;
  if (parseError?.type === 'entity.too.large' || parseError?.type === 'entity.parse.failed') {
    const tooLarge = parseError.type === 'entity.too.large';
    res.status(tooLarge ? 413 : 422).json({ error: {
      code: 'VALIDATION_ERROR', message: tooLarge ? 'The request is too large.' : 'Invalid request body.', requestId,
    } });
    return;
  }
  const normalizedErr =
    err instanceof ZodError
      ? new ValidationError(
          err.issues.map((issue) => ({
            path: issue.path.join('.') || 'body',
            message: issue.message,
          }))
        )
      : err;

  if (normalizedErr instanceof AppError) {
    if (!normalizedErr.isOperational || normalizedErr.statusCode >= 500) {
      logger.error({ err: normalizedErr, requestId, path: req.path }, 'AppError failure');
    } else {
      logger.warn(
        { code: normalizedErr.code, statusCode: normalizedErr.statusCode, requestId },
        'Operational request rejection'
      );
    }

    res.status(normalizedErr.statusCode).json({
      error: {
        code: normalizedErr.code,
        message: normalizedErr.message,
        ...(normalizedErr.details ? { details: normalizedErr.details } : {}),
        requestId,
      },
    });
    return;
  }

  // PostgreSQL diagnostics can contain bind values and personal data.
  const failure = err instanceof Error ? err : undefined;
  logger.error({
    name: failure?.name, code: (err as { code?: string } | null)?.code,
    stack: failure?.stack?.split('\n').slice(1).join('\n'), requestId, path: req.path,
  }, 'Unhandled server error');

  res.status(500).json({
    error: {
      code: 'INTERNAL_ERROR',
      message: 'An unexpected internal error occurred.',
      requestId,
    },
  });
}
