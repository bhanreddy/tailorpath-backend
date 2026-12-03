import { z } from 'zod';

export const coordinates = z.strictObject({
  lat: z.number().min(-90).max(90),
  lng: z.number().min(-180).max(180),
});
export const latitudeQuery = z.string().regex(/^-?\d{1,3}(\.\d{1,6})?$/).transform(Number).pipe(coordinates.shape.lat);
export const longitudeQuery = z.string().regex(/^-?\d{1,3}(\.\d{1,6})?$/).transform(Number).pipe(coordinates.shape.lng);
export const localityInput = z.string().trim().min(1).max(120);
export const pinCode = z.string().regex(/^[1-9]\d{5}$/);
export const radiusKm = z.coerce.number().int().min(1).max(100).default(25);
