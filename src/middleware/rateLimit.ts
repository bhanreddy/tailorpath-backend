import rateLimit, { ipKeyGenerator } from 'express-rate-limit';
import { env } from '../config/env.js';

function rateLimited(_req: unknown, res: import('express').Response) {
  res.status(429).json({ error: {
    code: 'RATE_LIMITED',
    message: 'Too many requests. Please slow down and try again shortly.',
    requestId: res.locals['requestId'],
  } });
}

export const standardRateLimiter = rateLimit({
  windowMs: env.RATE_LIMIT_WINDOW_MS,
  limit: env.RATE_LIMIT_MAX,
  standardHeaders: 'draft-8',
  legacyHeaders: false,
  handler: rateLimited,
});

export const webhookRateLimiter = rateLimit({
  windowMs: 60_000,
  limit: 600,
  standardHeaders: 'draft-8',
  legacyHeaders: false,
  handler: rateLimited,
});

export const sensitiveActionRateLimiter = rateLimit({
  windowMs: 60_000,
  limit: 20,
  keyGenerator: (request) => request.auth?.userId ?? ipKeyGenerator(request.ip ?? '0.0.0.0'),
  standardHeaders: 'draft-8',
  legacyHeaders: false,
  handler: (_req, res) => {
    const requestId = typeof res.locals['requestId'] === 'string' ? res.locals['requestId'] : 'req_unknown';
    res.status(429).json({
      error: {
        code: 'RATE_LIMITED',
        message: 'Too many sensitive attempts. Please wait a minute before retrying.',
        requestId,
      },
    });
  },
});
