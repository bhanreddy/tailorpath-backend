import type { Request, Response } from 'express';
import { z } from 'zod';

export interface PaginationMeta {
  nextCursor: string | null;
  hasMore: boolean;
  limit: number;
}

export interface ApiResponseMeta {
  pagination?: PaginationMeta;
  [key: string]: unknown;
}

export function getRequestId(req: Request, res: Response): string {
  const fromLocals = typeof res.locals['requestId'] === 'string' ? res.locals['requestId'] : undefined;
  const fromHeader = req.header('x-request-id');
  return fromLocals ?? fromHeader ?? 'req_unknown';
}

export function sendSuccess<T>(
  req: Request,
  res: Response,
  data: T,
  options?: { statusCode?: number; meta?: ApiResponseMeta }
): void {
  const statusCode = options?.statusCode ?? 200;
  const requestId = getRequestId(req, res);
  res.status(statusCode).json({
    data,
    ...(options?.meta ? { meta: options.meta } : {}),
    requestId,
  });
}

const cursorPayloadSchema = z.object({
  createdAt: z.string().datetime(),
  id: z.string().uuid(),
});

export type CursorPayload = z.infer<typeof cursorPayloadSchema>;

export function encodeCursor(payload: CursorPayload): string {
  return Buffer.from(JSON.stringify(payload), 'utf8').toString('base64url');
}

export function decodeCursor(cursor: string): CursorPayload | null {
  try {
    const raw = Buffer.from(cursor, 'base64url').toString('utf8');
    const parsed = JSON.parse(raw) as unknown;
    const result = cursorPayloadSchema.safeParse(parsed);
    return result.success ? result.data : null;
  } catch {
    return null;
  }
}
