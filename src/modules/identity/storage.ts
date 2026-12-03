import { randomUUID } from 'node:crypto';
import type { Request } from 'express';
import { AppError, ServiceUnavailableError, ValidationError } from '../../core/errors.js';
import { logger } from '../../core/logger.js';
import { getSupabaseAdminClient } from '../../database/supabase.js';

export const avatarBucket = 'public-profile-media';
export const documentBucket = 'verification-documents';
export const catalogBucket = 'catalog-private';
export const invoiceBucket = 'invoices';
export const cadBucket = 'cad-exports';
export const repairBucket = 'repair-attachments';
type Bucket = typeof cadBucket | typeof repairBucket | typeof invoiceBucket | typeof avatarBucket | typeof documentBucket | typeof catalogBucket;
const signatureChecks = {
  'image/jpeg': (bytes: Buffer) => bytes.subarray(0, 3).equals(Buffer.from([255, 216, 255])),
  'image/png': (bytes: Buffer) => bytes.subarray(0, 8).equals(Buffer.from([137,80,78,71,13,10,26,10])),
  'image/webp': (bytes: Buffer) => bytes.toString('ascii', 0, 4) === 'RIFF' && bytes.toString('ascii', 8, 12) === 'WEBP',
  'application/pdf': (bytes: Buffer) => bytes.toString('ascii', 0, 5) === '%PDF-',
};

export function validateFile(request: Request, bucket: Bucket) {
  const contentType = request.header('content-type')?.split(';')[0]?.toLowerCase();
  const bytes: unknown = request.body;
  const allowed = contentType && Object.hasOwn(signatureChecks, contentType)
    && (bucket !== documentBucket ? contentType.startsWith('image/') : contentType !== 'image/webp');
  if (!allowed || !Buffer.isBuffer(bytes) || !signatureChecks[contentType as keyof typeof signatureChecks](bytes)) {
    throw new ValidationError([{ path: 'file', message: bucket !== documentBucket ? 'Select a JPEG, PNG or WebP image.' : 'Select a JPEG, PNG or PDF document.' }]);
  }
  const max = (bucket !== documentBucket ? 5 : 10) * 1024 * 1024;
  if (bytes.length > max) throw new AppError({ statusCode: 413, code: 'VALIDATION_ERROR', message: 'The file is too large.' });
  return { bytes, contentType: contentType as keyof typeof signatureChecks };
}

export function bucketClient(bucket: Bucket) {
  const client = getSupabaseAdminClient();
  if (!client) throw new ServiceUnavailableError('Media storage is unavailable.');
  return client.storage.from(bucket);
}

export async function uploadObject(bucket: Bucket, path: string, file: ReturnType<typeof validateFile>) {
  const { error } = await bucketClient(bucket).upload(path, file.bytes, {
    contentType: file.contentType, upsert: false, cacheControl: bucket === avatarBucket ? '3600' : '0',
  });
  if (error) {
    logger.warn({ bucket, status: error.statusCode }, 'Storage upload failed');
    throw new ServiceUnavailableError('Upload could not be saved. Try again.');
  }
}

export async function uploadImage(owner: string, request: Request) {
  const file = validateFile(request, avatarBucket);
  const path = `${owner}/${randomUUID()}`;
  await uploadObject(avatarBucket, path, file);
  return path;
}

export async function deleteObject(bucket: Bucket, path: string) {
  try {
    const { error } = await bucketClient(bucket).remove([path]);
    if (error) throw error;
    return true;
  } catch {
    logger.warn({ bucket }, 'Storage object cleanup failed');
    return false;
  }
}

export function mediaUrl(path: unknown) {
  const client = getSupabaseAdminClient();
  return client && typeof path === 'string' ? client.storage.from(avatarBucket).getPublicUrl(path).data.publicUrl : null;
}

export async function documentUrl(path: string) {
  const expiresIn = 60;
  const { data, error } = await bucketClient(documentBucket).createSignedUrl(path, expiresIn);
  if (error || !data) throw new ServiceUnavailableError('Document preview is unavailable.');
  return { url: data.signedUrl, expiresIn };
}
