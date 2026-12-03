import { z } from 'zod';
import { id } from './http.js';

export const text = (max = 120) => z.string().trim().min(1).max(max);
export const phone = z.string().trim().regex(/^\+[1-9]\d{7,14}$/, 'Enter a phone number with country code.');
export const pin = z.string().regex(/^[1-9]\d{5}$/, 'Enter a valid six-digit Indian PIN code.');
export const email = z.email().max(254).transform((value) => value.toLowerCase());
export const languages = z.enum(['en', 'kn', 'te', 'hi']);
export const interests = z.enum(['shop', 'book_services', 'tailor_business', 'sell', 'technician', 'learn', 'create']);
export const currencies = z.enum(['INR', 'USD', 'EUR', 'GBP']);
export const orgTypes = z.enum(['tailor_business', 'boutique', 'local_store', 'vendor', 'wholesale_supplier',
  'service_business', 'institution', 'training_institute', 'garment_manufacturer', 'creator_studio']);
export const memberRole = z.enum(['manager', 'staff', 'accountant', 'dispatch']);
export const partnerType = z.enum(['tailor_business', 'boutique', 'vendor', 'technician', 'creator', 'trainer', 'local_store', 'institution']);
export const applicationStatus = z.enum(['draft','submitted','under_review','changes_requested','resubmitted','approved',
  'rejected','suspended','withdrawn','reverification_required']);
export const coordinateShape = {
  latitude: z.number().min(-90).max(90).nullable(),
  longitude: z.number().min(-180).max(180).nullable(),
};
export const addressInput = z.strictObject({
  label: text(45),
  recipient_name: text(),
  phone_e164: phone,
  line1: text(200),
  line2: text(200).nullish(),
  locality: text().nullish(),
  landmark: text().nullish(),
  city: text(),
  district: text().nullish(),
  state: text(),
  pin_code: pin,
  country_code: z.literal('IN').default('IN'),
  ...coordinateShape,
}).refine((item) => (item.latitude === null) === (item.longitude === null), 'Enter both coordinates or leave both blank.');
export const addressOutput = z.object({
  id, label: z.string(), recipient_name: z.string(), phone_e164: z.string(), line1: z.string(),
  line2: z.string().nullable(), locality: z.string().nullable(), landmark: z.string().nullable(),
  city: z.string(), district: z.string().nullable(), state: z.string(), pin_code: z.string(), country_code: z.string(),
  ...coordinateShape, is_default: z.boolean(), is_service_default: z.boolean(),
  created_at: z.iso.datetime({ offset: true }), updated_at: z.iso.datetime({ offset: true }),
});
export const orgInput = z.strictObject({
  org_type: orgTypes, trade_name: text(), legal_name: text(), description: text(1000).nullish(),
  support_email: email.nullish(), support_phone_e164: phone.nullish(),
  business_address: addressInput.nullish(),
});
export const orgPatch = orgInput.omit({ org_type: true }).partial();
export const profilePatch = z.strictObject({
  full_name: text(), display_name: text().nullable(), preferred_language: languages,
}).partial();
export const profileOutput = z.object({
  id, full_name: z.string(), display_name: z.string().nullable(), email: z.string().nullable(),
  phone_e164: z.string().nullable(), phone_verified: z.boolean(), avatar_url: z.string().nullable(),
  preferred_language: languages, account_status: z.string(), onboarding_completed: z.boolean(),
  default_delivery_address_id: id.nullable(), default_service_address_id: id.nullable(),
  currency: currencies, created_at: z.iso.datetime({ offset: true }),
});
export const notificationPatch = z.strictObject({
  push_enabled: z.boolean(), email_enabled: z.boolean(), whatsapp_enabled: z.boolean(),
  order_updates: z.boolean(), booking_updates: z.boolean(), studio_reminders: z.boolean(), promotions: z.boolean(),
}).partial();
export const preferencesPatch = z.strictObject({
  theme_preference: z.enum(['light', 'dark', 'system']), measurement_unit: z.enum(['in', 'cm']),
  currency: currencies, interests: z.array(interests).max(7), reduced_motion_override: z.boolean().nullable(),
  notifications: notificationPatch,
}).partial();

const contact = { name: text(), description: text(2400), contact_email: email.optional(), contact_phone: phone };
const experience = { years: z.number().int().min(0).max(80), specialties: text(600) };
const location = { city: text(), state: text(), pin_code: pin };
export const applicationPayloads = {
  institution: z.strictObject({ ...contact, ...location, institution_type: text(80), registration_reference: text(80).optional() }),
  tailor_business: z.strictObject({ ...contact, ...experience, ...location, verification_note: text(480).optional() }),
  boutique: z.strictObject({ ...contact, ...experience, ...location, verification_note: text(480).optional() }),
  vendor: z.strictObject({ ...contact, ...location, business_type: text(), categories: text(480), fulfillment: text(480),
    gstin: z.string().regex(/^\d{2}[A-Z]{5}\d{4}[A-Z][1-9A-Z]Z[0-9A-Z]$/).optional(), registration_reference: text(60).optional() }),
  local_store: z.strictObject({ ...contact, ...location, business_type: text(), categories: text(480), fulfillment: text(480),
    gstin: z.string().regex(/^\d{2}[A-Z]{5}\d{4}[A-Z][1-9A-Z]Z[0-9A-Z]$/).optional(), registration_reference: text(60).optional() }),
  technician: z.strictObject({ ...contact, ...experience, brands: text(480), service_areas: text(480), availability: text(480) }),
  creator: z.strictObject({ ...contact, ...experience, portfolio: z.url({ protocol: /^https$/ }).max(500).optional(),
    qualifications: text(480).optional() }),
  trainer: z.strictObject({ ...contact, ...experience, portfolio: z.url({ protocol: /^https$/ }).max(500).optional(),
    qualifications: text(480).optional() }),
};
export const documentKind = z.enum(['portfolio', 'certificate', 'business_registration']);
