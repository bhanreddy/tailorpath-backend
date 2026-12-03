import { Router, type Request, type Response } from 'express';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { sendSuccess } from '../../core/http.js';
import { openApiRegistry } from '../../core/openapi.js';
import { checkDatabaseReadiness, type DatabaseClient } from '../../database/pool.js';

const HealthDataSchema = z.object({
  status: z.literal('ok'),
  service: z.string(),
  uptimeSeconds: z.number(),
  timestamp: z.string(),
});

const ReadyDataSchema = z.object({
  status: z.enum(['ready', 'degraded']),
  database: z.object({
    connected: z.boolean(),
    latencyMs: z.number().optional(),
  }),
});

const VersionDataSchema = z.object({
  version: z.string(),
  gitSha: z.string(),
  environment: z.string(),
});

openApiRegistry.registerPath({
  method: 'get',
  path: '/health',
  tags: ['System'],
  summary: 'API liveness check',
  responses: {
    200: {
      description: 'Service is alive',
      content: { 'application/json': { schema: z.object({ data: HealthDataSchema, requestId: z.string() }) } },
    },
  },
});

openApiRegistry.registerPath({
  method: 'get',
  path: '/ready',
  tags: ['System'],
  summary: 'API & database readiness probe',
  responses: {
    200: {
      description: 'Database reachable',
      content: { 'application/json': { schema: z.object({ data: ReadyDataSchema, requestId: z.string() }) } },
    },
    503: {
      description: 'Database unavailable',
      content: { 'application/json': { schema: z.object({ data: ReadyDataSchema, requestId: z.string() }) } },
    },
  },
});

openApiRegistry.registerPath({
  method: 'get',
  path: '/version',
  tags: ['System'],
  summary: 'API build version and environment descriptor',
  responses: {
    200: {
      description: 'Version metadata',
      content: { 'application/json': { schema: z.object({ data: VersionDataSchema, requestId: z.string() }) } },
    },
  },
});

export function createHealthRouter(dbOverride?: DatabaseClient | null): Router {
  const router = Router();

  router.get('/health', (req: Request, res: Response) => {
    sendSuccess(req, res, {
      status: 'ok' as const,
      service: 'tailorpath-api',
      uptimeSeconds: Math.round(process.uptime()),
      timestamp: new Date().toISOString(),
    });
  });

  router.get('/ready', async (req: Request, res: Response) => {
    const dbStatus = await checkDatabaseReadiness(dbOverride);
    const ready = dbStatus.connected;
    sendSuccess(
      req,
      res,
      {
        status: ready ? 'ready' : 'degraded',
        database: dbStatus,
      },
      { statusCode: ready ? 200 : 503 }
    );
  });

  router.get('/version', (req: Request, res: Response) => {
    sendSuccess(req, res, {
      version: env.APP_VERSION,
      gitSha: env.GIT_SHA,
      environment: env.NODE_ENV,
    });
  });

  return router;
}
