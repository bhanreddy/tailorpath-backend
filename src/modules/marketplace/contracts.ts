import { latitudeQuery, longitudeQuery, radiusKm } from '../geography/contracts.js';
import { z } from 'zod';
import { id, pagination } from '../identity/http.js';
import { pin, text } from '../identity/contracts.js';

export const slug = z.string().trim().regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/).max(80);
export const code = z.string().regex(/^[a-z][a-z0-9_]{0,39}$/);
export const unit = z.enum(['piece','pair','set','pack','box','spool','roll','meter','centimeter','yard','kilogram','gram']);
export const quantity = z.string().regex(/^\d{1,10}(?:\.\d{1,6})?$/);
const exactStock = z.string().regex(/^-?\d{1,13}(?:\.\d{1,12})?$/);
export const minor = z.string().regex(/^(0|[1-9]\d{0,11})$/);
const positive = (value: string) => /[1-9]/.test(value);
const specs = z.record(text(60), text(380)).refine((x) => Object.keys(x).length <= 36).default({});
const attributes = z.record(code, z.array(text()).min(1).max(12)).refine((x) => Object.keys(x).length <= 24).default({});
const variantAttributes = z.record(code, text()).refine((x) => Object.keys(x).length <= 16).default({});
const short = text(200).nullish();
const notes = text(1000).nullish();
const https = z.url({ protocol: /^https$/ }).max(800);
export const productInput = z.strictObject({
  id: id.optional(), revision: z.number().int().positive().optional(), categoryId: id, brandId: id.nullish(),
  title: text(160), slug, subtitle: short, description: text(5000), manufacturer: short, modelNumber: short,
  countryOfOrigin: z.string().regex(/^[A-Z]{2}$/).nullish(), warranty: notes, careInstructions: notes, compatibility: notes,
  condition: z.enum(['new','refurbished','used']).default('new'),
  hsnCode: z.string().regex(/^\d{4,8}$/).nullish(), gstRateBps: z.number().int().min(0).max(2800).nullish(),
  specifications: specs, attributes,
  variants: z.array(z.strictObject({
    id: id.optional(), title: text(120), inventoryUnit: unit, mrpMinor: minor.nullish(),
    attributes: variantAttributes, specifications: specs,
  })).max(48).default([]),
});
export const catalogStatus = z.enum(['draft','pending','submitted','under_review','approved','published','changes_requested','rejected','unpublished','archived']);
export const reviewInput = z.strictObject({ revision: z.number().int().min(1), reason: text(1500).optional() });
export const offerInput = z.strictObject({
  id: id.optional(), variantId: id, sku: text(80), priceMinor: minor.refine(positive), mrpMinor: minor.nullish(),
  wholesaleOnly: z.boolean().default(false), sellUnit: unit, packSize: quantity.refine(positive).default('1'),
  minimum: quantity.refine(positive).default('1'), increment: quantity.refine(positive).default('1'), maximum: quantity.refine(positive).nullish(),
  fulfillment: z.enum(['shipping','pickup','both']).default('shipping'),
  dispatchDays: z.number().int().min(0).max(90), returns: notes, warranty: notes,
  status: z.enum(['draft','active','paused','archived']).default('draft'),
  tiers: z.array(z.strictObject({ minimum: quantity.refine(positive), priceMinor: minor.refine(positive) })).max(24).default([]),
});
export const movement = z.enum(['initial','received','adjustment','correction','damaged','recovered','threshold']);
const inventoryCommand = {
  skuId: id, locationId: id, quantity: exactStock, reason: text(600),
  version: z.string().regex(/^\d{1,18}$/).optional(),
};
export const adjustment = z.strictObject({
  ...inventoryCommand, operation: movement, safetyStock: exactStock.refine((value) => !value.startsWith('-')).optional(),
});
export const transfer = z.strictObject({ ...inventoryCommand, destinationId: id });
export const location = z.strictObject({ name: text(100), kind: z.enum(['warehouse','store']) });
export const listing = pagination.extend({ q: z.string().trim().max(120).optional() });
export const categoryInput = z.strictObject({
  parentId: id.nullable().default(null), slug, name: text(100), description: notes,
  imageUrl: https.nullish(), sortOrder: z.number().int().min(-1000).max(1000).default(0),
  featured: z.boolean().default(false), active: z.boolean().default(true),
});
export const brandInput = z.strictObject({
  slug, name: text(120), logoUrl: https.nullish(), websiteUrl: https.nullish(), active: z.boolean().default(true),
});
export const attributeInput = z.strictObject({
  code, name: text(100), type: z.enum(['text','number','boolean','enum']), searchable: z.boolean().default(true),
  filterable: z.boolean().default(true), required: z.boolean().default(false), variant: z.boolean().default(false), categoryId: id,
  options: z.array(z.strictObject({ value: text(), label: text() })).max(80).default([]),
});
export const collectionInput = z.strictObject({
  slug, title: text(140), description: notes, active: z.boolean().default(false), featured: z.boolean().default(false),
  sortOrder: z.number().int().min(-1000).max(1000).default(0),
  products: z.array(id).max(100).refine((items) => new Set(items).size === items.length),
});
export const sectionInput = z.strictObject({
  title: text(140), collectionId: id, active: z.boolean().default(false), sortOrder: z.number().int().min(-1000).max(1000).default(0),
});
export const bannerInput = z.strictObject({
  title: text(120), subtitle: short, imageUrl: https, collectionId: id.nullish(),
  sortOrder: z.number().int().min(-1000).max(1000).default(0), active: z.boolean().default(false),
});
export const synonymInput = z.strictObject({ term: text(80), replacement: text(80) });
export const mediaMeta = z.strictObject({
  variantId: id.optional(), alt: z.string().trim().max(200).default(''),
  primary: z.enum(['true','false']).default('false'),
  order: z.coerce.number().int().min(0).max(99).default(0), replace: id.optional(),
});
export const mediaOrder = z.strictObject({
  variantId: id.nullable().default(null), alt: z.string().trim().max(200).default(''),
  primary: z.boolean().default(false), order: z.number().int().min(0).max(99).default(0),
});
export const filters = z.strictObject({
  minPrice: minor.optional(), maxPrice: minor.optional(), seller: id.optional(), unit: unit.optional(), wholesale: z.boolean().optional(),
  available: z.boolean().optional(), minimumRating:z.number().min(1).max(5).optional(), brands: z.array(slug).min(1).max(12).optional(), attributes: attributes.optional(),
}).refine((v) => !v.minPrice || !v.maxPrice || BigInt(v.minPrice) <= BigInt(v.maxPrice), 'Price range is inverted.');
export const browse = z.object({
  q: z.string().trim().max(120).default(''), category: slug.optional(),
  filters: z.string().max(2400).optional(), sort: z.enum(['relevance','price_asc','price_desc','newest','rating']).default('relevance'),
  cursor: z.string().max(200).optional(), limit: z.coerce.number().int().min(1).max(48).default(24),
});
export const storesQuery = pagination.extend({
  locality: text(120).optional(), city: text(120).optional(), pin: pin.optional(),
  lat: latitudeQuery.optional(), lng: longitudeQuery.optional(), radiusKm,
  category: text(100).optional(), productId: id.optional(), brand: slug.optional(),
  wholesale: z.enum(['true','false']).optional(), pickup: z.enum(['true','false']).optional(),
  delivery: z.enum(['true','false']).optional(), open: z.enum(['true','false']).optional(),
}).refine((v) => (v.lat===undefined)===(v.lng===undefined),'Enter both location coordinates.');
export const productCard = z.object({
  id, slug, title: z.string(), subtitle: z.string().nullable(), brand: z.string().nullable(),
  categorySlug: slug, imageId: id.nullable(), publishedAt: z.iso.datetime(),
  rating:z.object({ average:z.number().min(1).max(5),count:z.number().int().positive() }).nullable(),
  priceMinor: minor.nullable(), currency: z.string().nullable(), inStock: z.boolean(), wholesale: z.boolean(),
});
export const productPage = z.object({ items: z.array(productCard), nextCursor: z.string().nullable(), total: z.number().int().nonnegative() });
export const offerDisplay = z.object({
  id, product_id: id, variant_id: id, vendor_id: id, seller: z.string(), verified: z.boolean(),
  priceMinor: minor, mrpMinor: minor.nullable(), currency: z.string(),
  minimum: quantity, maximum: quantity.nullable(), increment: quantity, sellUnit: unit, inventoryUnit: unit,
  packSize: quantity, wholesaleOnly: z.boolean(), wholesale: z.boolean(), fulfillment: z.enum(['shipping','pickup','both']),
  dispatchDays: z.number().int(), returns: z.string().nullable(), warranty: z.string().nullable(),
  inStock: z.boolean(), tiers: z.array(z.object({ minimum: quantity, priceMinor: minor })),
});

