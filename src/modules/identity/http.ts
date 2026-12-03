import { createHash } from 'node:crypto';
import express, { type Request, type Response, type Router, type RequestHandler } from 'express';
import { z } from 'zod';
import { ConflictError, ForbiddenError, NotFoundError, ServiceUnavailableError, UnauthorizedError } from '../../core/errors.js';
import type { AuthContext } from '../../core/express.d.js';
import { getRequestId, sendSuccess } from '../../core/http.js';
import { ApiErrorSchema, openApiRegistry } from '../../core/openapi.js';
import type { DatabaseClient } from '../../database/pool.js';
import { getPool } from '../../database/pool.js';
import { adminSession, requireAnyAdminPermission } from '../../middleware/adminAccess.js';
import { sensitiveActionRateLimiter } from '../../middleware/rateLimit.js';

export const id = z.uuid();
export const pagination = z.object({
  cursor: id.optional(),
  limit: z.coerce.number().int().min(1).max(100).default(25),
});
export const entity = z.record(z.string(), z.unknown());
export const pageSchema = z.object({ items: z.array(entity), nextCursor: id.nullable() });
export const uploadContentTypes = ['image/jpeg', 'image/png', 'image/webp', 'application/pdf'];

export async function rows<T extends Record<string, unknown>>(db: DatabaseClient, query: string, values: readonly unknown[] = []) {
  try {
    return (await db.query<T>(query, values)).rows;
  } catch (error) {
    const code = (error as { code?: string }).code;
    if (code === '42501') throw new ForbiddenError();
    if (code === 'TP409') throw new ConflictError((error as Error).message, 'INVALID_STATE_TRANSITION');
    if (code === '23505') throw new ConflictError('This record already exists.');
    throw error;
  }
}

export async function record(db: DatabaseClient, query: string, values: readonly unknown[] = []) {
  const [item] = await rows(db, query, values);
  if (!item) throw new NotFoundError();
  return item;
}

export async function result(db: DatabaseClient, query: string, values: readonly unknown[] = []) {
  const [item] = await rows<{ data: unknown }>(db, query, values);
  if (item?.data === null || item?.data === undefined) throw new NotFoundError();
  return item.data;
}

export async function page(db: DatabaseClient, query: string, values: readonly unknown[], limit: number) {
  const items = await rows<{ id: string }>(db, query, [...values, limit + 1]);
  const nextCursor = items.length > limit ? items[limit - 1]!.id : null;
  return { items: items.slice(0, limit), nextCursor };
}

type Method = 'get' | 'post' | 'patch' | 'delete';
const documented = new Set<string>();
interface Context {
  request: Request;
  response: Response;
  auth: AuthContext;
  db: DatabaseClient;
  requestId: string;
}

export const routeAuthentication = new WeakMap<Router, RequestHandler>();
export const routeOptionalAuthentication = new WeakMap<Router, RequestHandler>();

