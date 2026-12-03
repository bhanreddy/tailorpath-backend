import { randomUUID } from 'node:crypto';
import type { NextFunction, Request, Response } from 'express';
import { logger } from '../core/logger.js';

export function requestContextMiddleware(req: Request, res: Response, next: NextFunction): void {
  const incomingId = req.header('x-request-id')?.trim();
  const requestId = incomingId && /^[a-z0-9_-]{1,128}$/i.test(incomingId) ? incomingId : `req_${randomUUID()}`;
  const startHr = process.hrtime.bigint();

  res.locals['requestId'] = requestId;
  res.setHeader('X-Request-Id', requestId);

  res.on('finish', () => {
    const durationMs = Number(process.hrtime.bigint() - startHr) / 1_000_000;
    logger.info(
      {
        requestId,
        method: req.method,
        path: req.baseUrl + req.path,
        statusCode: res.statusCode,
        durationMs: Math.round(durationMs * 100) / 100,
      },
      'http_request'
    );
  });

  next();
}