export const vendorCollectionInput = collectionInput.omit({ featured:true });
export const storeInput = z.strictObject({
  organizationId:id,name:text(140),description:notes,category:short,address:text(220),locality:text(120),city:text(120),state:text(120),
  pin,latitude:z.number().min(-90).max(90).nullable().default(null),longitude:z.number().min(-180).max(180).nullable().default(null),
  active:z.boolean().default(false),photos:z.array(https).max(12).default([]),locations:z.array(id).max(12).default([]),
  timeZone:text(80).optional(),
  pickup:z.boolean().optional(),
  holidayHours:z.array(z.strictObject({
    date:z.iso.date(),opens:z.string().regex(/^([01]\d|2[0-3]):[0-5]\d$/).nullish(),
    closes:z.string().regex(/^([01]\d|2[0-3]):[0-5]\d$/).nullish(),closed:z.boolean().default(false),
  }).refine((h) => h.closed ? !h.opens && !h.closes : !!h.opens && !!h.closes && h.opens!==h.closes,'Enter valid holiday hours.'))
    .max(60).refine((hours) => new Set(hours.map((h) => h.date)).size===hours.length,'Use each holiday date once.').optional(),
  hours:z.array(z.strictObject({
    day:z.number().int().min(0).max(6),opens:z.string().regex(/^([01]\d|2[0-3]):[0-5]\d$/).nullish(),
    closes:z.string().regex(/^([01]\d|2[0-3]):[0-5]\d$/).nullish(),closed:z.boolean().default(false),
  }).refine((h) => h.closed ? !h.opens && !h.closes : !!h.opens && !!h.closes && h.opens!==h.closes, 'Enter valid operating hours.')).max(7).refine((hours) => new Set(hours.map((h) => h.day)).size===hours.length,'Use each weekday once.').default([]),
}).refine((s) => (s.latitude===null)===(s.longitude===null),'Enter both coordinates.');