export function route<B extends z.ZodType = z.ZodUndefined, Q extends z.ZodObject = z.ZodObject, Guest extends boolean = false>(
  router: Router, override: DatabaseClient | null | undefined,
  config: {
    method: Method; path: string; title: string; tag: string; body?: B; query?: Q;
    output?: z.ZodType; status?: 200 | 201 | 202 | 302; permission?: string; responseType?: 'csv' | 'redirect'; idempotency?: boolean;
    raw?: 'avatar' | 'document'; sensitive?: boolean; optionalAuth?: boolean; guest?: Guest; slugParam?: boolean; handleParam?:boolean; publicMaxAge?: number;
  },
  handler: (context: Omit<Context, 'auth'> & {
    auth: Guest extends true ? AuthContext | undefined : AuthContext;
    body: z.output<B>;
    query: z.output<Q>;
    params: Record<string, string>;
  }) => Promise<unknown> | unknown
) {
  const params = z.object(Object.fromEntries(
    [...config.path.matchAll(/:([A-Za-z]+)/g)].map((match) => [match[1], config.handleParam && match[1] === 'slug' ? z.string().regex(/^[a-z0-9_]{3,32}$/) : config.slugParam && match[1] === 'slug' ? z.string().regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/).max(80) : id])
  ));
  const status = config.status ?? 200;
  const adminRoute = config.path.startsWith('/admin/');
  const stepUp = adminRoute && (config.method !== 'get' || config.sensitive);
  const path = config.path.replace(/:([A-Za-z]+)/g, '{$1}');
  const key = config.method + path;
  if (!documented.has(key)) {
    const errors = Object.fromEntries([401, 403, 404, 409, 413, 422, 429, 503].map((code) => [
      code, { description: 'Request rejected', content: { 'application/json': { schema: ApiErrorSchema } } },
    ]));
    openApiRegistry.registerPath({
      method: config.method, path, tags: [config.tag], summary: config.title, security: config.optionalAuth ? [{},{BearerAuth:[]}] : config.guest ? [] : [{ BearerAuth: [] }],
      request: {
        params, query: config.query,
        ...(config.idempotency ? { headers: z.object({ 'Idempotency-Key':id }) } : {}),
        ...(config.body ? { body: { required: true, content: { 'application/json': { schema: config.body } } } } : {}),
        ...(config.raw ? {
          body: {
            required: true,
            content: Object.fromEntries(uploadContentTypes.filter((type) =>
              config.raw === 'avatar' ? type.startsWith('image/') : type !== 'image/webp'
            ).map((type) => [type, { schema: { type: 'string', format: 'binary' } }])),
          },
        } : {}),
      },
      responses: {
        ...errors,
        [status]: config.responseType==='redirect'
          ? { description:'Redirect to the signed Storage image',headers:{ Location:{ schema:{ type:'string',format:'uri' } } } }
          : config.responseType==='csv' ? { description:'CSV template',content:{ 'text/csv':{ schema:z.string() } } }
          : { description: 'Success', content: { 'application/json': {
            schema: z.object({ data: config.output ?? entity, requestId: z.string() }),
          } } },
      },
    });
    documented.add(key);
  }

  router[config.method](
    config.path,
    ...(!config.guest && routeAuthentication.has(router) ? [routeAuthentication.get(router)!] : []),
    ...(config.optionalAuth && routeOptionalAuthentication.has(router) ? [routeOptionalAuthentication.get(router)!] : []),
    ...(config.sensitive || config.raw || stepUp ? [sensitiveActionRateLimiter] : []),
    ...(config.raw ? [express.raw({
      type: uploadContentTypes, limit: config.raw === 'avatar' ? '5mb' : '10mb', inflate: false,
    })] : []),
    async (request: Request, response: Response) => {
      const auth = request.auth;
      if (auth || !config.guest) response.set('Cache-Control', 'private, no-store');
      if (!auth && !config.guest) throw new UnauthorizedError();
      const db = override ?? requireDatabase();
      if (adminRoute) {
        if (!auth) throw new UnauthorizedError();
        if (config.permission) await requireAnyAdminPermission(db, auth.userId, [config.permission]);
        await adminSession(db, auth, stepUp);
      } else if (auth && config.permission && (await rows<{ allowed: boolean }>(
        db, 'SELECT public.identity_has_permission($1,$2) AS allowed', [auth.userId, config.permission]
      ))[0]?.allowed !== true) throw new ForbiddenError();
      const data = await handler({
        request, response, auth: auth as Guest extends true ? AuthContext | undefined : AuthContext, db, requestId: getRequestId(request, response),
        body: config.body?.parse(request.body) as z.output<B>,
        query: (config.query?.parse(request.query) ?? {}) as z.output<Q>,
        params: params.parse(request.params) as Record<string, string>,
      });
      if (!response.headersSent && config.guest && config.method==='get' && config.publicMaxAge) {
        const tag=createHash('sha256').update(JSON.stringify(data)).digest('base64url');
        response.set('ETag','W/"'+tag+'"').set('Cache-Control','public, max-age='+config.publicMaxAge+', must-revalidate');
        if (request.fresh) { response.status(304).end();return; }
      }
      if (!response.headersSent) sendSuccess(request, response, data, { statusCode: status });
    }
  );
}

function requireDatabase(): DatabaseClient {
  const db = getPool();
  if (!db) throw new ServiceUnavailableError('Identity storage is unavailable.');
  return db;
}
