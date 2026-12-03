import { z } from 'zod';
import { env } from '../../config/env.js';
import { id,pagination } from '../identity/http.js';

export const categories={
  stitching_tutorial:'Stitching',cutting_tutorial:'Garment cutting',fashion_design:'Fashion design',
  sewing_technique:'Sewing techniques',machine_maintenance:'Machine maintenance',vendor_showcase:'Vendor showcase',
  product_demo:'Product demonstrations',embroidery:'Embroidery',business_tips:'Tailoring business',
  cad_tutorial:'Cutting CAD',boutique_portfolio:'Boutique portfolios',training:'Professional training',
} as const;
export const category=z.enum(categoriesToValues());
function categoriesToValues() { return Object.keys(categories) as [keyof typeof categories,...(keyof typeof categories)[]]; }
export const language=z.enum(['en','kn','te','hi','ta','ml','mr','bn']);
export const text=(max:number)=>z.string().trim().min(1).max(max);
export const handle=z.string().trim().toLowerCase().regex(/^[a-z0-9_]{3,32}$/);
const tags=z.array(z.string().trim().toLowerCase().regex(/^[\p{L}\p{N}_]{2,32}$/u)).max(10)
  .refine((items)=>new Set(items).size===items.length);
export const profile=z.strictObject({handle,displayName:text(80),bio:text(600).optional(),specialties:z.array(text(48)).max(8).default([])});
export const draft=z.strictObject({
  title:text(120),caption:text(280).optional(),description:z.string().trim().max(2000).default(''),
  category,language,audience:z.enum(['public','followers','private']),hashtags:tags.default([]),
  confirmRights:z.boolean(),commentsEnabled:z.boolean().default(true),
});
export const upload=z.strictObject({bytes:z.number().int().min(1).max(env.VIDEO_MAX_UPLOAD_BYTES),
  mime:z.enum(['video/mp4','video/quicktime','video/webm']),fingerprint:z.string().regex(/^[a-f0-9]{64}$/)});
export const decision=z.strictObject({reason:text(600)});
export const browse=pagination.extend({limit:z.coerce.number().int().min(1).max(30).default(12),
  category:category.optional(),language:language.optional(),q:text(100).optional(),creatorId:id.optional(),
  productId:id.optional(),organizationId:id.optional()});
