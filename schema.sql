-- ============================================================================
-- TAILORPATH MASTER POSTGRESQL SCHEMA (GENERATED FROM ORDERED MIGRATIONS)
-- DO NOT EDIT DIRECTLY — edit backend/supabase/migrations/*.sql and run:
--   pnpm db:build-schema
-- ============================================================================

-- >>> BEGIN MIGRATION: 0001_extensions_and_identity.sql
-- ============================================================================
-- Migration 0001: Extensions, Core Helpers & Identity / Organization Domain
-- ============================================================================

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pgcrypto') THEN
    CREATE EXTENSION IF NOT EXISTS pgcrypto;
  END IF;
END $$;
CREATE EXTENSION IF NOT EXISTS pg_trgm;

-- ----------------------------------------------------------------------------
-- Shared Trigger & Sequence Functions
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_immutable_mutation()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'Table %.% is append-only and immutable (% prohibited)', TG_TABLE_SCHEMA, TG_TABLE_NAME, TG_OP
    USING ERRCODE = '42501';
END;
$$;

CREATE SEQUENCE IF NOT EXISTS public.business_ref_seq START 100001;

CREATE OR REPLACE FUNCTION public.generate_business_code(prefix text)
RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
  seq_val bigint;
BEGIN
  seq_val := nextval('public.business_ref_seq');
  RETURN upper(prefix) || '-' || to_char(now() AT TIME ZONE 'UTC', 'YYYYMM') || '-' || lpad(seq_val::text, 6, '0');
END;
$$;

-- ----------------------------------------------------------------------------
-- Identity & RBAC Tables
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.profiles (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  full_name text NOT NULL CHECK (char_length(trim(full_name)) >= 1),
  display_name text,
  email text,
  phone_e164 text,
  phone_verified boolean NOT NULL DEFAULT false,
  avatar_url text,
  preferred_language text NOT NULL DEFAULT 'en' CHECK (preferred_language IN ('en', 'kn', 'te', 'hi')),
  account_status text NOT NULL DEFAULT 'active' CHECK (account_status IN ('active', 'suspended', 'pending_deletion', 'deleted')),
  onboarding_completed boolean NOT NULL DEFAULT false,
  last_active_workspace_id uuid,
  deleted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT profiles_phone_format_chk CHECK (phone_e164 IS NULL OR phone_e164 ~ '^\+[1-9][0-9]{7,14}$')
);

CREATE INDEX IF NOT EXISTS idx_profiles_phone_e164 ON public.profiles(phone_e164) WHERE phone_e164 IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_profiles_status ON public.profiles(account_status);

CREATE TRIGGER trg_profiles_updated_at
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.roles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE CHECK (code ~ '^[a-z][a-z0-9_]{1,48}$'),
  name text NOT NULL,
  description text NOT NULL,
  scope text NOT NULL CHECK (scope IN ('global', 'organization', 'platform_ops')),
  is_system boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.permissions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE CHECK (code ~ '^[a-z][a-z0-9_.*:-]{2,80}$'),
  domain text NOT NULL,
  description text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.role_permissions (
  role_id uuid NOT NULL REFERENCES public.roles(id) ON DELETE CASCADE,
  permission_id uuid NOT NULL REFERENCES public.permissions(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (role_id, permission_id)
);

CREATE TABLE IF NOT EXISTS public.organizations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_type text NOT NULL CHECK (org_type IN ('tailor_business', 'vendor', 'local_store', 'institution', 'creator_studio')),
  legal_name text NOT NULL,
  trade_name text NOT NULL,
  slug text NOT NULL UNIQUE,
  gstin text CHECK (gstin IS NULL OR gstin ~ '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z]{1}[1-9A-Z]{1}Z[0-9A-Z]{1}$'),
  pan text CHECK (pan IS NULL OR pan ~ '^[A-Z]{5}[0-9]{4}[A-Z]{1}$'),
  support_email text,
  support_phone_e164 text,
  verification_status text NOT NULL DEFAULT 'draft' CHECK (verification_status IN ('draft', 'submitted', 'under_review', 'approved', 'rejected', 'suspended', 'reverification_required')),
  is_active boolean NOT NULL DEFAULT true,
  owner_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_organizations_owner ON public.organizations(owner_user_id);
CREATE INDEX IF NOT EXISTS idx_organizations_type_status ON public.organizations(org_type, verification_status);

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'profiles_last_active_workspace_fkey'
  ) THEN
    ALTER TABLE public.profiles
      ADD CONSTRAINT profiles_last_active_workspace_fkey
      FOREIGN KEY (last_active_workspace_id)
      REFERENCES public.organizations(id)
      ON DELETE SET NULL;
  END IF;
END $$;

CREATE TRIGGER trg_organizations_updated_at
  BEFORE UPDATE ON public.organizations
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.user_roles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  role_id uuid NOT NULL REFERENCES public.roles(id) ON DELETE CASCADE,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE CASCADE,
  granted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_user_roles_unique_global
  ON public.user_roles(user_id, role_id)
  WHERE organization_id IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS idx_user_roles_unique_org
  ON public.user_roles(user_id, role_id, organization_id)
  WHERE organization_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_user_roles_user ON public.user_roles(user_id) WHERE is_active = true;

CREATE TABLE IF NOT EXISTS public.organization_members (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  member_role text NOT NULL CHECK (member_role IN ('owner', 'manager', 'staff', 'cutter', 'tailor', 'dispatch', 'accountant', 'buyer')),
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('invited', 'active', 'suspended', 'removed')),
  permissions_override jsonb NOT NULL DEFAULT '{}'::jsonb,
  joined_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, user_id)
);

CREATE INDEX IF NOT EXISTS idx_org_members_user ON public.organization_members(user_id) WHERE status = 'active';

CREATE TRIGGER trg_org_members_updated_at
  BEFORE UPDATE ON public.organization_members
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.organization_invitations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  invited_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  invitee_email text,
  invitee_phone_e164 text,
  target_role text NOT NULL,
  token_hash text NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'expired', 'revoked')),
  expires_at timestamptz NOT NULL,
  accepted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  accepted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (invitee_email IS NOT NULL OR invitee_phone_e164 IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS public.addresses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid REFERENCES public.profiles(id) ON DELETE CASCADE,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE CASCADE,
  label text NOT NULL DEFAULT 'Home',
  recipient_name text NOT NULL,
  phone_e164 text NOT NULL CHECK (phone_e164 ~ '^\+[1-9][0-9]{7,14}$'),
  line1 text NOT NULL,
  line2 text,
  landmark text,
  city text NOT NULL,
  district text,
  state text NOT NULL,
  pin_code char(6) NOT NULL CHECK (pin_code ~ '^[1-9][0-9]{5}$'),
  country_code char(2) NOT NULL DEFAULT 'IN',
  latitude numeric(9, 6),
  longitude numeric(9, 6),
  is_default boolean NOT NULL DEFAULT false,
  deleted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((user_id IS NOT NULL) <> (organization_id IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS idx_addresses_user ON public.addresses(user_id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_addresses_pin ON public.addresses(pin_code) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS idx_addresses_single_default_user
  ON public.addresses(user_id)
  WHERE user_id IS NOT NULL AND is_default = true AND deleted_at IS NULL;

CREATE TRIGGER trg_addresses_updated_at
  BEFORE UPDATE ON public.addresses
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.user_preferences (
  user_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  theme_preference text NOT NULL DEFAULT 'system' CHECK (theme_preference IN ('light', 'dark', 'system')),
  measurement_unit text NOT NULL DEFAULT 'in' CHECK (measurement_unit IN ('in', 'cm')),
  default_pin_code char(6) CHECK (default_pin_code IS NULL OR default_pin_code ~ '^[1-9][0-9]{5}$'),
  default_city text,
  reduced_motion_override boolean,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_user_preferences_updated_at
  BEFORE UPDATE ON public.user_preferences
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.consent_records (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  consent_type text NOT NULL CHECK (consent_type IN ('terms_of_service', 'privacy_policy', 'measurement_storage', 'location_tracking', 'marketing_whatsapp', 'marketing_push')),
  policy_version text NOT NULL,
  granted boolean NOT NULL,
  source text NOT NULL DEFAULT 'mobile_app',
  ip_address inet,
  user_agent text,
  recorded_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_consent_records_user ON public.consent_records(user_id, consent_type, recorded_at DESC);

CREATE TABLE IF NOT EXISTS public.device_tokens (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  platform text NOT NULL CHECK (platform IN ('android', 'ios', 'web')),
  provider text NOT NULL CHECK (provider IN ('expo', 'fcm', 'apns', 'web_push')),
  token text NOT NULL,
  device_id text,
  is_active boolean NOT NULL DEFAULT true,
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, token)
);

CREATE TABLE IF NOT EXISTS public.verification_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  applicant_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE CASCADE,
  partner_type text NOT NULL CHECK (partner_type IN ('vendor', 'technician', 'tailor_business', 'creator', 'local_store')),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'submitted', 'under_review', 'approved', 'rejected', 'suspended', 'reverification_required')),
  submitted_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  document_paths jsonb NOT NULL DEFAULT '[]'::jsonb,
  reviewed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  review_notes text,
  rejection_reason text,
  submitted_at timestamptz,
  reviewed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_verification_requests_status ON public.verification_requests(status, partner_type, created_at DESC);

CREATE TRIGGER trg_verification_requests_updated_at
  BEFORE UPDATE ON public.verification_requests
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
-- <<< END MIGRATION: 0001_extensions_and_identity.sql

-- >>> BEGIN MIGRATION: 0002_marketplace.sql
-- ============================================================================
-- Migration 0002: Multi-Vendor Marketplace Domain
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.categories (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  parent_id uuid REFERENCES public.categories(id) ON DELETE RESTRICT,
  slug text NOT NULL UNIQUE,
  name text NOT NULL,
  description text,
  icon_name text,
  image_url text,
  gst_rate_bps integer NOT NULL DEFAULT 1800 CHECK (gst_rate_bps >= 0 AND gst_rate_bps <= 2800),
  hsn_code text,
  sort_order integer NOT NULL DEFAULT 0,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_categories_parent ON public.categories(parent_id, sort_order) WHERE is_active = true;

CREATE TRIGGER trg_categories_updated_at
  BEFORE UPDATE ON public.categories
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.brands (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  slug text NOT NULL UNIQUE,
  name text NOT NULL UNIQUE,
  logo_url text,
  website_url text,
  is_verified boolean NOT NULL DEFAULT false,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.vendors (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL UNIQUE REFERENCES public.organizations(id) ON DELETE RESTRICT,
  display_name text NOT NULL,
  support_phone_e164 text,
  dispatch_pin_code char(6) NOT NULL CHECK (dispatch_pin_code ~ '^[1-9][0-9]{5}$'),
  dispatch_state text NOT NULL,
  verification_status text NOT NULL DEFAULT 'draft' CHECK (verification_status IN ('draft', 'submitted', 'under_review', 'approved', 'rejected', 'suspended', 'reverification_required')),
  is_active boolean NOT NULL DEFAULT false,
  rating_avg numeric(3, 2) NOT NULL DEFAULT 0.00 CHECK (rating_avg >= 0 AND rating_avg <= 5),
  rating_count integer NOT NULL DEFAULT 0 CHECK (rating_count >= 0),
  fulfillment_sla_hours integer NOT NULL DEFAULT 48 CHECK (fulfillment_sla_hours > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_vendors_active ON public.vendors(is_active, verification_status);

CREATE TRIGGER trg_vendors_updated_at
  BEFORE UPDATE ON public.vendors
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  category_id uuid NOT NULL REFERENCES public.categories(id) ON DELETE RESTRICT,
  brand_id uuid REFERENCES public.brands(id) ON DELETE SET NULL,
  slug text NOT NULL UNIQUE,
  title text NOT NULL,
  subtitle text,
  description text NOT NULL,
  specifications jsonb NOT NULL DEFAULT '{}'::jsonb,
  hsn_code text,
  gst_rate_bps integer NOT NULL DEFAULT 1800 CHECK (gst_rate_bps >= 0 AND gst_rate_bps <= 2800),
  moderation_status text NOT NULL DEFAULT 'pending' CHECK (moderation_status IN ('draft', 'pending', 'approved', 'rejected', 'archived')),
  is_returnable boolean NOT NULL DEFAULT true,
  return_window_days integer NOT NULL DEFAULT 7 CHECK (return_window_days >= 0),
  rating_avg numeric(3, 2) NOT NULL DEFAULT 0.00 CHECK (rating_avg >= 0 AND rating_avg <= 5),
  rating_count integer NOT NULL DEFAULT 0 CHECK (rating_count >= 0),
  search_vector tsvector GENERATED ALWAYS AS (
    setweight(to_tsvector('english', coalesce(title, '')), 'A') ||
    setweight(to_tsvector('english', coalesce(subtitle, '')), 'B') ||
    setweight(to_tsvector('english', coalesce(description, '')), 'C')
  ) STORED,
  deleted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_products_category_active ON public.products(category_id, moderation_status) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_products_search_vector ON public.products USING GIN (search_vector);
CREATE INDEX IF NOT EXISTS idx_products_title_trgm ON public.products USING GIN (title gin_trgm_ops);

CREATE TRIGGER trg_products_updated_at
  BEFORE UPDATE ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.product_variants (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  sku text NOT NULL UNIQUE,
  title text NOT NULL,
  option_values jsonb NOT NULL DEFAULT '{}'::jsonb,
  mrp_minor bigint NOT NULL CHECK (mrp_minor >= 0),
  weight_grams integer CHECK (weight_grams IS NULL OR weight_grams >= 0),
  dimensions_mm jsonb,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_product_variants_product ON public.product_variants(product_id) WHERE is_active = true;

CREATE TRIGGER trg_product_variants_updated_at
  BEFORE UPDATE ON public.product_variants
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.product_attributes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE,
  name text NOT NULL,
  data_type text NOT NULL CHECK (data_type IN ('text', 'number', 'boolean', 'enum')),
  is_filterable boolean NOT NULL DEFAULT true
);

CREATE TABLE IF NOT EXISTS public.product_attribute_values (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  attribute_id uuid NOT NULL REFERENCES public.product_attributes(id) ON DELETE CASCADE,
  value_text text NOT NULL,
  UNIQUE (product_id, attribute_id, value_text)
);

CREATE TABLE IF NOT EXISTS public.product_media (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  variant_id uuid REFERENCES public.product_variants(id) ON DELETE CASCADE,
  media_type text NOT NULL DEFAULT 'image' CHECK (media_type IN ('image', 'video')),
  storage_path text NOT NULL,
  public_url text NOT NULL,
  alt_text text NOT NULL DEFAULT '',
  sort_order integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_product_media_product ON public.product_media(product_id, sort_order);

CREATE TABLE IF NOT EXISTS public.vendor_offers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  vendor_id uuid NOT NULL REFERENCES public.vendors(id) ON DELETE CASCADE,
  variant_id uuid NOT NULL REFERENCES public.product_variants(id) ON DELETE CASCADE,
  seller_sku text NOT NULL,
  unit_price_minor bigint NOT NULL CHECK (unit_price_minor > 0),
  compare_at_price_minor bigint CHECK (compare_at_price_minor IS NULL OR compare_at_price_minor >= unit_price_minor),
  currency char(3) NOT NULL DEFAULT 'INR',
  min_order_qty integer NOT NULL DEFAULT 1 CHECK (min_order_qty >= 1),
  max_order_qty integer CHECK (max_order_qty IS NULL OR max_order_qty >= min_order_qty),
  is_wholesale boolean NOT NULL DEFAULT false,
  cod_eligible boolean NOT NULL DEFAULT true,
  shipping_fee_minor bigint NOT NULL DEFAULT 0 CHECK (shipping_fee_minor >= 0),
  free_shipping_above_minor bigint CHECK (free_shipping_above_minor IS NULL OR free_shipping_above_minor >= 0),
  estimated_dispatch_days integer NOT NULL DEFAULT 2 CHECK (estimated_dispatch_days >= 0),
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('draft', 'active', 'paused', 'out_of_stock', 'archived')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (vendor_id, variant_id, is_wholesale)
);

CREATE INDEX IF NOT EXISTS idx_vendor_offers_variant_price ON public.vendor_offers(variant_id, unit_price_minor ASC) WHERE status = 'active';
CREATE INDEX IF NOT EXISTS idx_vendor_offers_vendor ON public.vendor_offers(vendor_id, status);

CREATE TRIGGER trg_vendor_offers_updated_at
  BEFORE UPDATE ON public.vendor_offers
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.price_tiers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  offer_id uuid NOT NULL REFERENCES public.vendor_offers(id) ON DELETE CASCADE,
  min_qty integer NOT NULL CHECK (min_qty >= 2),
  unit_price_minor bigint NOT NULL CHECK (unit_price_minor > 0),
  UNIQUE (offer_id, min_qty)
);

CREATE TABLE IF NOT EXISTS public.inventories (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  offer_id uuid NOT NULL UNIQUE REFERENCES public.vendor_offers(id) ON DELETE CASCADE,
  available_qty integer NOT NULL DEFAULT 0 CHECK (available_qty >= 0),
  reserved_qty integer NOT NULL DEFAULT 0 CHECK (reserved_qty >= 0 AND reserved_qty <= available_qty),
  low_stock_threshold integer NOT NULL DEFAULT 5 CHECK (low_stock_threshold >= 0),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_inventories_updated_at
  BEFORE UPDATE ON public.inventories
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.inventory_movements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  inventory_id uuid NOT NULL REFERENCES public.inventories(id) ON DELETE CASCADE,
  movement_type text NOT NULL CHECK (movement_type IN ('restock', 'adjustment', 'reserve', 'release', 'commit_sale', 'return_restock')),
  delta_qty integer NOT NULL,
  reference_type text,
  reference_id uuid,
  actor_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  notes text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_inventory_movements_inv ON public.inventory_movements(inventory_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.wishlists (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL UNIQUE REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.wishlist_items (
  wishlist_id uuid NOT NULL REFERENCES public.wishlists(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  preferred_variant_id uuid REFERENCES public.product_variants(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (wishlist_id, product_id)
);

CREATE TABLE IF NOT EXISTS public.carts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL UNIQUE REFERENCES public.profiles(id) ON DELETE CASCADE,
  currency char(3) NOT NULL DEFAULT 'INR',
  applied_coupon_code text,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_carts_updated_at
  BEFORE UPDATE ON public.carts
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.cart_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  cart_id uuid NOT NULL REFERENCES public.carts(id) ON DELETE CASCADE,
  offer_id uuid NOT NULL REFERENCES public.vendor_offers(id) ON DELETE CASCADE,
  quantity integer NOT NULL CHECK (quantity > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (cart_id, offer_id)
);

CREATE TRIGGER trg_cart_items_updated_at
  BEFORE UPDATE ON public.cart_items
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.coupons (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE CHECK (code = upper(trim(code))),
  title text NOT NULL,
  discount_type text NOT NULL CHECK (discount_type IN ('percentage_bps', 'flat_minor')),
  discount_value integer NOT NULL CHECK (discount_value > 0),
  max_discount_minor bigint CHECK (max_discount_minor IS NULL OR max_discount_minor > 0),
  min_order_minor bigint NOT NULL DEFAULT 0 CHECK (min_order_minor >= 0),
  usage_limit_total integer CHECK (usage_limit_total IS NULL OR usage_limit_total > 0),
  usage_limit_per_user integer NOT NULL DEFAULT 1 CHECK (usage_limit_per_user > 0),
  valid_from timestamptz NOT NULL,
  valid_until timestamptz NOT NULL,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (valid_until > valid_from)
);

CREATE TABLE IF NOT EXISTS public.promotions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  vendor_id uuid REFERENCES public.vendors(id) ON DELETE CASCADE,
  name text NOT NULL,
  promo_type text NOT NULL CHECK (promo_type IN ('category_sale', 'bundle', 'free_shipping')),
  rules jsonb NOT NULL DEFAULT '{}'::jsonb,
  starts_at timestamptz NOT NULL,
  ends_at timestamptz NOT NULL,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-ORD'),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE SET NULL,
  status text NOT NULL DEFAULT 'pending_payment' CHECK (status IN ('pending_payment', 'confirmed', 'processing', 'packed', 'shipped', 'delivered', 'delivery_failed', 'cancelled', 'return_requested')),
  payment_method text NOT NULL CHECK (payment_method IN ('online', 'cod')),
  currency char(3) NOT NULL DEFAULT 'INR',
  subtotal_minor bigint NOT NULL CHECK (subtotal_minor >= 0),
  discount_minor bigint NOT NULL DEFAULT 0 CHECK (discount_minor >= 0),
  shipping_minor bigint NOT NULL DEFAULT 0 CHECK (shipping_minor >= 0),
  tax_minor bigint NOT NULL DEFAULT 0 CHECK (tax_minor >= 0),
  total_minor bigint NOT NULL CHECK (total_minor >= 0),
  coupon_code text,
  shipping_address_snapshot jsonb NOT NULL,
  placed_at timestamptz,
  cancelled_at timestamptz,
  cancellation_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_orders_user_cursor ON public.orders(user_id, created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_orders_status ON public.orders(status, created_at DESC);

CREATE TRIGGER trg_orders_updated_at
  BEFORE UPDATE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.coupon_redemptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  coupon_id uuid NOT NULL REFERENCES public.coupons(id) ON DELETE RESTRICT,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  discount_applied_minor bigint NOT NULL CHECK (discount_applied_minor >= 0),
  redeemed_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (coupon_id, order_id)
);

CREATE TABLE IF NOT EXISTS public.inventory_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  inventory_id uuid NOT NULL REFERENCES public.inventories(id) ON DELETE CASCADE,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  quantity integer NOT NULL CHECK (quantity > 0),
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'committed', 'released', 'expired')),
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_inv_reservations_expiry ON public.inventory_reservations(status, expires_at) WHERE status = 'active';
CREATE UNIQUE INDEX IF NOT EXISTS idx_inv_reservations_unique_active
  ON public.inventory_reservations(inventory_id, order_id)
  WHERE status = 'active';

CREATE TRIGGER trg_inv_reservations_updated_at
  BEFORE UPDATE ON public.inventory_reservations
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.vendor_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  vendor_order_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-VND'),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  vendor_id uuid NOT NULL REFERENCES public.vendors(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'pending_payment' CHECK (status IN ('pending_payment', 'confirmed', 'processing', 'packed', 'shipped', 'delivered', 'delivery_failed', 'cancelled', 'return_requested')),
  currency char(3) NOT NULL DEFAULT 'INR',
  subtotal_minor bigint NOT NULL CHECK (subtotal_minor >= 0),
  tax_minor bigint NOT NULL DEFAULT 0 CHECK (tax_minor >= 0),
  shipping_minor bigint NOT NULL DEFAULT 0 CHECK (shipping_minor >= 0),
  total_minor bigint NOT NULL CHECK (total_minor >= 0),
  invoice_number text,
  invoice_storage_path text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (order_id, vendor_id)
);

CREATE INDEX IF NOT EXISTS idx_vendor_orders_vendor_status ON public.vendor_orders(vendor_id, status, created_at DESC);

CREATE TRIGGER trg_vendor_orders_updated_at
  BEFORE UPDATE ON public.vendor_orders
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.order_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  vendor_order_id uuid NOT NULL REFERENCES public.vendor_orders(id) ON DELETE CASCADE,
  offer_id uuid NOT NULL REFERENCES public.vendor_offers(id) ON DELETE RESTRICT,
  variant_id uuid NOT NULL REFERENCES public.product_variants(id) ON DELETE RESTRICT,
  title_snapshot text NOT NULL,
  sku_snapshot text NOT NULL,
  quantity integer NOT NULL CHECK (quantity > 0),
  unit_price_minor bigint NOT NULL CHECK (unit_price_minor > 0),
  tax_rate_bps integer NOT NULL CHECK (tax_rate_bps >= 0),
  tax_minor bigint NOT NULL CHECK (tax_minor >= 0),
  line_total_minor bigint NOT NULL CHECK (line_total_minor >= 0),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_order_items_vendor_order ON public.order_items(vendor_order_id);

CREATE TABLE IF NOT EXISTS public.order_status_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  vendor_order_id uuid REFERENCES public.vendor_orders(id) ON DELETE CASCADE,
  from_status text,
  to_status text NOT NULL,
  actor_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  notes text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.shipments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  vendor_order_id uuid NOT NULL REFERENCES public.vendor_orders(id) ON DELETE CASCADE,
  carrier_code text NOT NULL,
  tracking_number text,
  label_storage_path text,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'label_created', 'picked_up', 'in_transit', 'out_for_delivery', 'delivered', 'failed', 'rto_initiated', 'rto_delivered')),
  estimated_delivery_at timestamptz,
  delivered_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_shipments_updated_at
  BEFORE UPDATE ON public.shipments
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.shipment_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shipment_id uuid NOT NULL REFERENCES public.shipments(id) ON DELETE CASCADE,
  event_code text NOT NULL,
  description text NOT NULL,
  location text,
  occurred_at timestamptz NOT NULL,
  raw_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.return_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  return_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-RET'),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  vendor_order_id uuid NOT NULL REFERENCES public.vendor_orders(id) ON DELETE RESTRICT,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  request_type text NOT NULL CHECK (request_type IN ('return_refund', 'replacement')),
  status text NOT NULL DEFAULT 'requested' CHECK (status IN ('requested', 'under_review', 'approved', 'rejected', 'pickup_scheduled', 'received', 'inspected', 'refund_initiated', 'resolved')),
  reason_code text NOT NULL,
  description text,
  evidence_paths jsonb NOT NULL DEFAULT '[]'::jsonb,
  refund_amount_minor bigint CHECK (refund_amount_minor IS NULL OR refund_amount_minor >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_return_requests_updated_at
  BEFORE UPDATE ON public.return_requests
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.return_items (
  return_request_id uuid NOT NULL REFERENCES public.return_requests(id) ON DELETE CASCADE,
  order_item_id uuid NOT NULL REFERENCES public.order_items(id) ON DELETE RESTRICT,
  quantity integer NOT NULL CHECK (quantity > 0),
  PRIMARY KEY (return_request_id, order_item_id)
);

CREATE TABLE IF NOT EXISTS public.product_reviews (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  order_item_id uuid NOT NULL UNIQUE REFERENCES public.order_items(id) ON DELETE RESTRICT,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  rating smallint NOT NULL CHECK (rating BETWEEN 1 AND 5),
  title text,
  body text,
  media_paths jsonb NOT NULL DEFAULT '[]'::jsonb,
  moderation_status text NOT NULL DEFAULT 'published' CHECK (moderation_status IN ('published', 'flagged', 'hidden')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_product_reviews_product ON public.product_reviews(product_id, created_at DESC) WHERE moderation_status = 'published';

CREATE TRIGGER trg_product_reviews_updated_at
  BEFORE UPDATE ON public.product_reviews
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
-- <<< END MIGRATION: 0002_marketplace.sql

-- >>> BEGIN MIGRATION: 0003_services.sql
-- ============================================================================
-- Migration 0003: On-Demand Sewing Machine Services Domain
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.service_categories (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  slug text NOT NULL UNIQUE,
  name text NOT NULL,
  description text NOT NULL,
  icon_name text,
  sort_order integer NOT NULL DEFAULT 0,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.services (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  category_id uuid NOT NULL REFERENCES public.service_categories(id) ON DELETE RESTRICT,
  slug text NOT NULL UNIQUE,
  name text NOT NULL,
  description text NOT NULL,
  machine_class text NOT NULL CHECK (machine_class IN ('domestic', 'industrial', 'embroidery', 'overlock', 'motor_electrical', 'all')),
  estimated_duration_mins integer NOT NULL DEFAULT 60 CHECK (estimated_duration_mins > 0),
  warranty_days integer NOT NULL DEFAULT 30 CHECK (warranty_days >= 0),
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_services_updated_at
  BEFORE UPDATE ON public.services
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Configurable inspection visit & service pricing (e.g. default ₹50 = 5000 paise)
CREATE TABLE IF NOT EXISTS public.service_price_rules (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  service_id uuid REFERENCES public.services(id) ON DELETE CASCADE,
  category_id uuid REFERENCES public.service_categories(id) ON DELETE CASCADE,
  city text,
  pin_prefix text,
  machine_class text CHECK (machine_class IS NULL OR machine_class IN ('domestic', 'industrial', 'embroidery', 'overlock', 'motor_electrical', 'all')),
  inspection_fee_minor bigint NOT NULL CHECK (inspection_fee_minor >= 0),
  base_service_charge_minor bigint NOT NULL DEFAULT 0 CHECK (base_service_charge_minor >= 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  gst_rate_bps integer NOT NULL DEFAULT 1800 CHECK (gst_rate_bps >= 0),
  priority integer NOT NULL DEFAULT 100,
  is_active boolean NOT NULL DEFAULT true,
  effective_from timestamptz NOT NULL DEFAULT now(),
  effective_until timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_service_price_rules_lookup ON public.service_price_rules(is_active, priority ASC);

CREATE TABLE IF NOT EXISTS public.technicians (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL UNIQUE REFERENCES public.profiles(id) ON DELETE CASCADE,
  display_name text NOT NULL,
  experience_years smallint NOT NULL DEFAULT 1 CHECK (experience_years >= 0),
  bio text,
  verification_status text NOT NULL DEFAULT 'draft' CHECK (verification_status IN ('draft', 'submitted', 'under_review', 'approved', 'rejected', 'suspended', 'reverification_required')),
  is_active boolean NOT NULL DEFAULT false,
  rating_avg numeric(3, 2) NOT NULL DEFAULT 0.00 CHECK (rating_avg >= 0 AND rating_avg <= 5),
  rating_count integer NOT NULL DEFAULT 0 CHECK (rating_count >= 0),
  completed_jobs_count integer NOT NULL DEFAULT 0 CHECK (completed_jobs_count >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_technicians_updated_at
  BEFORE UPDATE ON public.technicians
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.technician_skills (
  technician_id uuid NOT NULL REFERENCES public.technicians(id) ON DELETE CASCADE,
  service_category_id uuid NOT NULL REFERENCES public.service_categories(id) ON DELETE CASCADE,
  brand_name text NOT NULL DEFAULT 'All',
  proficiency text NOT NULL DEFAULT 'certified' CHECK (proficiency IN ('trainee', 'certified', 'master')),
  PRIMARY KEY (technician_id, service_category_id, brand_name)
);

CREATE TABLE IF NOT EXISTS public.technician_service_areas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  technician_id uuid NOT NULL REFERENCES public.technicians(id) ON DELETE CASCADE,
  pin_code char(6) NOT NULL CHECK (pin_code ~ '^[1-9][0-9]{5}$'),
  city text NOT NULL,
  is_active boolean NOT NULL DEFAULT true,
  UNIQUE (technician_id, pin_code)
);

CREATE INDEX IF NOT EXISTS idx_tech_service_areas_pin ON public.technician_service_areas(pin_code, is_active) WHERE is_active = true;

CREATE TABLE IF NOT EXISTS public.technician_availability (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  technician_id uuid NOT NULL REFERENCES public.technicians(id) ON DELETE CASCADE,
  slot_date date NOT NULL,
  start_time time NOT NULL,
  end_time time NOT NULL,
  is_available boolean NOT NULL DEFAULT true,
  CHECK (end_time > start_time),
  UNIQUE (technician_id, slot_date, start_time)
);

CREATE TABLE IF NOT EXISTS public.service_bookings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-SRV'),
  customer_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  service_id uuid NOT NULL REFERENCES public.services(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'requested' CHECK (status IN ('requested', 'assigned', 'accepted', 'scheduled', 'en_route', 'arrived', 'inspection', 'quote_pending', 'quote_approved', 'in_progress', 'completed', 'rejected', 'reassigned', 'cancelled', 'disputed', 'refunded')),
  machine_brand text NOT NULL,
  machine_model text,
  issue_summary text NOT NULL,
  issue_media_paths jsonb NOT NULL DEFAULT '[]'::jsonb,
  address_snapshot jsonb NOT NULL,
  service_pin_code char(6) NOT NULL CHECK (service_pin_code ~ '^[1-9][0-9]{5}$'),
  scheduled_start_at timestamptz NOT NULL,
  scheduled_end_at timestamptz NOT NULL,
  currency char(3) NOT NULL DEFAULT 'INR',
  inspection_fee_minor bigint NOT NULL CHECK (inspection_fee_minor >= 0),
  total_authorized_minor bigint NOT NULL DEFAULT 0 CHECK (total_authorized_minor >= 0),
  arrival_otp_hash text,
  completion_otp_hash text,
  cancelled_at timestamptz,
  cancellation_reason text,
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (scheduled_end_at > scheduled_start_at)
);

CREATE INDEX IF NOT EXISTS idx_service_bookings_customer ON public.service_bookings(customer_id, created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_service_bookings_status_pin ON public.service_bookings(status, service_pin_code, scheduled_start_at);

CREATE TRIGGER trg_service_bookings_updated_at
  BEFORE UPDATE ON public.service_bookings
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.booking_assignments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id uuid NOT NULL REFERENCES public.service_bookings(id) ON DELETE CASCADE,
  technician_id uuid NOT NULL REFERENCES public.technicians(id) ON DELETE RESTRICT,
  scheduled_slot_start timestamptz NOT NULL,
  status text NOT NULL DEFAULT 'assigned' CHECK (status IN ('assigned', 'accepted', 'scheduled', 'en_route', 'arrived', 'in_progress', 'completed', 'rejected', 'reassigned', 'cancelled')),
  assigned_at timestamptz NOT NULL DEFAULT now(),
  responded_at timestamptz,
  rejection_reason text
);

-- Prevent assigning the same technician to two overlapping active bookings at the exact same slot start
CREATE UNIQUE INDEX IF NOT EXISTS idx_booking_assignments_no_double_book
  ON public.booking_assignments(technician_id, scheduled_slot_start)
  WHERE status IN ('assigned', 'accepted', 'scheduled', 'en_route', 'arrived', 'in_progress');

CREATE TABLE IF NOT EXISTS public.booking_status_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id uuid NOT NULL REFERENCES public.service_bookings(id) ON DELETE CASCADE,
  from_status text,
  to_status text NOT NULL,
  actor_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  notes text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.inspection_reports (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id uuid NOT NULL UNIQUE REFERENCES public.service_bookings(id) ON DELETE CASCADE,
  technician_id uuid NOT NULL REFERENCES public.technicians(id) ON DELETE RESTRICT,
  diagnosis_summary text NOT NULL,
  findings jsonb NOT NULL DEFAULT '{}'::jsonb,
  photo_paths jsonb NOT NULL DEFAULT '[]'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.service_parts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sku text NOT NULL UNIQUE,
  name text NOT NULL,
  machine_class text NOT NULL,
  unit_price_minor bigint NOT NULL CHECK (unit_price_minor > 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  warranty_days integer NOT NULL DEFAULT 90 CHECK (warranty_days >= 0),
  is_active boolean NOT NULL DEFAULT true
);

CREATE TABLE IF NOT EXISTS public.service_quotes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id uuid NOT NULL REFERENCES public.service_bookings(id) ON DELETE CASCADE,
  inspection_report_id uuid NOT NULL REFERENCES public.inspection_reports(id) ON DELETE CASCADE,
  technician_id uuid NOT NULL REFERENCES public.technicians(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'pending_approval' CHECK (status IN ('pending_approval', 'approved', 'rejected', 'expired')),
  labor_charge_minor bigint NOT NULL CHECK (labor_charge_minor >= 0),
  parts_total_minor bigint NOT NULL CHECK (parts_total_minor >= 0),
  inspection_credit_minor bigint NOT NULL DEFAULT 0 CHECK (inspection_credit_minor >= 0),
  tax_minor bigint NOT NULL DEFAULT 0 CHECK (tax_minor >= 0),
  payable_total_minor bigint NOT NULL CHECK (payable_total_minor >= 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  approved_at timestamptz,
  rejected_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.service_quote_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  quote_id uuid NOT NULL REFERENCES public.service_quotes(id) ON DELETE CASCADE,
  service_part_id uuid REFERENCES public.service_parts(id) ON DELETE SET NULL,
  item_type text NOT NULL CHECK (item_type IN ('labor', 'spare_part', 'consumable')),
  description text NOT NULL,
  quantity integer NOT NULL DEFAULT 1 CHECK (quantity > 0),
  unit_price_minor bigint NOT NULL CHECK (unit_price_minor >= 0),
  line_total_minor bigint NOT NULL CHECK (line_total_minor >= 0)
);

CREATE TABLE IF NOT EXISTS public.service_reviews (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id uuid NOT NULL UNIQUE REFERENCES public.service_bookings(id) ON DELETE CASCADE,
  technician_id uuid NOT NULL REFERENCES public.technicians(id) ON DELETE RESTRICT,
  customer_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  rating smallint NOT NULL CHECK (rating BETWEEN 1 AND 5),
  comment text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.service_warranties (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id uuid NOT NULL UNIQUE REFERENCES public.service_bookings(id) ON DELETE CASCADE,
  warranty_code text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-WAR'),
  coverage_summary text NOT NULL,
  starts_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'claimed', 'expired', 'void'))
);
-- <<< END MIGRATION: 0003_services.sql

-- >>> BEGIN MIGRATION: 0004_tailor_erp.sql
-- ============================================================================
-- Migration 0004: TailorPath Studio / Tailor ERP Domain
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.tailor_businesses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL UNIQUE REFERENCES public.organizations(id) ON DELETE RESTRICT,
  business_name text NOT NULL,
  specializations text[] NOT NULL DEFAULT '{}'::text[],
  city text NOT NULL,
  pin_code char(6) NOT NULL CHECK (pin_code ~ '^[1-9][0-9]{5}$'),
  default_currency char(3) NOT NULL DEFAULT 'INR',
  default_measurement_unit text NOT NULL DEFAULT 'in' CHECK (default_measurement_unit IN ('in', 'cm')),
  invoice_prefix text NOT NULL DEFAULT 'INV',
  next_invoice_seq integer NOT NULL DEFAULT 1,
  is_public_marketplace_listed boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_tailor_businesses_updated_at
  BEFORE UPDATE ON public.tailor_businesses
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.garment_types (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE,
  name text NOT NULL,
  category text NOT NULL CHECK (category IN ('womens', 'mens', 'kids', 'uniform', 'alteration')),
  default_base_price_minor bigint NOT NULL DEFAULT 0 CHECK (default_base_price_minor >= 0),
  is_active boolean NOT NULL DEFAULT true
);

CREATE TABLE IF NOT EXISTS public.measurement_templates (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailor_business_id uuid REFERENCES public.tailor_businesses(id) ON DELETE CASCADE,
  garment_type_id uuid NOT NULL REFERENCES public.garment_types(id) ON DELETE CASCADE,
  name text NOT NULL,
  fields jsonb NOT NULL,
  unit text NOT NULL DEFAULT 'in' CHECK (unit IN ('in', 'cm')),
  is_system boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.tailor_customers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailor_business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE CASCADE,
  linked_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  full_name text NOT NULL,
  phone_e164 text NOT NULL CHECK (phone_e164 ~ '^\+[1-9][0-9]{7,14}$'),
  email text,
  gender text CHECK (gender IS NULL OR gender IN ('female', 'male', 'other', 'unspecified')),
  notes text,
  deleted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tailor_business_id, phone_e164)
);

CREATE INDEX IF NOT EXISTS idx_tailor_customers_biz ON public.tailor_customers(tailor_business_id, full_name) WHERE deleted_at IS NULL;

CREATE TRIGGER trg_tailor_customers_updated_at
  BEFORE UPDATE ON public.tailor_customers
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.customer_measurements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailor_business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE CASCADE,
  tailor_customer_id uuid NOT NULL REFERENCES public.tailor_customers(id) ON DELETE CASCADE,
  garment_type_id uuid NOT NULL REFERENCES public.garment_types(id) ON DELETE RESTRICT,
  template_id uuid REFERENCES public.measurement_templates(id) ON DELETE SET NULL,
  label text NOT NULL DEFAULT 'Standard Fit',
  unit text NOT NULL DEFAULT 'in' CHECK (unit IN ('in', 'cm')),
  current_version integer NOT NULL DEFAULT 1 CHECK (current_version >= 1),
  values jsonb NOT NULL,
  notes text,
  measured_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_customer_measurements_cust ON public.customer_measurements(tailor_business_id, tailor_customer_id);

CREATE TRIGGER trg_customer_measurements_updated_at
  BEFORE UPDATE ON public.customer_measurements
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.measurement_versions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  measurement_id uuid NOT NULL REFERENCES public.customer_measurements(id) ON DELETE CASCADE,
  version_number integer NOT NULL CHECK (version_number >= 1),
  unit text NOT NULL CHECK (unit IN ('in', 'cm')),
  values jsonb NOT NULL,
  change_notes text,
  recorded_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (measurement_id, version_number)
);

CREATE TABLE IF NOT EXISTS public.tailor_staff (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailor_business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE CASCADE,
  user_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  staff_name text NOT NULL,
  role_title text NOT NULL CHECK (role_title IN ('master_cutter', 'tailor', 'karigar', 'embroidery', 'finisher', 'manager')),
  phone_e164 text,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.tailoring_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-TLR'),
  tailor_business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE CASCADE,
  tailor_customer_id uuid NOT NULL REFERENCES public.tailor_customers(id) ON DELETE RESTRICT,
  parent_order_id uuid REFERENCES public.tailoring_orders(id) ON DELETE SET NULL,
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'confirmed', 'cutting', 'stitching', 'trial', 'alteration', 'ready', 'delivered', 'cancelled', 'on_hold')),
  priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('normal', 'urgent', 'express')),
  currency char(3) NOT NULL DEFAULT 'INR',
  total_amount_minor bigint NOT NULL DEFAULT 0 CHECK (total_amount_minor >= 0),
  advance_paid_minor bigint NOT NULL DEFAULT 0 CHECK (advance_paid_minor >= 0 AND advance_paid_minor <= total_amount_minor),
  trial_at timestamptz,
  delivery_due_at timestamptz NOT NULL,
  delivered_at timestamptz,
  notes text,
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_tailoring_orders_dashboard ON public.tailoring_orders(tailor_business_id, status, delivery_due_at);

CREATE TRIGGER trg_tailoring_orders_updated_at
  BEFORE UPDATE ON public.tailoring_orders
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.tailoring_order_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailoring_order_id uuid NOT NULL REFERENCES public.tailoring_orders(id) ON DELETE CASCADE,
  garment_type_id uuid NOT NULL REFERENCES public.garment_types(id) ON DELETE RESTRICT,
  measurement_id uuid REFERENCES public.customer_measurements(id) ON DELETE SET NULL,
  title text NOT NULL,
  quantity integer NOT NULL DEFAULT 1 CHECK (quantity > 0),
  unit_price_minor bigint NOT NULL CHECK (unit_price_minor >= 0),
  fabric_details text,
  stitching_instructions text,
  item_status text NOT NULL DEFAULT 'confirmed',
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.tailoring_order_status_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailoring_order_id uuid NOT NULL REFERENCES public.tailoring_orders(id) ON DELETE CASCADE,
  from_status text,
  to_status text NOT NULL,
  actor_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  notes text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.tailoring_order_attachments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailoring_order_id uuid NOT NULL REFERENCES public.tailoring_orders(id) ON DELETE CASCADE,
  attachment_type text NOT NULL CHECK (attachment_type IN ('design_reference', 'fabric_photo', 'measurement_sheet', 'delivery_proof')),
  storage_path text NOT NULL,
  caption text,
  uploaded_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.staff_assignments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailoring_order_id uuid NOT NULL REFERENCES public.tailoring_orders(id) ON DELETE CASCADE,
  staff_id uuid NOT NULL REFERENCES public.tailor_staff(id) ON DELETE CASCADE,
  stage text NOT NULL CHECK (stage IN ('cutting', 'stitching', 'embroidery', 'alteration', 'finishing')),
  status text NOT NULL DEFAULT 'assigned' CHECK (status IN ('assigned', 'in_progress', 'completed')),
  due_at timestamptz,
  assigned_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.tailor_inventory (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailor_business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE CASCADE,
  item_name text NOT NULL,
  category text NOT NULL,
  unit text NOT NULL DEFAULT 'meters',
  qty_on_hand numeric(12, 3) NOT NULL DEFAULT 0 CHECK (qty_on_hand >= 0),
  reorder_level numeric(12, 3) NOT NULL DEFAULT 5 CHECK (reorder_level >= 0),
  avg_cost_minor bigint NOT NULL DEFAULT 0 CHECK (avg_cost_minor >= 0),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_tailor_inventory_updated_at
  BEFORE UPDATE ON public.tailor_inventory
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.tailor_inventory_movements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailor_inventory_id uuid NOT NULL REFERENCES public.tailor_inventory(id) ON DELETE CASCADE,
  movement_type text NOT NULL CHECK (movement_type IN ('purchase', 'consume_order', 'adjustment', 'wastage')),
  delta_qty numeric(12, 3) NOT NULL,
  tailoring_order_id uuid REFERENCES public.tailoring_orders(id) ON DELETE SET NULL,
  notes text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.business_expenses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailor_business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE CASCADE,
  category text NOT NULL CHECK (category IN ('materials', 'wages', 'rent', 'utilities', 'machine_repair', 'other')),
  amount_minor bigint NOT NULL CHECK (amount_minor > 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  expense_date date NOT NULL,
  description text NOT NULL,
  receipt_storage_path text,
  recorded_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.invoices (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  invoice_number text NOT NULL UNIQUE,
  tailor_business_id uuid REFERENCES public.tailor_businesses(id) ON DELETE RESTRICT,
  vendor_order_id uuid REFERENCES public.vendor_orders(id) ON DELETE RESTRICT,
  tailoring_order_id uuid REFERENCES public.tailoring_orders(id) ON DELETE RESTRICT,
  buyer_name text NOT NULL,
  buyer_gstin text,
  seller_gstin text,
  currency char(3) NOT NULL DEFAULT 'INR',
  subtotal_minor bigint NOT NULL CHECK (subtotal_minor >= 0),
  discount_minor bigint NOT NULL DEFAULT 0 CHECK (discount_minor >= 0),
  cgst_minor bigint NOT NULL DEFAULT 0 CHECK (cgst_minor >= 0),
  sgst_minor bigint NOT NULL DEFAULT 0 CHECK (sgst_minor >= 0),
  igst_minor bigint NOT NULL DEFAULT 0 CHECK (igst_minor >= 0),
  total_minor bigint NOT NULL CHECK (total_minor >= 0),
  paid_minor bigint NOT NULL DEFAULT 0 CHECK (paid_minor >= 0),
  pdf_storage_path text,
  issued_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((vendor_order_id IS NOT NULL) OR (tailoring_order_id IS NOT NULL))
);

CREATE TABLE IF NOT EXISTS public.invoice_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  invoice_id uuid NOT NULL REFERENCES public.invoices(id) ON DELETE CASCADE,
  description text NOT NULL,
  hsn_sac_code text,
  quantity numeric(10, 2) NOT NULL CHECK (quantity > 0),
  unit_price_minor bigint NOT NULL CHECK (unit_price_minor >= 0),
  tax_rate_bps integer NOT NULL DEFAULT 0 CHECK (tax_rate_bps >= 0),
  line_total_minor bigint NOT NULL CHECK (line_total_minor >= 0)
);

CREATE TABLE IF NOT EXISTS public.appointments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailor_business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE CASCADE,
  tailor_customer_id uuid NOT NULL REFERENCES public.tailor_customers(id) ON DELETE CASCADE,
  tailoring_order_id uuid REFERENCES public.tailoring_orders(id) ON DELETE SET NULL,
  appointment_type text NOT NULL CHECK (appointment_type IN ('measurement', 'consultation', 'trial', 'delivery')),
  scheduled_at timestamptz NOT NULL,
  status text NOT NULL DEFAULT 'scheduled' CHECK (status IN ('scheduled', 'completed', 'missed', 'cancelled')),
  notes text,
  created_at timestamptz NOT NULL DEFAULT now()
);
-- <<< END MIGRATION: 0004_tailor_erp.sql

-- >>> BEGIN MIGRATION: 0005_cad.sql
-- ============================================================================
-- Migration 0005: Cutting CAD & Parametric Pattern Engine Domain
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.pattern_templates (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE,
  name text NOT NULL,
  garment_category text NOT NULL CHECK (garment_category IN ('blouse', 'kurti', 'salwar', 'shirt', 'trouser', 'sleeve', 'neckline', 'other')),
  description text NOT NULL,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.pattern_template_versions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  template_id uuid NOT NULL REFERENCES public.pattern_templates(id) ON DELETE CASCADE,
  version_number integer NOT NULL CHECK (version_number >= 1),
  verification_status text NOT NULL DEFAULT 'experimental' CHECK (verification_status IN ('experimental', 'verified', 'deprecated')),
  canonical_unit text NOT NULL DEFAULT 'cm' CHECK (canonical_unit IN ('cm', 'mm', 'in')),
  formula_spec_version text NOT NULL,
  default_seam_allowance_mm integer NOT NULL DEFAULT 12 CHECK (default_seam_allowance_mm >= 0),
  piece_definitions jsonb NOT NULL,
  verified_by_pattern_maker text,
  verified_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (template_id, version_number)
);

CREATE TABLE IF NOT EXISTS public.pattern_parameters (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  template_version_id uuid NOT NULL REFERENCES public.pattern_template_versions(id) ON DELETE CASCADE,
  param_key text NOT NULL,
  label text NOT NULL,
  canonical_unit text NOT NULL DEFAULT 'cm',
  min_value numeric(8, 2) NOT NULL,
  max_value numeric(8, 2) NOT NULL,
  default_value numeric(8, 2) NOT NULL,
  step_value numeric(6, 2) NOT NULL DEFAULT 0.5,
  is_required boolean NOT NULL DEFAULT true,
  sort_order integer NOT NULL DEFAULT 0,
  UNIQUE (template_version_id, param_key),
  CHECK (max_value >= min_value),
  CHECK (default_value >= min_value AND default_value <= max_value)
);

CREATE TABLE IF NOT EXISTS public.cad_projects (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  tailor_business_id uuid REFERENCES public.tailor_businesses(id) ON DELETE CASCADE,
  tailoring_order_id uuid REFERENCES public.tailoring_orders(id) ON DELETE SET NULL,
  template_version_id uuid NOT NULL REFERENCES public.pattern_template_versions(id) ON DELETE RESTRICT,
  title text NOT NULL,
  display_unit text NOT NULL DEFAULT 'in' CHECK (display_unit IN ('in', 'cm')),
  fabric_width_cm numeric(6, 2) NOT NULL DEFAULT 112.00 CHECK (fabric_width_cm > 0),
  allow_grain_rotation boolean NOT NULL DEFAULT false,
  current_version integer NOT NULL DEFAULT 1,
  deleted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_cad_projects_owner ON public.cad_projects(owner_user_id, updated_at DESC) WHERE deleted_at IS NULL;

CREATE TRIGGER trg_cad_projects_updated_at
  BEFORE UPDATE ON public.cad_projects
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.cad_project_versions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  cad_project_id uuid NOT NULL REFERENCES public.cad_projects(id) ON DELETE CASCADE,
  version_number integer NOT NULL CHECK (version_number >= 1),
  measurements_cm jsonb NOT NULL,
  adjustments jsonb NOT NULL DEFAULT '{}'::jsonb,
  estimated_fabric_length_cm numeric(8, 2),
  layout_efficiency_bps integer CHECK (layout_efficiency_bps IS NULL OR (layout_efficiency_bps >= 0 AND layout_efficiency_bps <= 10000)),
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (cad_project_id, version_number)
);

CREATE TABLE IF NOT EXISTS public.cad_pattern_pieces (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  cad_project_version_id uuid NOT NULL REFERENCES public.cad_project_versions(id) ON DELETE CASCADE,
  piece_code text NOT NULL,
  piece_name text NOT NULL,
  cut_quantity integer NOT NULL DEFAULT 1 CHECK (cut_quantity > 0),
  on_fold boolean NOT NULL DEFAULT false,
  grain_angle_deg smallint NOT NULL DEFAULT 0,
  seam_allowance_mm integer NOT NULL DEFAULT 12,
  geometry_svg_path text NOT NULL,
  bounding_box_cm jsonb NOT NULL,
  annotations jsonb NOT NULL DEFAULT '[]'::jsonb
);

CREATE TABLE IF NOT EXISTS public.cad_exports (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  cad_project_version_id uuid NOT NULL REFERENCES public.cad_project_versions(id) ON DELETE CASCADE,
  requested_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  export_format text NOT NULL CHECK (export_format IN ('pdf_a4_tiled', 'pdf_full_scale', 'svg', 'dxf')),
  status text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'processing', 'completed', 'failed')),
  calibration_mark_mm integer NOT NULL DEFAULT 100,
  storage_path text,
  error_message text,
  created_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz
);

CREATE TABLE IF NOT EXISTS public.cad_validation_cases (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  template_version_id uuid NOT NULL REFERENCES public.pattern_template_versions(id) ON DELETE CASCADE,
  case_name text NOT NULL,
  input_measurements_cm jsonb NOT NULL,
  expected_dimensions_cm jsonb NOT NULL,
  tolerance_cm numeric(4, 2) NOT NULL DEFAULT 0.10,
  supplied_by text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
-- <<< END MIGRATION: 0005_cad.sql

-- >>> BEGIN MIGRATION: 0006_content_academy.sql
-- ============================================================================
-- Migration 0006: Short Videos, Creator Ecosystem & Academy / Patterns Domain
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.creator_profiles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL UNIQUE REFERENCES public.profiles(id) ON DELETE CASCADE,
  handle text NOT NULL UNIQUE CHECK (handle ~ '^[a-z0-9_]{3,32}$'),
  display_name text NOT NULL,
  bio text,
  specialties text[] NOT NULL DEFAULT '{}'::text[],
  verification_status text NOT NULL DEFAULT 'draft' CHECK (verification_status IN ('draft', 'submitted', 'under_review', 'approved', 'rejected', 'suspended', 'reverification_required')),
  follower_count integer NOT NULL DEFAULT 0 CHECK (follower_count >= 0),
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_creator_profiles_updated_at
  BEFORE UPDATE ON public.creator_profiles
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.videos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creator_id uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE CASCADE,
  category text NOT NULL CHECK (category IN ('stitching_tutorial', 'cutting_tutorial', 'fashion_design', 'sewing_technique', 'machine_maintenance', 'vendor_showcase', 'product_demo', 'embroidery', 'business_tips')),
  title text NOT NULL,
  caption text,
  language text NOT NULL DEFAULT 'en' CHECK (language IN ('en', 'kn', 'te', 'hi')),
  duration_seconds integer CHECK (duration_seconds IS NULL OR duration_seconds > 0),
  processing_status text NOT NULL DEFAULT 'uploading' CHECK (processing_status IN ('uploading', 'processing', 'ready', 'failed')),
  moderation_status text NOT NULL DEFAULT 'pending' CHECK (moderation_status IN ('pending', 'published', 'flagged', 'removed')),
  like_count integer NOT NULL DEFAULT 0 CHECK (like_count >= 0),
  save_count integer NOT NULL DEFAULT 0 CHECK (save_count >= 0),
  comment_count integer NOT NULL DEFAULT 0 CHECK (comment_count >= 0),
  view_count bigint NOT NULL DEFAULT 0 CHECK (view_count >= 0),
  related_template_id uuid REFERENCES public.pattern_templates(id) ON DELETE SET NULL,
  published_at timestamptz,
  deleted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_videos_feed ON public.videos(moderation_status, processing_status, published_at DESC, id DESC) WHERE deleted_at IS NULL;

CREATE TRIGGER trg_videos_updated_at
  BEFORE UPDATE ON public.videos
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.video_media (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  video_id uuid NOT NULL UNIQUE REFERENCES public.videos(id) ON DELETE CASCADE,
  source_storage_path text NOT NULL,
  playback_hls_url text,
  playback_mp4_url text,
  thumbnail_url text,
  aspect_ratio numeric(5, 3) NOT NULL DEFAULT 0.562,
  provider_asset_id text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.video_likes (
  video_id uuid NOT NULL REFERENCES public.videos(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (video_id, user_id)
);

CREATE TABLE IF NOT EXISTS public.video_saves (
  video_id uuid NOT NULL REFERENCES public.videos(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (video_id, user_id)
);

CREATE TABLE IF NOT EXISTS public.video_comments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  video_id uuid NOT NULL REFERENCES public.videos(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  parent_comment_id uuid REFERENCES public.video_comments(id) ON DELETE CASCADE,
  body text NOT NULL CHECK (char_length(trim(body)) BETWEEN 1 AND 1000),
  moderation_status text NOT NULL DEFAULT 'published' CHECK (moderation_status IN ('published', 'flagged', 'hidden')),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_video_comments_video ON public.video_comments(video_id, created_at DESC) WHERE moderation_status = 'published';

CREATE TABLE IF NOT EXISTS public.creator_follows (
  creator_id uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE CASCADE,
  follower_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (creator_id, follower_user_id)
);

CREATE TABLE IF NOT EXISTS public.tagged_products (
  video_id uuid NOT NULL REFERENCES public.videos(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  timestamp_seconds integer CHECK (timestamp_seconds IS NULL OR timestamp_seconds >= 0),
  PRIMARY KEY (video_id, product_id)
);

CREATE TABLE IF NOT EXISTS public.content_reports (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reporter_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  target_type text NOT NULL CHECK (target_type IN ('video', 'comment', 'product', 'review', 'creator', 'user')),
  target_id uuid NOT NULL,
  reason_code text NOT NULL,
  details text,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'under_review', 'action_taken', 'dismissed')),
  reviewed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.courses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creator_id uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE RESTRICT,
  slug text NOT NULL UNIQUE,
  title text NOT NULL,
  description text NOT NULL,
  level text NOT NULL CHECK (level IN ('beginner', 'intermediate', 'masterclass')),
  language text NOT NULL DEFAULT 'en' CHECK (language IN ('en', 'kn', 'te', 'hi')),
  is_free boolean NOT NULL DEFAULT false,
  price_minor bigint NOT NULL DEFAULT 0 CHECK (price_minor >= 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  store_product_id_ios text,
  store_product_id_android text,
  thumbnail_url text,
  moderation_status text NOT NULL DEFAULT 'pending' CHECK (moderation_status IN ('draft', 'pending', 'published', 'archived')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_courses_updated_at
  BEFORE UPDATE ON public.courses
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.course_modules (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  course_id uuid NOT NULL REFERENCES public.courses(id) ON DELETE CASCADE,
  title text NOT NULL,
  sort_order integer NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS public.course_lessons (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  module_id uuid NOT NULL REFERENCES public.course_modules(id) ON DELETE CASCADE,
  title text NOT NULL,
  lesson_type text NOT NULL CHECK (lesson_type IN ('video', 'article', 'pattern_download', 'quiz')),
  duration_seconds integer,
  storage_path text,
  is_preview_free boolean NOT NULL DEFAULT false,
  sort_order integer NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS public.course_enrollments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  course_id uuid NOT NULL REFERENCES public.courses(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  enrolled_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  UNIQUE (course_id, user_id)
);

CREATE TABLE IF NOT EXISTS public.lesson_progress (
  enrollment_id uuid NOT NULL REFERENCES public.course_enrollments(id) ON DELETE CASCADE,
  lesson_id uuid NOT NULL REFERENCES public.course_lessons(id) ON DELETE CASCADE,
  watched_seconds integer NOT NULL DEFAULT 0 CHECK (watched_seconds >= 0),
  is_completed boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (enrollment_id, lesson_id)
);

CREATE TABLE IF NOT EXISTS public.pattern_licenses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE,
  name text NOT NULL,
  allows_commercial_garment_sales boolean NOT NULL DEFAULT true,
  allows_resale_of_pattern_file boolean NOT NULL DEFAULT false,
  terms_text text NOT NULL
);

CREATE TABLE IF NOT EXISTS public.marketplace_patterns (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creator_id uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE RESTRICT,
  template_version_id uuid REFERENCES public.pattern_template_versions(id) ON DELETE SET NULL,
  license_id uuid NOT NULL REFERENCES public.pattern_licenses(id) ON DELETE RESTRICT,
  slug text NOT NULL UNIQUE,
  title text NOT NULL,
  description text NOT NULL,
  preview_image_url text NOT NULL,
  pattern_storage_path text NOT NULL,
  is_free boolean NOT NULL DEFAULT false,
  price_minor bigint NOT NULL DEFAULT 0 CHECK (price_minor >= 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  store_product_id_ios text,
  store_product_id_android text,
  moderation_status text NOT NULL DEFAULT 'pending' CHECK (moderation_status IN ('draft', 'pending', 'published', 'archived')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_marketplace_patterns_updated_at
  BEFORE UPDATE ON public.marketplace_patterns
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.pattern_purchases (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  pattern_id uuid NOT NULL REFERENCES public.marketplace_patterns(id) ON DELETE RESTRICT,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  price_paid_minor bigint NOT NULL CHECK (price_paid_minor >= 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  billing_channel text NOT NULL CHECK (billing_channel IN ('free', 'apple_iap', 'google_play_billing', 'web_gateway')),
  purchased_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (pattern_id, user_id)
);

CREATE TABLE IF NOT EXISTS public.content_entitlements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  entitlement_type text NOT NULL CHECK (entitlement_type IN ('course', 'pattern', 'subscription_tier')),
  target_id uuid NOT NULL,
  source_channel text NOT NULL CHECK (source_channel IN ('free', 'apple_iap', 'google_play_billing', 'web_gateway', 'admin_grant')),
  external_transaction_id text,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'expired', 'revoked', 'refunded')),
  granted_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz,
  UNIQUE (user_id, entitlement_type, target_id)
);
-- <<< END MIGRATION: 0006_content_academy.sql

-- >>> BEGIN MIGRATION: 0007_local_institutional.sql
-- ============================================================================
-- Migration 0007: Local Stores, Custom Tailoring & Institutional B2B Domain
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.local_stores (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL UNIQUE REFERENCES public.organizations(id) ON DELETE RESTRICT,
  store_name text NOT NULL,
  description text,
  address_line1 text NOT NULL,
  locality text NOT NULL,
  city text NOT NULL,
  state text NOT NULL,
  pin_code char(6) NOT NULL CHECK (pin_code ~ '^[1-9][0-9]{5}$'),
  latitude numeric(9, 6),
  longitude numeric(9, 6),
  supports_click_and_collect boolean NOT NULL DEFAULT true,
  supports_local_delivery boolean NOT NULL DEFAULT false,
  verification_status text NOT NULL DEFAULT 'draft' CHECK (verification_status IN ('draft', 'submitted', 'under_review', 'approved', 'rejected', 'suspended', 'reverification_required')),
  is_active boolean NOT NULL DEFAULT false,
  rating_avg numeric(3, 2) NOT NULL DEFAULT 0.00,
  rating_count integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_local_stores_city_pin ON public.local_stores(city, pin_code) WHERE is_active = true AND verification_status = 'approved';

CREATE TRIGGER trg_local_stores_updated_at
  BEFORE UPDATE ON public.local_stores
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.store_operating_hours (
  store_id uuid NOT NULL REFERENCES public.local_stores(id) ON DELETE CASCADE,
  day_of_week smallint NOT NULL CHECK (day_of_week BETWEEN 0 AND 6),
  opens_at time,
  closes_at time,
  is_closed boolean NOT NULL DEFAULT false,
  PRIMARY KEY (store_id, day_of_week)
);

CREATE TABLE IF NOT EXISTS public.store_service_areas (
  store_id uuid NOT NULL REFERENCES public.local_stores(id) ON DELETE CASCADE,
  pin_code char(6) NOT NULL CHECK (pin_code ~ '^[1-9][0-9]{5}$'),
  delivery_fee_minor bigint NOT NULL DEFAULT 0 CHECK (delivery_fee_minor >= 0),
  min_order_minor bigint NOT NULL DEFAULT 0 CHECK (min_order_minor >= 0),
  PRIMARY KEY (store_id, pin_code)
);

CREATE TABLE IF NOT EXISTS public.tailor_portfolios (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tailor_business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE CASCADE,
  garment_type_id uuid REFERENCES public.garment_types(id) ON DELETE SET NULL,
  title text NOT NULL,
  description text,
  starting_price_minor bigint NOT NULL CHECK (starting_price_minor >= 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  turnaround_days integer NOT NULL DEFAULT 7 CHECK (turnaround_days > 0),
  media_urls jsonb NOT NULL DEFAULT '[]'::jsonb,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.tailoring_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  request_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-REQ'),
  customer_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  tailor_business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE RESTRICT,
  garment_type_id uuid NOT NULL REFERENCES public.garment_types(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'requested' CHECK (status IN ('requested', 'consultation_scheduled', 'quoted', 'accepted', 'declined', 'converted_to_order', 'cancelled')),
  notes text NOT NULL,
  reference_media_paths jsonb NOT NULL DEFAULT '[]'::jsonb,
  pickup_requested boolean NOT NULL DEFAULT false,
  service_address_snapshot jsonb,
  quoted_amount_minor bigint CHECK (quoted_amount_minor IS NULL OR quoted_amount_minor >= 0),
  converted_tailoring_order_id uuid REFERENCES public.tailoring_orders(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_tailoring_requests_updated_at
  BEFORE UPDATE ON public.tailoring_requests
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.institutional_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  rfq_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-RFQ'),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  institution_type text NOT NULL CHECK (institution_type IN ('school', 'college', 'hospital', 'hotel', 'corporate', 'uniform_supplier')),
  title text NOT NULL,
  requirements_summary text NOT NULL,
  size_breakdown jsonb NOT NULL,
  total_quantity integer NOT NULL CHECK (total_quantity > 0),
  delivery_pin_code char(6) NOT NULL CHECK (delivery_pin_code ~ '^[1-9][0-9]{5}$'),
  target_delivery_date date NOT NULL,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('draft', 'open', 'shortlisted', 'awarded', 'in_fulfillment', 'completed', 'cancelled')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_institutional_requests_updated_at
  BEFORE UPDATE ON public.institutional_requests
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.institutional_quotes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  rfq_id uuid NOT NULL REFERENCES public.institutional_requests(id) ON DELETE CASCADE,
  bidder_organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  submitted_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'submitted' CHECK (status IN ('draft', 'submitted', 'negotiating', 'accepted', 'rejected', 'withdrawn')),
  currency char(3) NOT NULL DEFAULT 'INR',
  subtotal_minor bigint NOT NULL CHECK (subtotal_minor >= 0),
  tax_minor bigint NOT NULL DEFAULT 0 CHECK (tax_minor >= 0),
  total_minor bigint NOT NULL CHECK (total_minor >= 0),
  delivery_milestones jsonb NOT NULL DEFAULT '[]'::jsonb,
  negotiation_notes text,
  valid_until date NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (rfq_id, bidder_organization_id)
);

CREATE TRIGGER trg_institutional_quotes_updated_at
  BEFORE UPDATE ON public.institutional_quotes
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.institutional_quote_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  quote_id uuid NOT NULL REFERENCES public.institutional_quotes(id) ON DELETE CASCADE,
  item_name text NOT NULL,
  quantity integer NOT NULL CHECK (quantity > 0),
  unit_price_minor bigint NOT NULL CHECK (unit_price_minor >= 0),
  tax_rate_bps integer NOT NULL DEFAULT 500 CHECK (tax_rate_bps >= 0),
  line_total_minor bigint NOT NULL CHECK (line_total_minor >= 0)
);
-- <<< END MIGRATION: 0007_local_institutional.sql

-- >>> BEGIN MIGRATION: 0008_finance_ops.sql
-- ============================================================================
-- Migration 0008: Finance, Commissions, Communications, Ops & Durable Jobs
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Finance & Ledger Domain
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.payments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-PAY'),
  payer_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  source_domain text NOT NULL CHECK (source_domain IN ('product_order', 'service_booking', 'service_quote', 'tailoring_order', 'subscription', 'institutional_order')),
  source_id uuid NOT NULL,
  provider text NOT NULL CHECK (provider IN ('razorpay', 'cash_on_delivery', 'tailor_cash', 'apple_iap', 'google_play_billing')),
  provider_order_id text,
  provider_payment_id text,
  currency char(3) NOT NULL DEFAULT 'INR',
  amount_minor bigint NOT NULL CHECK (amount_minor > 0),
  refunded_minor bigint NOT NULL DEFAULT 0 CHECK (refunded_minor >= 0 AND refunded_minor <= amount_minor),
  status text NOT NULL DEFAULT 'created' CHECK (status IN ('created', 'pending', 'authorized', 'captured', 'failed', 'cancelled', 'partially_refunded', 'refunded', 'reconciled')),
  idempotency_key text,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  captured_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_payments_source ON public.payments(source_domain, source_id);
CREATE INDEX IF NOT EXISTS idx_payments_provider_ids ON public.payments(provider, provider_order_id, provider_payment_id);

CREATE TRIGGER trg_payments_updated_at
  BEFORE UPDATE ON public.payments
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.payment_attempts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_id uuid NOT NULL REFERENCES public.payments(id) ON DELETE CASCADE,
  attempt_number integer NOT NULL CHECK (attempt_number >= 1),
  provider_reference text,
  status text NOT NULL CHECK (status IN ('initiated', 'authorized', 'captured', 'failed')),
  failure_code text,
  failure_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (payment_id, attempt_number)
);

CREATE TABLE IF NOT EXISTS public.refunds (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  refund_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-RFD'),
  payment_id uuid NOT NULL REFERENCES public.payments(id) ON DELETE RESTRICT,
  initiated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  provider_refund_id text,
  amount_minor bigint NOT NULL CHECK (amount_minor > 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  reason text NOT NULL,
  status text NOT NULL DEFAULT 'initiated' CHECK (status IN ('initiated', 'processing', 'processed', 'failed')),
  processed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_refunds_updated_at
  BEFORE UPDATE ON public.refunds
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Immutable double-entry-style ledger
CREATE TABLE IF NOT EXISTS public.financial_ledger_entries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  entry_group_id uuid NOT NULL,
  account_type text NOT NULL CHECK (account_type IN ('customer_receivable', 'escrow_holding', 'vendor_payable', 'technician_payable', 'creator_payable', 'platform_commission', 'tax_payable', 'gateway_fee', 'refund_clearing')),
  owner_organization_id uuid REFERENCES public.organizations(id) ON DELETE RESTRICT,
  owner_user_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  direction text NOT NULL CHECK (direction IN ('debit', 'credit')),
  amount_minor bigint NOT NULL CHECK (amount_minor > 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  reference_type text NOT NULL,
  reference_id uuid NOT NULL,
  description text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_ledger_reference ON public.financial_ledger_entries(reference_type, reference_id);
CREATE INDEX IF NOT EXISTS idx_ledger_org ON public.financial_ledger_entries(owner_organization_id, created_at DESC) WHERE owner_organization_id IS NOT NULL;

CREATE TRIGGER trg_ledger_immutable
  BEFORE UPDATE OR DELETE ON public.financial_ledger_entries
  FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();

CREATE TABLE IF NOT EXISTS public.commission_rules (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  domain text NOT NULL CHECK (domain IN ('marketplace', 'service', 'academy', 'pattern', 'institutional')),
  category_id uuid REFERENCES public.categories(id) ON DELETE CASCADE,
  rate_bps integer NOT NULL CHECK (rate_bps >= 0 AND rate_bps <= 5000),
  flat_fee_minor bigint NOT NULL DEFAULT 0 CHECK (flat_fee_minor >= 0),
  effective_from timestamptz NOT NULL DEFAULT now(),
  effective_until timestamptz,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.commissions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  rule_id uuid REFERENCES public.commission_rules(id) ON DELETE SET NULL,
  source_type text NOT NULL CHECK (source_type IN ('vendor_order', 'service_booking', 'course_sale', 'pattern_sale')),
  source_id uuid NOT NULL,
  gross_amount_minor bigint NOT NULL CHECK (gross_amount_minor >= 0),
  commission_minor bigint NOT NULL CHECK (commission_minor >= 0),
  tax_on_commission_minor bigint NOT NULL DEFAULT 0 CHECK (tax_on_commission_minor >= 0),
  net_partner_minor bigint NOT NULL CHECK (net_partner_minor >= 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (source_type, source_id)
);

CREATE TABLE IF NOT EXISTS public.settlements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  settlement_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-STL'),
  partner_type text NOT NULL CHECK (partner_type IN ('vendor', 'technician', 'creator', 'tailor_business')),
  partner_organization_id uuid REFERENCES public.organizations(id) ON DELETE RESTRICT,
  partner_user_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  currency char(3) NOT NULL DEFAULT 'INR',
  gross_minor bigint NOT NULL CHECK (gross_minor >= 0),
  deductions_minor bigint NOT NULL DEFAULT 0 CHECK (deductions_minor >= 0),
  net_payout_minor bigint NOT NULL CHECK (net_payout_minor >= 0),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'processing', 'settled', 'failed', 'on_hold')),
  provider_payout_id text,
  utr_number text,
  settled_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_settlements_updated_at
  BEFORE UPDATE ON public.settlements
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.settlement_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  settlement_id uuid NOT NULL REFERENCES public.settlements(id) ON DELETE CASCADE,
  commission_id uuid NOT NULL REFERENCES public.commissions(id) ON DELETE RESTRICT,
  amount_minor bigint NOT NULL CHECK (amount_minor >= 0),
  UNIQUE (settlement_id, commission_id)
);

CREATE TABLE IF NOT EXISTS public.subscription_plans (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE,
  name text NOT NULL,
  target_persona text NOT NULL CHECK (target_persona IN ('tailor_studio', 'cad_pro', 'academy_all_access')),
  billing_interval text NOT NULL CHECK (billing_interval IN ('monthly', 'yearly')),
  price_minor bigint NOT NULL CHECK (price_minor >= 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  store_product_id_ios text,
  store_product_id_android text,
  features jsonb NOT NULL DEFAULT '[]'::jsonb,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.subscriptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE CASCADE,
  plan_id uuid NOT NULL REFERENCES public.subscription_plans(id) ON DELETE RESTRICT,
  billing_channel text NOT NULL CHECK (billing_channel IN ('apple_iap', 'google_play_billing', 'web_gateway', 'admin_grant')),
  external_subscription_id text,
  status text NOT NULL CHECK (status IN ('trialing', 'active', 'past_due', 'cancelled', 'expired')),
  current_period_start timestamptz NOT NULL,
  current_period_end timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_subscriptions_updated_at
  BEFORE UPDATE ON public.subscriptions
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.payment_webhook_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  provider text NOT NULL,
  provider_event_id text NOT NULL,
  event_type text NOT NULL,
  signature_verified boolean NOT NULL DEFAULT false,
  payload jsonb NOT NULL,
  processing_status text NOT NULL DEFAULT 'received' CHECK (processing_status IN ('received', 'processed', 'ignored', 'failed')),
  error_message text,
  received_at timestamptz NOT NULL DEFAULT now(),
  processed_at timestamptz,
  UNIQUE (provider, provider_event_id)
);

CREATE TABLE IF NOT EXISTS public.payment_reconciliation_records (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reconciliation_date date NOT NULL,
  provider text NOT NULL,
  payment_id uuid REFERENCES public.payments(id) ON DELETE SET NULL,
  provider_settlement_ref text,
  expected_minor bigint NOT NULL,
  reported_minor bigint NOT NULL,
  discrepancy_minor bigint GENERATED ALWAYS AS (reported_minor - expected_minor) STORED,
  status text NOT NULL DEFAULT 'matched' CHECK (status IN ('matched', 'discrepancy', 'resolved')),
  notes text,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- Communications, Support, Disputes, Audit, Analytics & Durable Jobs
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  category text NOT NULL CHECK (category IN ('order', 'booking', 'quote', 'studio', 'payment', 'partner', 'support', 'academy', 'system')),
  title text NOT NULL,
  body text NOT NULL,
  deep_link text,
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  read_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_notifications_user_unread ON public.notifications(user_id, created_at DESC) WHERE read_at IS NULL;

CREATE TABLE IF NOT EXISTS public.notification_preferences (
  user_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  push_enabled boolean NOT NULL DEFAULT true,
  email_enabled boolean NOT NULL DEFAULT true,
  whatsapp_enabled boolean NOT NULL DEFAULT true,
  order_updates boolean NOT NULL DEFAULT true,
  booking_updates boolean NOT NULL DEFAULT true,
  studio_reminders boolean NOT NULL DEFAULT true,
  promotions boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_notification_preferences_updated_at
  BEFORE UPDATE ON public.notification_preferences
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.conversations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  context_type text NOT NULL CHECK (context_type IN ('service_booking', 'tailoring_request', 'tailoring_order', 'order_support', 'institutional_rfq')),
  context_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'archived', 'closed')),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (context_type, context_id)
);

CREATE TABLE IF NOT EXISTS public.conversation_participants (
  conversation_id uuid NOT NULL REFERENCES public.conversations(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  participant_role text NOT NULL,
  last_read_at timestamptz,
  PRIMARY KEY (conversation_id, user_id)
);

CREATE TABLE IF NOT EXISTS public.messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id uuid NOT NULL REFERENCES public.conversations(id) ON DELETE CASCADE,
  sender_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  message_type text NOT NULL DEFAULT 'text' CHECK (message_type IN ('text', 'image', 'quote_card', 'system')),
  body text,
  attachment_path text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_messages_conversation ON public.messages(conversation_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.support_tickets (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  ticket_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-TKT'),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  category text NOT NULL,
  subject text NOT NULL,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'assigned', 'waiting_customer', 'resolved', 'closed')),
  priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low', 'normal', 'high', 'urgent')),
  related_entity_type text,
  related_entity_id uuid,
  assigned_to uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_support_tickets_updated_at
  BEFORE UPDATE ON public.support_tickets
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.ticket_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  ticket_id uuid NOT NULL REFERENCES public.support_tickets(id) ON DELETE CASCADE,
  sender_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  body text NOT NULL,
  is_internal_note boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.disputes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  dispute_number text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-DSP'),
  opened_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  entity_type text NOT NULL CHECK (entity_type IN ('order', 'vendor_order', 'service_booking', 'tailoring_order')),
  entity_id uuid NOT NULL,
  reason_code text NOT NULL,
  description text NOT NULL,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'investigating', 'resolved_refund', 'resolved_no_refund', 'closed')),
  resolution_notes text,
  resolved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  resolved_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_disputes_updated_at
  BEFORE UPDATE ON public.disputes
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Immutable Audit Log
CREATE TABLE IF NOT EXISTS public.audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_user_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  actor_role text,
  action text NOT NULL,
  entity_type text NOT NULL,
  entity_id uuid,
  request_id text,
  ip_address inet,
  before_state jsonb,
  after_state jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_audit_logs_entity ON public.audit_logs(entity_type, entity_id, created_at DESC);

CREATE TRIGGER trg_audit_logs_immutable
  BEFORE UPDATE OR DELETE ON public.audit_logs
  FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();

CREATE TABLE IF NOT EXISTS public.activity_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE SET NULL,
  event_name text NOT NULL,
  entity_type text,
  entity_id uuid,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.analytics_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id text NOT NULL,
  user_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  event_name text NOT NULL,
  platform text NOT NULL CHECK (platform IN ('android', 'ios', 'web', 'api')),
  properties jsonb NOT NULL DEFAULT '{}'::jsonb,
  occurred_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_analytics_events_name_time ON public.analytics_events(event_name, occurred_at DESC);

CREATE TABLE IF NOT EXISTS public.feature_flags (
  key text PRIMARY KEY,
  description text NOT NULL,
  is_enabled boolean NOT NULL DEFAULT false,
  rollout_percentage smallint NOT NULL DEFAULT 0 CHECK (rollout_percentage BETWEEN 0 AND 100),
  rules jsonb NOT NULL DEFAULT '{}'::jsonb,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_feature_flags_updated_at
  BEFORE UPDATE ON public.feature_flags
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.banners (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  placement text NOT NULL CHECK (placement IN ('home_hero', 'shop_top', 'services_top', 'studio_notice')),
  title text NOT NULL,
  subtitle text,
  cta_label text,
  deep_link text,
  image_url text NOT NULL,
  sort_order integer NOT NULL DEFAULT 0,
  starts_at timestamptz,
  ends_at timestamptz,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.application_settings (
  key text PRIMARY KEY,
  value jsonb NOT NULL,
  description text NOT NULL,
  is_public boolean NOT NULL DEFAULT false,
  updated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_application_settings_updated_at
  BEFORE UPDATE ON public.application_settings
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.idempotency_keys (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_id uuid NOT NULL,
  scope text NOT NULL,
  idempotency_key text NOT NULL,
  request_hash text NOT NULL,
  response_status integer,
  response_body jsonb,
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (actor_id, scope, idempotency_key)
);

CREATE TABLE IF NOT EXISTS public.outbox_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  aggregate_type text NOT NULL,
  aggregate_id uuid NOT NULL,
  event_type text NOT NULL,
  payload jsonb NOT NULL,
  published_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_outbox_events_unpublished ON public.outbox_events(created_at ASC) WHERE published_at IS NULL;

CREATE TABLE IF NOT EXISTS public.background_jobs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  job_type text NOT NULL,
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  status text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'running', 'completed', 'retry', 'dead_letter')),
  priority smallint NOT NULL DEFAULT 50,
  attempts integer NOT NULL DEFAULT 0,
  max_attempts integer NOT NULL DEFAULT 5,
  run_after timestamptz NOT NULL DEFAULT now(),
  locked_at timestamptz,
  locked_by text,
  last_error text,
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_background_jobs_poll
  ON public.background_jobs(run_after ASC, priority DESC)
  WHERE status IN ('queued', 'retry');

CREATE TRIGGER trg_background_jobs_updated_at
  BEFORE UPDATE ON public.background_jobs
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
-- <<< END MIGRATION: 0008_finance_ops.sql

-- >>> BEGIN MIGRATION: 0009_security_rls_functions.sql
-- ============================================================================
-- Migration 0009: Security Functions, Atomic Stock Reservation, RLS & Storage
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Safe Authorization Helpers (SECURITY DEFINER with pinned search_path)
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.app_current_user_id()
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  session_uid text;
BEGIN
  session_uid := NULLIF(current_setting('app.current_user_id', true), '');
  IF session_uid IS NOT NULL THEN
    RETURN session_uid::uuid;
  END IF;
  RETURN auth.uid();
EXCEPTION
  WHEN OTHERS THEN
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.app_has_role(p_user_id uuid, p_role_code text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT CASE
    WHEN current_user IN ('anon', 'authenticated') AND p_user_id IS DISTINCT FROM public.app_current_user_id() THEN false
    ELSE EXISTS (
      SELECT 1
      FROM public.user_roles ur
      JOIN public.roles r ON r.id = ur.role_id
      WHERE ur.user_id = p_user_id
        AND ur.organization_id IS NULL
        AND ur.is_active = true
        AND r.code = p_role_code
    )
  END;
$$;

CREATE OR REPLACE FUNCTION public.app_is_org_member(p_user_id uuid, p_org_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT CASE
    WHEN current_user IN ('anon', 'authenticated') AND p_user_id IS DISTINCT FROM public.app_current_user_id() THEN false
    ELSE EXISTS (
      SELECT 1
      FROM public.organization_members om
      WHERE om.user_id = p_user_id
        AND om.organization_id = p_org_id
        AND om.status = 'active'
    )
  END;
$$;

-- ----------------------------------------------------------------------------
-- Atomic Transactional Inventory Reservation
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.reserve_inventory_stock(
  p_offer_id uuid,
  p_order_id uuid,
  p_qty integer,
  p_ttl_minutes integer DEFAULT 15
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_inventory_id uuid;
  v_available integer;
  v_reserved integer;
  v_reservation_id uuid;
BEGIN
  IF current_user IN ('anon', 'authenticated') THEN
    RAISE EXCEPTION 'Direct inventory reservation invocation is prohibited' USING ERRCODE = '42501';
  END IF;

  IF p_qty IS NULL OR p_qty <= 0 THEN
    RAISE EXCEPTION 'Reservation quantity must be positive' USING ERRCODE = '22023';
  END IF;

  SELECT id, available_qty, reserved_qty
  INTO v_inventory_id, v_available, v_reserved
  FROM public.inventories
  WHERE offer_id = p_offer_id
  FOR UPDATE;

  IF v_inventory_id IS NULL THEN
    RAISE EXCEPTION 'Inventory record not found for offer %', p_offer_id USING ERRCODE = 'P0002';
  END IF;

  IF (v_available - v_reserved) < p_qty THEN
    RAISE EXCEPTION 'Insufficient stock for offer % (requested %, free %)', p_offer_id, p_qty, (v_available - v_reserved)
      USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.inventories
  SET reserved_qty = reserved_qty + p_qty
  WHERE id = v_inventory_id;

  INSERT INTO public.inventory_reservations (inventory_id, order_id, quantity, status, expires_at)
  VALUES (v_inventory_id, p_order_id, p_qty, 'active', now() + make_interval(mins => p_ttl_minutes))
  RETURNING id INTO v_reservation_id;

  INSERT INTO public.inventory_movements (inventory_id, movement_type, delta_qty, reference_type, reference_id, notes)
  VALUES (v_inventory_id, 'reserve', -p_qty, 'order', p_order_id, 'Transactional checkout stock reservation');

  RETURN v_reservation_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.release_expired_inventory_reservations()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_rec RECORD;
  v_count integer := 0;
BEGIN
  FOR v_rec IN
    SELECT id, inventory_id, order_id, quantity
    FROM public.inventory_reservations
    WHERE status = 'active' AND expires_at < now()
    FOR UPDATE SKIP LOCKED
  LOOP
    UPDATE public.inventories
    SET reserved_qty = GREATEST(0, reserved_qty - v_rec.quantity)
    WHERE id = v_rec.inventory_id;

    UPDATE public.inventory_reservations
    SET status = 'expired'
    WHERE id = v_rec.id;

    INSERT INTO public.inventory_movements (inventory_id, movement_type, delta_qty, reference_type, reference_id, notes)
    VALUES (v_rec.inventory_id, 'release', v_rec.quantity, 'order', v_rec.order_id, 'Expired reservation swept');

    v_count := v_count + 1;
  END LOOP;

  RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION public.app_current_user_id() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.app_has_role(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.app_is_org_member(uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.reserve_inventory_stock(uuid, uuid, integer, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.release_expired_inventory_reservations() FROM PUBLIC;

-- ----------------------------------------------------------------------------
-- Enable Row Level Security on ALL Application Tables
-- ----------------------------------------------------------------------------

DO $$
DECLARE
  tbl RECORD;
BEGIN
  FOR tbl IN
    SELECT tablename
    FROM pg_tables
    WHERE schemaname = 'public'
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', tbl.tablename);
  END LOOP;
END $$;

-- ----------------------------------------------------------------------------
-- Least-Privilege Grants Against Direct Supabase Data API Bypass
-- ----------------------------------------------------------------------------

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon;
    GRANT SELECT ON
      public.categories,
      public.brands,
      public.products,
      public.product_variants,
      public.product_attributes,
      public.product_attribute_values,
      public.product_media,
      public.vendor_offers,
      public.price_tiers,
      public.service_categories,
      public.services,
      public.service_price_rules,
      public.garment_types,
      public.pattern_templates,
      public.pattern_template_versions,
      public.pattern_parameters,
      public.banners
    TO anon;
  END IF;

  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    REVOKE ALL ON ALL TABLES IN SCHEMA public FROM authenticated;
    GRANT SELECT ON
      public.profiles,
      public.addresses,
      public.categories,
      public.brands,
      public.products,
      public.product_variants,
      public.product_attributes,
      public.product_attribute_values,
      public.product_media,
      public.vendor_offers,
      public.price_tiers,
      public.orders,
      public.vendor_orders,
      public.order_items,
      public.service_categories,
      public.services,
      public.service_price_rules,
      public.service_bookings,
      public.garment_types,
      public.pattern_templates,
      public.pattern_template_versions,
      public.pattern_parameters,
      public.notifications,
      public.conversations,
      public.conversation_participants,
      public.messages,
      public.banners
    TO authenticated;

    GRANT EXECUTE ON FUNCTION public.app_current_user_id() TO authenticated;
    GRANT EXECUTE ON FUNCTION public.app_has_role(uuid, text) TO authenticated;
    GRANT EXECUTE ON FUNCTION public.app_is_org_member(uuid, uuid) TO authenticated;
  END IF;
END $$;

-- ----------------------------------------------------------------------------
-- Core RLS Policies
-- ----------------------------------------------------------------------------

-- Public catalog / service read-only policies (parents must also be approved & active)
CREATE POLICY categories_public_read ON public.categories FOR SELECT USING (is_active = true);
CREATE POLICY brands_public_read ON public.brands FOR SELECT USING (is_active = true);
CREATE POLICY products_public_read ON public.products FOR SELECT USING (moderation_status = 'approved' AND deleted_at IS NULL);
CREATE POLICY variants_public_read ON public.product_variants FOR SELECT USING (
  is_active = true
  AND EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.id = product_variants.product_id
      AND p.moderation_status = 'approved'
      AND p.deleted_at IS NULL
  )
);
CREATE POLICY product_media_public_read ON public.product_media FOR SELECT USING (
  EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.id = product_media.product_id
      AND p.moderation_status = 'approved'
      AND p.deleted_at IS NULL
  )
);
CREATE POLICY vendor_offers_public_read ON public.vendor_offers FOR SELECT USING (
  status = 'active'
  AND EXISTS (
    SELECT 1 FROM public.vendors v
    WHERE v.id = vendor_offers.vendor_id
      AND v.is_active = true
      AND v.verification_status = 'approved'
  )
);
CREATE POLICY price_tiers_public_read ON public.price_tiers FOR SELECT USING (
  EXISTS (
    SELECT 1
    FROM public.vendor_offers vo
    JOIN public.vendors v ON v.id = vo.vendor_id
    WHERE vo.id = price_tiers.offer_id
      AND vo.status = 'active'
      AND v.is_active = true
      AND v.verification_status = 'approved'
  )
);
CREATE POLICY service_categories_public_read ON public.service_categories FOR SELECT USING (is_active = true);
CREATE POLICY services_public_read ON public.services FOR SELECT USING (is_active = true);
CREATE POLICY service_price_rules_public_read ON public.service_price_rules FOR SELECT USING (is_active = true);
CREATE POLICY garment_types_public_read ON public.garment_types FOR SELECT USING (is_active = true);
CREATE POLICY pattern_templates_public_read ON public.pattern_templates FOR SELECT USING (is_active = true);
CREATE POLICY pattern_template_versions_public_read ON public.pattern_template_versions FOR SELECT USING (true);
CREATE POLICY pattern_parameters_public_read ON public.pattern_parameters FOR SELECT USING (true);
CREATE POLICY banners_public_read ON public.banners FOR SELECT USING (is_active = true);

-- User-scoped read policies
CREATE POLICY profiles_self_read ON public.profiles
  FOR SELECT USING (
    id = public.app_current_user_id()
    OR public.app_has_role(public.app_current_user_id(), 'admin')
    OR public.app_has_role(public.app_current_user_id(), 'super_admin')
  );

CREATE POLICY addresses_owner_read ON public.addresses
  FOR SELECT USING (
    user_id = public.app_current_user_id()
    OR (organization_id IS NOT NULL AND public.app_is_org_member(public.app_current_user_id(), organization_id))
  );

CREATE POLICY orders_owner_read ON public.orders
  FOR SELECT USING (
    user_id = public.app_current_user_id()
    OR public.app_has_role(public.app_current_user_id(), 'admin')
    OR public.app_has_role(public.app_current_user_id(), 'super_admin')
  );

CREATE POLICY vendor_orders_participant_read ON public.vendor_orders
  FOR SELECT USING (
    EXISTS (SELECT 1 FROM public.orders o WHERE o.id = vendor_orders.order_id AND o.user_id = public.app_current_user_id())
    OR EXISTS (SELECT 1 FROM public.vendors v WHERE v.id = vendor_orders.vendor_id AND public.app_is_org_member(public.app_current_user_id(), v.organization_id))
    OR public.app_has_role(public.app_current_user_id(), 'admin')
    OR public.app_has_role(public.app_current_user_id(), 'super_admin')
  );

CREATE POLICY service_bookings_participant_read ON public.service_bookings
  FOR SELECT USING (
    customer_id = public.app_current_user_id()
    OR EXISTS (
      SELECT 1 FROM public.booking_assignments ba
      JOIN public.technicians t ON t.id = ba.technician_id
      WHERE ba.booking_id = service_bookings.id AND t.user_id = public.app_current_user_id()
    )
    OR public.app_has_role(public.app_current_user_id(), 'admin')
    OR public.app_has_role(public.app_current_user_id(), 'super_admin')
  );

CREATE POLICY tailor_customers_org_isolation ON public.tailor_customers
  FOR ALL USING (
    EXISTS (
      SELECT 1 FROM public.tailor_businesses tb
      WHERE tb.id = tailor_customers.tailor_business_id
        AND public.app_is_org_member(public.app_current_user_id(), tb.organization_id)
    )
  );

CREATE POLICY tailoring_orders_org_isolation ON public.tailoring_orders
  FOR ALL USING (
    EXISTS (
      SELECT 1 FROM public.tailor_businesses tb
      WHERE tb.id = tailoring_orders.tailor_business_id
        AND public.app_is_org_member(public.app_current_user_id(), tb.organization_id)
    )
  );

CREATE POLICY customer_measurements_org_isolation ON public.customer_measurements
  FOR ALL USING (
    EXISTS (
      SELECT 1 FROM public.tailor_businesses tb
      WHERE tb.id = customer_measurements.tailor_business_id
        AND public.app_is_org_member(public.app_current_user_id(), tb.organization_id)
    )
  );

CREATE POLICY cad_projects_owner_or_org ON public.cad_projects
  FOR ALL USING (
    owner_user_id = public.app_current_user_id()
    OR (
      tailor_business_id IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.tailor_businesses tb
        WHERE tb.id = cad_projects.tailor_business_id
          AND public.app_is_org_member(public.app_current_user_id(), tb.organization_id)
      )
    )
  );

CREATE POLICY notifications_self_read ON public.notifications
  FOR SELECT USING (user_id = public.app_current_user_id());

CREATE POLICY conversations_participant_read ON public.conversations
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM public.conversation_participants cp
      WHERE cp.conversation_id = conversations.id
        AND cp.user_id = public.app_current_user_id()
    )
  );

CREATE POLICY messages_participant_read ON public.messages
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM public.conversation_participants cp
      WHERE cp.conversation_id = messages.conversation_id
        AND cp.user_id = public.app_current_user_id()
    )
  );

-- ----------------------------------------------------------------------------
-- Supabase Storage Buckets & Policies (Guarded for Non-Supabase PG Environments)
-- ----------------------------------------------------------------------------

DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'storage' AND table_name = 'buckets'
  ) THEN
    INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    VALUES
      ('public-product-media', 'public-product-media', true, 10485760, ARRAY['image/jpeg', 'image/png', 'image/webp']),
      ('public-store-media', 'public-store-media', true, 10485760, ARRAY['image/jpeg', 'image/png', 'image/webp']),
      ('public-profile-media', 'public-profile-media', true, 5242880, ARRAY['image/jpeg', 'image/png', 'image/webp']),
      ('published-videos', 'published-videos', true, 262144000, ARRAY['video/mp4', 'video/quicktime', 'application/x-mpegURL']),
      ('video-thumbnails', 'video-thumbnails', true, 2097152, ARRAY['image/jpeg', 'image/webp']),
      ('private-customer-attachments', 'private-customer-attachments', false, 15728640, ARRAY['image/jpeg', 'image/png', 'image/webp', 'application/pdf']),
      ('repair-attachments', 'repair-attachments', false, 26214400, ARRAY['image/jpeg', 'image/png', 'image/webp', 'video/mp4']),
      ('cad-exports', 'cad-exports', false, 26214400, ARRAY['application/pdf', 'image/svg+xml', 'application/dxf']),
      ('invoices', 'invoices', false, 5242880, ARRAY['application/pdf']),
      ('verification-documents', 'verification-documents', false, 10485760, ARRAY['image/jpeg', 'image/png', 'application/pdf']),
      ('course-assets', 'course-assets', false, 262144000, ARRAY['video/mp4', 'application/pdf', 'image/jpeg', 'image/png']),
      ('purchased-patterns', 'purchased-patterns', false, 26214400, ARRAY['application/pdf', 'image/svg+xml', 'application/zip'])
    ON CONFLICT (id) DO NOTHING;
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'storage' AND table_name = 'objects'
  ) THEN
    -- Managed Supabase enables RLS on this table and reserves ALTER TABLE for its owner.
    -- Enable it only for environments that created Storage without RLS.
    IF EXISTS (
      SELECT 1 FROM pg_catalog.pg_class
      WHERE oid = 'storage.objects'::regclass AND NOT relrowsecurity
    ) THEN
      EXECUTE 'ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;';
    END IF;
    EXECUTE 'DROP POLICY IF EXISTS tp_public_buckets_read ON storage.objects;';
    EXECUTE $pol$
      CREATE POLICY tp_public_buckets_read ON storage.objects
        FOR SELECT
        USING (bucket_id IN ('public-product-media', 'public-store-media', 'public-profile-media', 'published-videos', 'video-thumbnails'));
    $pol$;

    -- Private buckets deny anonymous & cross-user direct storage access; Express issues signed URLs and only matching user folder prefix can read if permitted
    EXECUTE 'DROP POLICY IF EXISTS tp_private_owner_folder_read ON storage.objects;';
    EXECUTE $pol$
      CREATE POLICY tp_private_owner_folder_read ON storage.objects
        FOR SELECT TO authenticated
        USING (
          bucket_id IN ('private-customer-attachments', 'repair-attachments', 'cad-exports', 'invoices', 'verification-documents', 'purchased-patterns')
          AND split_part(name, '/', 1) = public.app_current_user_id()::text
        );
    $pol$;
  END IF;
END $$;
-- <<< END MIGRATION: 0009_security_rls_functions.sql

-- >>> BEGIN MIGRATION: 0010_identity_lifecycle.sql
-- Phase 02 identity catalog and authorization. No development seed is required.
INSERT INTO public.roles (code,name,description,scope) VALUES
 ('customer','Customer','Personal account','global'),
 ('tailor_owner','Tailor','Approved tailoring business owner','organization'),
 ('boutique_owner','Boutique owner','Approved boutique owner','organization'),
 ('vendor_owner','Vendor','Approved supplier owner','organization'),
 ('technician','Technician','Approved machine service professional','global'),
 ('creator','Creator','Approved educational creator','global'),
 ('trainer','Trainer','Approved trainer','global'),
 ('organization_staff','Organization staff','Organization member','organization'),
 ('support_agent','Support agent','Customer support','platform_ops'),
 ('content_moderator','Content moderator','Content review','platform_ops'),
 ('finance_operator','Finance operator','Financial operations','platform_ops'),
 ('marketplace_ops','Operations manager','Marketplace operations','platform_ops'),
 ('admin','Administrator','Identity administration','platform_ops'),
 ('super_admin','Super administrator','Platform administration','platform_ops')
ON CONFLICT (code) DO NOTHING;

WITH grants(role, permission) AS (VALUES
 ('customer','profile.read'),('customer','profile.update'),('customer','organization.create'),
 ('customer','catalog.read'),('customer','orders.create'),('customer','orders.read.own'),
 ('customer','bookings.create'),('customer','bookings.quote.respond'),
 ('tailor_owner','studio.manage'),('boutique_owner','studio.manage'),
 ('tailor_owner','cad.projects.write'),('boutique_owner','cad.projects.write'),
 ('vendor_owner','catalog.publish'),('vendor_owner','orders.manage'),('technician','bookings.accept'),
 ('creator','content.publish'),('trainer','content.publish'),('finance_operator','finance.view'),
 ('content_moderator','content.moderate'),('support_agent','support.manage'),
 ('marketplace_ops','admin.access'),('marketplace_ops','partners.approve'),
 ('admin','admin.access'),('admin','partners.approve'),('admin','users.read'),('admin','users.suspend'),
 ('admin','organizations.suspend'),('admin','privacy.process'),('admin','finance.view'),
 ('super_admin','admin.access'),('super_admin','partners.approve'),('super_admin','users.read'),
 ('super_admin','users.suspend'),('super_admin','organizations.suspend'),('super_admin','privacy.process'),
 ('super_admin','finance.view')
), inserted AS (
 INSERT INTO public.permissions(code,domain,description)
 SELECT DISTINCT permission,split_part(permission,'.',1),permission FROM grants
 ON CONFLICT (code) DO NOTHING RETURNING id,code
)
INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id FROM grants g JOIN public.roles r ON r.code=g.role
JOIN (SELECT id,code FROM public.permissions UNION ALL SELECT id,code FROM inserted) p ON p.code=g.permission
ON CONFLICT DO NOTHING;

ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS avatar_path text;
ALTER TABLE public.user_preferences ADD COLUMN IF NOT EXISTS currency text NOT NULL DEFAULT 'INR'
 CHECK (currency IN ('INR','USD','EUR','GBP'));
ALTER TABLE public.user_preferences ADD COLUMN IF NOT EXISTS interests text[] NOT NULL DEFAULT '{}';
ALTER TABLE public.notification_preferences ALTER COLUMN whatsapp_enabled SET DEFAULT false;

ALTER TABLE public.user_roles ADD COLUMN IF NOT EXISTS grant_status text NOT NULL DEFAULT 'approved'
 CHECK (grant_status IN ('approved','suspended','revoked'));
ALTER TABLE public.user_roles ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();
UPDATE public.user_roles SET grant_status='revoked' WHERE NOT is_active;
CREATE FUNCTION public.identity_sync_role_status()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.is_active THEN NEW.grant_status:='approved';
 ELSIF NEW.grant_status='approved' THEN NEW.grant_status:='revoked';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_identity_sync_role_status BEFORE INSERT OR UPDATE ON public.user_roles
 FOR EACH ROW EXECUTE FUNCTION public.identity_sync_role_status();
CREATE TRIGGER trg_user_roles_updated_at BEFORE UPDATE ON public.user_roles
 FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

ALTER TABLE public.addresses ADD COLUMN IF NOT EXISTS locality text;
ALTER TABLE public.addresses ADD COLUMN IF NOT EXISTS is_service_default boolean NOT NULL DEFAULT false;
ALTER TABLE public.addresses ADD CONSTRAINT addresses_coordinates_range CHECK (
 (latitude IS NULL AND longitude IS NULL) OR
 (latitude IS NOT NULL AND longitude IS NOT NULL AND latitude BETWEEN -90 AND 90 AND longitude BETWEEN -180 AND 180)
) NOT VALID;
CREATE UNIQUE INDEX IF NOT EXISTS idx_addresses_service_default
 ON public.addresses(user_id) WHERE deleted_at IS NULL AND user_id IS NOT NULL AND is_service_default;
CREATE INDEX IF NOT EXISTS idx_addresses_owner_page ON public.addresses(user_id,id) WHERE deleted_at IS NULL;

CREATE FUNCTION public.identity_keep_address_snapshot()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF to_jsonb(NEW)->TG_ARGV[0] IS DISTINCT FROM to_jsonb(OLD)->TG_ARGV[0] THEN
  RAISE EXCEPTION 'Address snapshots are immutable' USING ERRCODE='42501';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_order_address_snapshot BEFORE UPDATE OF shipping_address_snapshot ON public.orders
 FOR EACH ROW EXECUTE FUNCTION public.identity_keep_address_snapshot('shipping_address_snapshot');
CREATE TRIGGER trg_booking_address_snapshot BEFORE UPDATE OF address_snapshot ON public.service_bookings
 FOR EACH ROW EXECUTE FUNCTION public.identity_keep_address_snapshot('address_snapshot');

ALTER TABLE public.organizations DROP CONSTRAINT IF EXISTS organizations_org_type_check;
ALTER TABLE public.organizations ADD CONSTRAINT organizations_org_type_check CHECK (org_type IN (
 'tailor_business','vendor','local_store','institution','creator_studio','boutique',
 'wholesale_supplier','service_business','training_institute','garment_manufacturer'));
ALTER TABLE public.organizations ADD COLUMN IF NOT EXISTS description text;
ALTER TABLE public.organizations ADD COLUMN IF NOT EXISTS logo_path text;
ALTER TABLE public.organizations ADD COLUMN IF NOT EXISTS business_address jsonb;
ALTER TABLE public.organization_invitations DROP CONSTRAINT IF EXISTS organization_invitations_status_check;
ALTER TABLE public.organization_invitations ADD CONSTRAINT organization_invitations_status_check
 CHECK (status IN ('pending','accepted','expired','revoked','rejected'));
CREATE INDEX IF NOT EXISTS idx_org_invitations_pending ON public.organization_invitations(organization_id,id)
 WHERE status='pending';
CREATE INDEX IF NOT EXISTS idx_org_invitations_recipient ON public.organization_invitations(lower(invitee_email),id)
 WHERE status='pending';

CREATE TABLE public.organization_permissions (
 member_role text NOT NULL,
 permission_code text NOT NULL REFERENCES public.permissions(code),
 PRIMARY KEY(member_role,permission_code)
);
INSERT INTO public.permissions(code,domain,description) VALUES
 ('organization.manage','organization','Edit organization profile'),
 ('organization.members.invite','organization','Invite organization staff'),
 ('organization.members.manage','organization','Manage organization staff')
ON CONFLICT (code) DO NOTHING;
INSERT INTO public.organization_permissions VALUES
 ('owner','organization.manage'),('owner','organization.members.invite'),('owner','organization.members.manage'),
 ('manager','organization.manage'),('manager','organization.members.invite'),('manager','organization.members.manage'),
 ('accountant','finance.view'),('dispatch','orders.manage');

ALTER TABLE public.verification_requests DROP CONSTRAINT IF EXISTS verification_requests_partner_type_check;
ALTER TABLE public.verification_requests ADD CONSTRAINT verification_requests_partner_type_check
 CHECK (partner_type IN ('vendor','technician','tailor_business','creator','local_store','boutique','trainer'));
ALTER TABLE public.verification_requests DROP CONSTRAINT IF EXISTS verification_requests_status_check;
ALTER TABLE public.verification_requests ADD CONSTRAINT verification_requests_status_check CHECK (status IN (
 'draft','submitted','under_review','changes_requested','resubmitted','approved','rejected','suspended','withdrawn','reverification_required'));
ALTER TABLE public.verification_requests ADD COLUMN IF NOT EXISTS creation_key uuid;
CREATE UNIQUE INDEX IF NOT EXISTS idx_verification_creation_key
 ON public.verification_requests(applicant_user_id,creation_key) WHERE creation_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_verification_applicant_page ON public.verification_requests(applicant_user_id,id);
CREATE INDEX IF NOT EXISTS idx_verification_org ON public.verification_requests(organization_id) WHERE organization_id IS NOT NULL;

CREATE TABLE public.partner_application_history (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 application_id uuid NOT NULL REFERENCES public.verification_requests(id),
 actor_user_id uuid NOT NULL REFERENCES public.profiles(id),
 previous_status text NOT NULL,
 next_status text NOT NULL,
 reason text,
 created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_partner_history_application ON public.partner_application_history(application_id,created_at DESC,id);
CREATE TRIGGER trg_partner_history_immutable BEFORE UPDATE OR DELETE ON public.partner_application_history
 FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();

CREATE TABLE public.verification_documents (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 application_id uuid NOT NULL REFERENCES public.verification_requests(id),
 object_path text NOT NULL UNIQUE,
 document_kind text NOT NULL CHECK (document_kind IN ('portfolio','certificate','business_registration')),
 file_type text NOT NULL CHECK (file_type IN ('image/jpeg','image/png','application/pdf')),
 file_size integer NOT NULL CHECK (file_size BETWEEN 1 AND 10485760),
 status text NOT NULL DEFAULT 'uploading' CHECK (status IN ('uploading','available','replaced','removed')),
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now(),
 retain_until timestamptz
);
CREATE INDEX idx_verification_docs_application ON public.verification_documents(application_id,id);
CREATE INDEX idx_verification_docs_retention ON public.verification_documents(retain_until) WHERE retain_until IS NOT NULL;
CREATE TRIGGER trg_verification_docs_updated_at BEFORE UPDATE ON public.verification_documents
 FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE public.account_privacy_requests (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 user_id uuid NOT NULL REFERENCES public.profiles(id),
 kind text NOT NULL CHECK (kind IN ('deletion','export')),
 status text NOT NULL DEFAULT 'requested' CHECK (status IN ('requested','under_review','retention_review','auth_erasure_queued','ready','completed','denied')),
 resolution text,
 processed_by uuid REFERENCES public.profiles(id),
 export_payload jsonb,
 expires_at timestamptz,
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX idx_privacy_one_open ON public.account_privacy_requests(user_id,kind)
 WHERE status IN ('requested','under_review','retention_review','auth_erasure_queued','ready');
CREATE INDEX idx_privacy_owner ON public.account_privacy_requests(user_id,id);
CREATE INDEX idx_privacy_queue ON public.account_privacy_requests(status,id);
CREATE TRIGGER trg_privacy_updated_at BEFORE UPDATE ON public.account_privacy_requests
 FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

ALTER TABLE public.organization_permissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.partner_application_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.verification_documents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_privacy_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.organization_permissions, public.partner_application_history, public.verification_documents,
 public.account_privacy_requests, public.profiles, public.addresses FROM PUBLIC, anon, authenticated;

-- Only the API can initialize. Read confirmed identity values from Auth, never from editable JWT metadata.
CREATE FUNCTION public.identity_initialize(p_user uuid, p_session uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE identity_data jsonb;
BEGIN
 SELECT to_jsonb(u) INTO identity_data FROM auth.users u WHERE u.id=p_user;
 IF identity_data IS NULL OR COALESCE((identity_data->>'is_anonymous')::boolean,false)
    OR NULLIF(identity_data->>'deleted_at','') IS NOT NULL
    OR (identity_data->>'banned_until')::timestamptz > now() THEN RETURN false; END IF;
 IF p_session IS NOT NULL AND NOT EXISTS (
   SELECT 1 FROM auth.sessions s WHERE s.id=p_session AND s.user_id=p_user
     AND (s.not_after IS NULL OR s.not_after > now())
 ) THEN RETURN false; END IF;
 INSERT INTO public.profiles(id,full_name,email,phone_e164,phone_verified)
 VALUES (p_user,'TailorPath user',CASE WHEN identity_data->>'email_confirmed_at' IS NOT NULL THEN identity_data->>'email' END,
  CASE WHEN identity_data->>'phone_confirmed_at' IS NOT NULL AND identity_data->>'phone' ~ '^\+?[1-9][0-9]{7,14}$'
  THEN '+' || ltrim(identity_data->>'phone','+') END,false)
 ON CONFLICT (id) DO NOTHING;
 UPDATE public.profiles p SET
   email=CASE WHEN identity_data->>'email_confirmed_at' IS NOT NULL THEN identity_data->>'email' END,
   phone_e164=CASE WHEN identity_data->>'phone_confirmed_at' IS NOT NULL AND identity_data->>'phone' ~ '^\+?[1-9][0-9]{7,14}$'
      THEN '+' || ltrim(identity_data->>'phone','+') END,
   phone_verified=(identity_data->>'phone_confirmed_at' IS NOT NULL AND COALESCE(identity_data->>'phone' ~ '^\+?[1-9][0-9]{7,14}$',false))
 WHERE p.id=p_user AND p.account_status='active' AND
   (p.email,p.phone_e164,p.phone_verified) IS DISTINCT FROM (
     CASE WHEN identity_data->>'email_confirmed_at' IS NOT NULL THEN identity_data->>'email' END,
     CASE WHEN identity_data->>'phone_confirmed_at' IS NOT NULL AND identity_data->>'phone' ~ '^\+?[1-9][0-9]{7,14}$'
          THEN '+' || ltrim(identity_data->>'phone','+') END,
     (identity_data->>'phone_confirmed_at' IS NOT NULL AND COALESCE(identity_data->>'phone' ~ '^\+?[1-9][0-9]{7,14}$',false))
   );
 IF EXISTS (SELECT 1 FROM public.profiles WHERE id=p_user AND account_status='active') THEN
   INSERT INTO public.user_roles(user_id,role_id) SELECT p_user,id FROM public.roles WHERE code='customer' ON CONFLICT DO NOTHING;
   INSERT INTO public.user_preferences(user_id) VALUES (p_user) ON CONFLICT DO NOTHING;
   INSERT INTO public.notification_preferences(user_id) VALUES (p_user) ON CONFLICT DO NOTHING;
 END IF;
 RETURN true;
END $$;

CREATE OR REPLACE FUNCTION public.app_current_user_id()
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT p.id FROM public.profiles p WHERE p.id=CASE WHEN session_user::text NOT IN ('authenticator','anon','authenticated')
  AND current_setting('role',true) NOT IN ('anon','authenticated')
  THEN COALESCE(NULLIF(current_setting('app.current_user_id',true),'')::uuid,auth.uid()) ELSE auth.uid() END
 AND p.account_status='active'
 AND (current_setting('request.jwt.claims',true) IS NULL OR
   coalesce(NULLIF(current_setting('request.jwt.claims',true),''),'{}')::jsonb->>'session_id' IS NULL OR EXISTS (
    SELECT 1 FROM auth.sessions s WHERE s.user_id=p.id
     AND s.id::text=coalesce(NULLIF(current_setting('request.jwt.claims',true),''),'{}')::jsonb->>'session_id'
     AND (s.not_after IS NULL OR s.not_after>now())))
$$;

CREATE OR REPLACE FUNCTION public.app_has_role(p_user_id uuid,p_role_code text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT (session_user::text NOT IN ('authenticator','anon','authenticated')
         AND current_setting('role',true) NOT IN ('anon','authenticated') OR p_user_id=public.app_current_user_id())
   IS TRUE AND EXISTS (
     SELECT 1 FROM public.user_roles ur JOIN public.roles r ON r.id=ur.role_id
     JOIN public.profiles p ON p.id=ur.user_id AND p.account_status='active'
     WHERE ur.user_id=p_user_id AND r.code=p_role_code AND ur.is_active AND ur.organization_id IS NULL
   )
$$;

CREATE OR REPLACE FUNCTION public.app_is_org_member(p_user_id uuid,p_org_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT (session_user::text NOT IN ('authenticator','anon','authenticated')
         AND current_setting('role',true) NOT IN ('anon','authenticated') OR p_user_id=public.app_current_user_id())
   IS TRUE AND EXISTS (
     SELECT 1 FROM public.organization_members m JOIN public.organizations o ON o.id=m.organization_id AND o.is_active
     JOIN public.profiles p ON p.id=m.user_id AND p.account_status='active'
     WHERE m.user_id=p_user_id AND m.organization_id=p_org_id AND m.status='active'
   )
$$;

CREATE FUNCTION public.identity_has_permission(p_user uuid,p_permission text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT EXISTS (
  SELECT 1 FROM public.user_roles ur JOIN public.roles r ON r.id=ur.role_id
  JOIN public.profiles p ON p.id=ur.user_id AND p.account_status='active'
  LEFT JOIN public.role_permissions rp ON rp.role_id=r.id
  LEFT JOIN public.permissions perm ON perm.id=rp.permission_id
  WHERE ur.user_id=p_user AND ur.is_active AND ur.organization_id IS NULL
    AND (r.code='super_admin' OR perm.code=p_permission)
 )
$$;

CREATE FUNCTION public.identity_audit(p_actor uuid,p_action text,p_entity text,p_id uuid,p_request text,p_after jsonb DEFAULT NULL)
RETURNS void LANGUAGE sql SET search_path=pg_catalog,public AS $$
 INSERT INTO public.audit_logs(actor_user_id,action,entity_type,entity_id,request_id,after_state)
 VALUES (p_actor,p_action,p_entity,p_id,p_request,p_after)
$$;

CREATE FUNCTION public.identity_address_default(p_user uuid,p_id uuid,p_delivery boolean,p_service boolean)
RETURNS public.addresses LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE result public.addresses;
BEGIN
 PERFORM 1 FROM public.profiles WHERE id=p_user AND account_status='active' FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO result FROM public.addresses WHERE id=p_id AND user_id=p_user AND deleted_at IS NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 UPDATE public.addresses SET
   is_default=is_default AND NOT p_delivery,
   is_service_default=is_service_default AND NOT p_service
 WHERE user_id=p_user AND id<>p_id AND deleted_at IS NULL
   AND ((p_delivery AND is_default) OR (p_service AND is_service_default));
 UPDATE public.addresses SET is_default=is_default OR p_delivery,is_service_default=is_service_default OR p_service
 WHERE id=p_id AND user_id=p_user RETURNING * INTO result;
 RETURN result;
END $$;

-- Storage is mediated by the API for verification documents. Restrictive policy also overrides legacy permissive grants.
DO $$
BEGIN
 IF to_regclass('storage.objects') IS NOT NULL THEN
   EXECUTE 'CREATE POLICY tp_verification_api_only ON storage.objects AS RESTRICTIVE FOR ALL TO anon,authenticated
     USING (bucket_id <> ''verification-documents'') WITH CHECK (bucket_id <> ''verification-documents'')';
   EXECUTE 'CREATE POLICY tp_private_active_account ON storage.objects AS RESTRICTIVE FOR SELECT TO authenticated
      USING (bucket_id IN (''public-product-media'',''public-store-media'',''public-profile-media'',''published-videos'',''video-thumbnails'')
             OR public.app_current_user_id() IS NOT NULL)';
 END IF;
END $$;

CREATE FUNCTION public.identity_preserve_owner()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF OLD.member_role='owner' AND OLD.status='active' AND EXISTS (
    SELECT 1 FROM public.organizations o WHERE o.id=OLD.organization_id AND NOT EXISTS (
      SELECT 1 FROM public.organization_members m
       WHERE m.organization_id=o.id AND m.user_id=o.owner_user_id AND m.member_role='owner' AND m.status='active'
    )
 ) THEN RAISE EXCEPTION 'An organization must retain its active owner membership' USING ERRCODE='TP409'; END IF;
 RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER trg_identity_preserve_owner AFTER UPDATE OR DELETE ON public.organization_members
 DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.identity_preserve_owner();

CREATE FUNCTION public.identity_org_permission(p_user uuid,p_org uuid,p_permission text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT EXISTS (
  SELECT 1 FROM public.organization_members m JOIN public.organizations o ON o.id=m.organization_id AND o.is_active
  JOIN public.profiles p ON p.id=m.user_id AND p.account_status='active'
  WHERE m.user_id=p_user AND m.organization_id=p_org AND m.status='active'
   AND (m.member_role='owner' OR CASE WHEN m.permissions_override ? p_permission
        THEN m.permissions_override->p_permission='true'::jsonb
        ELSE EXISTS (SELECT 1 FROM public.organization_permissions op
         WHERE op.member_role=m.member_role AND op.permission_code=p_permission) END)
 )
$$;

CREATE FUNCTION public.identity_create_org(p_user uuid,p_data jsonb,p_request text)
RETURNS public.organizations LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE org public.organizations;
BEGIN
 IF NOT public.identity_has_permission(p_user,'organization.create') THEN RAISE insufficient_privilege; END IF;
 INSERT INTO public.organizations(org_type,legal_name,trade_name,slug,description,support_email,support_phone_e164,business_address,owner_user_id)
 VALUES (p_data->>'org_type',p_data->>'legal_name',p_data->>'trade_name','org-'||gen_random_uuid(),
         p_data->>'description',p_data->>'support_email',p_data->>'support_phone_e164',NULLIF(p_data->'business_address','null'::jsonb),p_user)
 RETURNING * INTO org;
 INSERT INTO public.organization_members(organization_id,user_id,member_role,joined_at) VALUES (org.id,p_user,'owner',now());
 PERFORM public.identity_audit(p_user,'organization.created','organization',org.id,p_request);
 RETURN org;
END $$;

CREATE FUNCTION public.identity_org_action(p_user uuid,p_org uuid,p_action text,p_target uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE org public.organizations; member public.organization_members; invite public.organization_invitations; result jsonb;
BEGIN
 SELECT * INTO org FROM public.organizations WHERE id=p_org FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF p_action IN ('suspend','reactivate') THEN
   IF NOT public.identity_has_permission(p_user,'organizations.suspend') THEN RAISE insufficient_privilege; END IF;
   UPDATE public.organizations SET is_active=(p_action='reactivate') WHERE id=p_org RETURNING to_jsonb(organizations) INTO result;
 ELSIF NOT org.is_active THEN RAISE insufficient_privilege;
 ELSIF p_action='edit' THEN
   IF NOT public.identity_org_permission(p_user,p_org,'organization.manage') THEN RAISE insufficient_privilege; END IF;
   IF p_data?'logo_path' AND org.logo_path IS DISTINCT FROM p_data->>'previous_logo_path'
     THEN RAISE EXCEPTION 'The logo changed. Reload the organization.' USING ERRCODE='TP409'; END IF;
   IF p_data?'logo_path' AND org.logo_path IS NOT NULL THEN
     INSERT INTO public.background_jobs(job_type,payload) VALUES('identity.media_cleanup',jsonb_build_object('path',org.logo_path));
   END IF;
   UPDATE public.organizations SET
     trade_name=COALESCE(p_data->>'trade_name',trade_name),legal_name=COALESCE(p_data->>'legal_name',legal_name),
     description=CASE WHEN p_data?'description' THEN p_data->>'description' ELSE description END,
     support_email=CASE WHEN p_data?'support_email' THEN p_data->>'support_email' ELSE support_email END,
     support_phone_e164=CASE WHEN p_data?'support_phone_e164' THEN p_data->>'support_phone_e164' ELSE support_phone_e164 END,
     business_address=CASE WHEN p_data?'business_address' THEN NULLIF(p_data->'business_address','null'::jsonb) ELSE business_address END,
     logo_path=CASE WHEN p_data?'logo_path' THEN p_data->>'logo_path' ELSE logo_path END
   WHERE id=p_org RETURNING to_jsonb(organizations) INTO result;
 ELSIF p_action IN ('invite','revoke_invite') THEN
   IF NOT public.identity_org_permission(p_user,p_org,'organization.members.invite') THEN RAISE insufficient_privilege; END IF;
   IF p_action='invite' THEN
     IF p_data->>'target_role' NOT IN ('manager','staff','accountant','dispatch') OR
        (p_data->>'target_role'='manager' AND org.owner_user_id<>p_user) THEN RAISE insufficient_privilege; END IF;
     UPDATE public.organization_invitations SET status='revoked' WHERE organization_id=p_org AND status='pending'
       AND lower(invitee_email)=p_data->>'email' AND (target_role<>'manager' OR org.owner_user_id=p_user);
     INSERT INTO public.organization_invitations(organization_id,invited_by,invitee_email,target_role,token_hash,expires_at)
     VALUES(p_org,p_user,p_data->>'email',p_data->>'target_role',p_data->>'digest',now()+interval '7 days') RETURNING * INTO invite;
   ELSE
     UPDATE public.organization_invitations SET status='revoked'
      WHERE organization_id=p_org AND id=p_target AND status='pending'
       AND (target_role<>'manager' OR org.owner_user_id=p_user) RETURNING * INTO invite;
     IF NOT FOUND THEN RETURN NULL; END IF;
   END IF;
   result:=to_jsonb(invite)-'token_hash';
 ELSIF p_action IN ('member','remove','transfer') THEN
   IF NOT public.identity_org_permission(p_user,p_org,'organization.members.manage') THEN RAISE insufficient_privilege; END IF;
   SELECT * INTO member FROM public.organization_members WHERE id=p_target AND organization_id=p_org AND status='active' FOR UPDATE;
   IF NOT FOUND THEN RETURN NULL; END IF;
   IF member.member_role='owner' OR member.user_id=org.owner_user_id THEN
     RAISE EXCEPTION 'Transfer ownership before changing the owner' USING ERRCODE='TP409';
   END IF;
   IF p_action='transfer' THEN
     IF org.owner_user_id<>p_user OR NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=member.user_id AND account_status='active')
       THEN RAISE insufficient_privilege; END IF;
     -- Professional approval is tied to the verified applicant, so ownership changes require re-verification.
     UPDATE public.organizations SET owner_user_id=member.user_id,
       verification_status=CASE WHEN verification_status='approved' THEN 'reverification_required' ELSE verification_status END
       WHERE id=p_org;
     UPDATE public.organization_members SET member_role='manager',permissions_override='{}'
       WHERE organization_id=p_org AND user_id=p_user AND member_role='owner';
     UPDATE public.organization_members SET member_role='owner',permissions_override='{}'
       WHERE organization_id=p_org AND id=p_target RETURNING to_jsonb(organization_members) INTO result;
     UPDATE public.user_roles SET is_active=false,grant_status='revoked' WHERE organization_id=p_org AND is_active;
     UPDATE public.organization_invitations SET status='revoked' WHERE organization_id=p_org AND status='pending';
   ELSE
     IF org.owner_user_id<>p_user AND (member.member_role='manager' OR p_data->>'member_role'='manager' OR p_data?'permissions_override')
       THEN RAISE insufficient_privilege; END IF;
     UPDATE public.organization_members SET status=CASE WHEN p_action='remove' THEN 'removed' ELSE status END,
       member_role=COALESCE(p_data->>'member_role',member_role),
       permissions_override=COALESCE(p_data->'permissions_override',CASE WHEN p_data?'member_role' THEN '{}'::jsonb ELSE permissions_override END)
       WHERE id=p_target AND organization_id=p_org RETURNING to_jsonb(organization_members) INTO result;
     IF p_action='remove' THEN
       UPDATE public.user_roles SET is_active=false,grant_status='revoked' WHERE organization_id=p_org AND user_id=member.user_id AND is_active;
     END IF;
   END IF;
 ELSE RAISE invalid_parameter_value;
 END IF;
 PERFORM public.identity_audit(p_user,'organization.'||p_action,'organization',p_org,p_request,
   jsonb_strip_nulls(jsonb_build_object('targetId',p_target,'reason',p_data->>'reason')));
 RETURN result-'metadata'-'pan'-'gstin'-'logo_path';
END $$;

CREATE FUNCTION public.identity_respond_invite(p_user uuid,p_id uuid,p_digest text,p_accept boolean,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE invite public.organization_invitations; organization public.organizations; verified_email text;
BEGIN
 SELECT lower(email) INTO verified_email FROM public.profiles WHERE id=p_user AND account_status='active';
 SELECT i.* INTO invite FROM public.organization_invitations i
 WHERE (i.id=p_id OR (p_id IS NULL AND i.token_hash=p_digest)) AND lower(i.invitee_email)=verified_email;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO organization FROM public.organizations WHERE id=invite.organization_id FOR UPDATE;
 IF NOT organization.is_active THEN RAISE insufficient_privilege; END IF;
 SELECT i.* INTO invite FROM public.organization_invitations i WHERE i.id=invite.id FOR UPDATE;
 IF invite.status<>'pending' OR invite.expires_at<=now() THEN
   RAISE EXCEPTION 'Invitation has expired or already been used' USING ERRCODE='TP409';
 END IF;
 IF NOT public.identity_org_permission(invite.invited_by,invite.organization_id,'organization.members.invite') OR
  (invite.target_role='manager' AND invite.invited_by<>organization.owner_user_id) OR
  invite.target_role NOT IN ('manager','staff','accountant','dispatch') THEN RAISE insufficient_privilege; END IF;
 IF p_accept THEN
   INSERT INTO public.organization_members(organization_id,user_id,member_role,joined_at)
   VALUES(invite.organization_id,p_user,invite.target_role,now())
   ON CONFLICT(organization_id,user_id) DO UPDATE
    SET member_role=EXCLUDED.member_role,status='active',joined_at=now(),permissions_override='{}'
    WHERE organization_members.status IN ('removed','invited') AND organization_members.member_role<>'owner';
 END IF;
 UPDATE public.organization_invitations SET status=CASE WHEN p_accept THEN 'accepted' ELSE 'rejected' END,
  accepted_by=p_user,accepted_at=now() WHERE id=invite.id RETURNING * INTO invite;
 PERFORM public.identity_audit(p_user,'invitation.'||invite.status,'organization',invite.organization_id,p_request);
 RETURN to_jsonb(invite)-'token_hash';
END $$;

CREATE FUNCTION public.identity_partner_transition(p_actor uuid,p_id uuid,p_action text,p_reason text,p_payload jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE app public.verification_requests; org public.organizations; next_status text; role_code text; applicant_action boolean;
BEGIN
 applicant_action:=p_action IN ('submit','withdraw');
 IF NOT applicant_action AND NOT public.identity_has_permission(p_actor,'partners.approve') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO app FROM public.verification_requests
 WHERE id=p_id AND (NOT applicant_action OR applicant_user_id=p_actor) FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF NOT applicant_action AND p_actor=app.applicant_user_id THEN RAISE insufficient_privilege; END IF;
 next_status:=CASE
   WHEN p_action='submit' AND app.status IN ('submitted','resubmitted') AND p_payload=app.submitted_payload THEN app.status
   WHEN p_action='submit' AND app.status='draft' AND p_payload=app.submitted_payload THEN 'submitted'
   WHEN p_action='submit' AND app.status IN ('changes_requested','reverification_required') AND p_payload=app.submitted_payload THEN 'resubmitted'
   WHEN p_action='withdraw' AND app.status IN ('draft','submitted','under_review','changes_requested','resubmitted','reverification_required') THEN 'withdrawn'
   WHEN p_action='start_review' AND app.status IN ('submitted','resubmitted') THEN 'under_review'
   WHEN p_action IN ('approve','reject','request_changes') AND app.status='under_review' THEN
     CASE p_action WHEN 'approve' THEN 'approved' WHEN 'reject' THEN 'rejected' ELSE 'changes_requested' END
   WHEN p_action='suspend' AND app.status='approved' THEN 'suspended'
   WHEN p_action='require_reverification' AND app.status IN ('approved','suspended') THEN 'reverification_required'
 END;
 IF next_status IS NULL THEN RAISE EXCEPTION 'Application state has changed' USING ERRCODE='TP409'; END IF;
 IF next_status IN ('submitted','resubmitted') AND EXISTS (
   SELECT 1 FROM public.verification_documents WHERE application_id=app.id AND status='uploading' AND retain_until>now()
 ) THEN RAISE EXCEPTION 'Finish or remove pending uploads before submitting' USING ERRCODE='TP409'; END IF;
 IF next_status IN ('rejected','withdrawn') THEN
   UPDATE public.verification_documents SET retain_until=now()+interval '30 days'
    WHERE application_id=app.id AND status='available';
 END IF;
 IF next_status=app.status THEN RETURN to_jsonb(app)-'document_paths'; END IF;
 IF NOT applicant_action AND p_action<>'start_review' AND NULLIF(trim(p_reason),'') IS NULL
  THEN RAISE invalid_parameter_value; END IF;

 role_code:=CASE app.partner_type WHEN 'tailor_business' THEN 'tailor_owner' WHEN 'boutique' THEN 'boutique_owner'
  WHEN 'vendor' THEN 'vendor_owner' WHEN 'local_store' THEN 'vendor_owner' ELSE app.partner_type END;
 IF app.organization_id IS NOT NULL THEN
   SELECT * INTO org FROM public.organizations WHERE id=app.organization_id FOR UPDATE;
   IF next_status IN ('submitted','resubmitted','approved') AND (
     NOT org.is_active OR org.owner_user_id<>app.applicant_user_id OR
     NOT EXISTS (SELECT 1 FROM public.organization_members
      WHERE organization_id=org.id AND user_id=app.applicant_user_id AND member_role='owner' AND status='active') OR
     NOT (org.org_type=app.partner_type OR (app.partner_type='vendor' AND org.org_type IN ('local_store','wholesale_supplier','garment_manufacturer')))
   ) THEN RAISE insufficient_privilege; END IF;
 END IF;
 IF next_status IN ('submitted','resubmitted','approved') AND
   (app.partner_type IN ('tailor_business','boutique','vendor','local_store')) <> (app.organization_id IS NOT NULL)
   THEN RAISE EXCEPTION 'Select a matching business organization' USING ERRCODE='TP409'; END IF;

 IF next_status='approved' THEN
   IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=app.applicant_user_id AND account_status='active')
     THEN RAISE EXCEPTION 'The applicant account is unavailable' USING ERRCODE='TP409'; END IF;
   IF app.organization_id IS NULL THEN
     INSERT INTO public.user_roles(user_id,role_id,granted_by)
     SELECT app.applicant_user_id,id,p_actor FROM public.roles WHERE code=role_code
     ON CONFLICT (user_id,role_id) WHERE organization_id IS NULL DO UPDATE SET is_active=true,granted_by=EXCLUDED.granted_by;
   ELSE
     INSERT INTO public.user_roles(user_id,role_id,organization_id,granted_by)
     SELECT app.applicant_user_id,id,app.organization_id,p_actor FROM public.roles WHERE code=role_code
     ON CONFLICT (user_id,role_id,organization_id) WHERE organization_id IS NOT NULL DO UPDATE SET is_active=true,granted_by=EXCLUDED.granted_by;
     UPDATE public.organizations SET verification_status='approved' WHERE id=app.organization_id;
   END IF;
 ELSIF next_status IN ('suspended','reverification_required') THEN
   UPDATE public.user_roles ur SET is_active=false,grant_status='suspended' FROM public.roles r
    WHERE r.id=ur.role_id AND r.code=role_code AND ur.user_id=app.applicant_user_id
      AND ur.organization_id IS NOT DISTINCT FROM app.organization_id;
   UPDATE public.organizations SET verification_status=next_status WHERE id=app.organization_id AND owner_user_id=app.applicant_user_id;
 END IF;
 INSERT INTO public.partner_application_history(application_id,actor_user_id,previous_status,next_status,reason)
 VALUES(app.id,p_actor,app.status,next_status,p_reason);
 UPDATE public.verification_requests SET status=next_status,
   submitted_at=CASE WHEN p_action='submit' THEN now() ELSE submitted_at END,
   reviewed_by=CASE WHEN applicant_action THEN reviewed_by ELSE p_actor END,
   reviewed_at=CASE WHEN applicant_action THEN reviewed_at ELSE now() END,
   review_notes=CASE WHEN applicant_action THEN review_notes ELSE p_reason END,
   rejection_reason=CASE WHEN next_status='rejected' THEN p_reason ELSE NULL END
 WHERE id=app.id RETURNING * INTO app;
 PERFORM public.identity_audit(p_actor,'application.'||next_status,'partner_application',app.id,p_request);
 INSERT INTO public.notifications(user_id,category,title,body,deep_link)
 VALUES(app.applicant_user_id,'partner','Partner application updated',replace(initcap(next_status),'_',' '),'/identity/partners/'||app.id);
 RETURN to_jsonb(app)-'document_paths';
END $$;

CREATE FUNCTION public.identity_user_status(p_actor uuid,p_target uuid,p_suspend boolean,p_reason text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE result jsonb; next_status text:=CASE WHEN p_suspend THEN 'suspended' ELSE 'active' END;
BEGIN
 IF p_actor=p_target OR NOT public.identity_has_permission(p_actor,'users.suspend') OR EXISTS (
  SELECT 1 FROM public.user_roles ur JOIN public.roles r ON r.id=ur.role_id
  WHERE ur.user_id=p_target AND ur.is_active AND ur.organization_id IS NULL
    AND (r.code='super_admin' OR (r.code='admin' AND NOT public.app_has_role(p_actor,'super_admin')))
 ) THEN RAISE insufficient_privilege; END IF;
 UPDATE public.profiles SET account_status=next_status WHERE id=p_target AND account_status IN ('active','suspended')
 RETURNING jsonb_build_object('id',id,'account_status',account_status) INTO result;
 IF result IS NULL THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'user.'||next_status,'profile',p_target,p_request,jsonb_build_object('reason',p_reason));
 RETURN result;
END $$;

CREATE FUNCTION public.identity_privacy_process(p_actor uuid,p_id uuid,p_action text,p_reason text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE item public.account_privacy_requests; next_status text; export_data jsonb;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'privacy.process') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO item FROM public.account_privacy_requests WHERE id=p_id FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF item.user_id=p_actor THEN RAISE insufficient_privilege; END IF;
 next_status:=CASE
  WHEN item.status='requested' AND p_action='review' THEN 'under_review'
  WHEN item.status='under_review' AND p_action='deny' THEN 'denied'
  WHEN item.status='under_review' AND item.kind='export' AND p_action='prepare' THEN 'ready'
  WHEN item.status='under_review' AND item.kind='deletion' AND p_action='anonymize' THEN 'retention_review'
  WHEN item.status='retention_review' AND item.kind='deletion' AND p_action='finalize' THEN 'auth_erasure_queued'
  WHEN item.status='auth_erasure_queued' AND item.kind='deletion' AND p_action='finalize' THEN 'auth_erasure_queued'
 END;
 IF next_status IS NULL THEN RAISE EXCEPTION 'Privacy request state has changed' USING ERRCODE='TP409'; END IF;
 IF item.status='auth_erasure_queued' AND next_status=item.status THEN RETURN to_jsonb(item)-'export_payload'; END IF;
 IF next_status='ready' THEN
   SELECT jsonb_build_object(
     'profile',(SELECT to_jsonb(p)-'avatar_path' FROM public.profiles p WHERE id=item.user_id),
     'addresses',(SELECT COALESCE(jsonb_agg(to_jsonb(a)-'organization_id'),'[]') FROM public.addresses a WHERE user_id=item.user_id AND deleted_at IS NULL),
     'preferences',(SELECT to_jsonb(p) FROM public.user_preferences p WHERE user_id=item.user_id),
     'notifications',(SELECT to_jsonb(p) FROM public.notification_preferences p WHERE user_id=item.user_id),
     'consents',(SELECT COALESCE(jsonb_agg(to_jsonb(c)-'ip_address'-'user_agent'),'[]') FROM public.consent_records c WHERE user_id=item.user_id),
     'roles',(SELECT COALESCE(jsonb_agg(jsonb_build_object('role',r.code,'organization_id',ur.organization_id,'active',ur.is_active,'status',ur.grant_status)),'[]')
       FROM public.user_roles ur JOIN public.roles r ON r.id=ur.role_id WHERE ur.user_id=item.user_id),
     'memberships',(SELECT COALESCE(jsonb_agg(jsonb_build_object('organization_id',m.organization_id,'role',m.member_role,'status',m.status)),'[]')
       FROM public.organization_members m WHERE m.user_id=item.user_id),
     'inbox',(SELECT COALESCE(jsonb_agg(to_jsonb(n)-'user_id'-'payload'),'[]') FROM public.notifications n WHERE n.user_id=item.user_id),
     'applications',(SELECT COALESCE(jsonb_agg(jsonb_build_object('id',v.id,'type',v.partner_type,'status',v.status,'data',v.submitted_payload)),'[]')
       FROM public.verification_requests v WHERE applicant_user_id=item.user_id)
   ) INTO export_data;
 ELSIF next_status='retention_review' THEN
   PERFORM 1 FROM public.profiles WHERE id=item.user_id FOR UPDATE;
   IF EXISTS (SELECT 1 FROM public.organizations WHERE owner_user_id=item.user_id) OR
      EXISTS (SELECT 1 FROM public.orders WHERE user_id=item.user_id) OR
      EXISTS (SELECT 1 FROM public.service_bookings WHERE customer_id=item.user_id) OR
      EXISTS (SELECT 1 FROM public.financial_ledger_entries WHERE owner_user_id=item.user_id) OR
      EXISTS (SELECT 1 FROM public.disputes WHERE opened_by=item.user_id) OR
      EXISTS (SELECT 1 FROM public.profiles WHERE id=item.user_id AND avatar_path IS NOT NULL) OR
      EXISTS (SELECT 1 FROM public.verification_documents d JOIN public.verification_requests v ON v.id=d.application_id
       WHERE v.applicant_user_id=item.user_id AND d.status<>'removed')
      OR EXISTS (SELECT 1 FROM public.background_jobs WHERE job_type='identity.media_cleanup' AND status<>'completed'
       AND split_part(payload->>'path','/',1)=item.user_id::text)
   THEN RAISE EXCEPTION 'Resolve ownership, media and retained business records before anonymization' USING ERRCODE='TP409'; END IF;
   UPDATE public.profiles SET full_name='Deleted account',display_name=NULL,email=NULL,phone_e164=NULL,
     phone_verified=false,avatar_url=NULL,account_status='deleted',deleted_at=now(),last_active_workspace_id=NULL WHERE id=item.user_id;
   UPDATE public.user_roles SET is_active=false,grant_status='revoked' WHERE user_id=item.user_id;
   UPDATE public.organization_members SET status='removed',permissions_override='{}' WHERE user_id=item.user_id;
   UPDATE public.verification_requests SET submitted_payload='{}',document_paths='[]',review_notes=NULL,rejection_reason=NULL
     WHERE applicant_user_id=item.user_id;
   UPDATE public.account_privacy_requests SET export_payload=NULL,expires_at=NULL,
     status=CASE WHEN status='ready' THEN 'completed' ELSE status END
     WHERE user_id=item.user_id AND kind='export';
   DELETE FROM public.device_tokens WHERE user_id=item.user_id;
   DELETE FROM public.addresses WHERE user_id=item.user_id;
   DELETE FROM public.user_preferences WHERE user_id=item.user_id;
   DELETE FROM public.notification_preferences WHERE user_id=item.user_id;
   DELETE FROM public.notifications WHERE user_id=item.user_id;
 ELSIF next_status='auth_erasure_queued' THEN
   INSERT INTO public.background_jobs(job_type,payload)
   VALUES('identity.auth_erasure',jsonb_build_object('requestId',p_id));
 END IF;
 UPDATE public.account_privacy_requests SET status=next_status,
  resolution=CASE WHEN next_status='retention_review' THEN 'Application data anonymized. Auth and retention review outstanding.' ELSE p_reason END,
  processed_by=p_actor,export_payload=export_data,expires_at=CASE WHEN next_status='ready' THEN now()+interval '7 days' END
 WHERE id=p_id RETURNING * INTO item;
 PERFORM public.identity_audit(p_actor,'privacy.'||p_action,'privacy_request',p_id,p_request);
 RETURN to_jsonb(item)-'export_payload';
END $$;

CREATE FUNCTION public.identity_open_privacy(p_user uuid,p_kind text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE item public.account_privacy_requests;
BEGIN
 PERFORM 1 FROM public.profiles WHERE id=p_user AND account_status='active' FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 UPDATE public.account_privacy_requests SET status='completed',export_payload=NULL
  WHERE user_id=p_user AND kind='export' AND status='ready' AND expires_at<=now();
 SELECT * INTO item FROM public.account_privacy_requests WHERE user_id=p_user AND kind=p_kind
  AND status IN ('requested','under_review','retention_review','auth_erasure_queued','ready');
 IF NOT FOUND THEN
  INSERT INTO public.account_privacy_requests(user_id,kind) VALUES(p_user,p_kind) RETURNING * INTO item;
  PERFORM public.identity_audit(p_user,'privacy.requested','privacy_request',item.id,p_request);
 END IF;
 RETURN to_jsonb(item)-'export_payload';
END $$;

-- Future PostgREST migrations must use explicit grants. All identity writes are Express-only.
REVOKE ALL ON FUNCTION public.identity_initialize(uuid,uuid),
 public.identity_has_permission(uuid,text),public.identity_audit(uuid,text,text,uuid,text,jsonb),
 public.identity_address_default(uuid,uuid,boolean,boolean),public.identity_org_permission(uuid,uuid,text),
 public.identity_create_org(uuid,jsonb,text),public.identity_org_action(uuid,uuid,text,uuid,jsonb,text),
 public.identity_respond_invite(uuid,uuid,text,boolean,text),public.identity_partner_transition(uuid,uuid,text,text,jsonb,text),
 public.identity_user_status(uuid,uuid,boolean,text,text),public.identity_privacy_process(uuid,uuid,text,text,text),
 public.identity_open_privacy(uuid,text,text) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.identity_open_application(p_user uuid,p_type text,p_org uuid,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE app public.verification_requests;
BEGIN
 PERFORM 1 FROM public.profiles WHERE id=p_user AND account_status='active' FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 IF p_org IS NOT NULL THEN
  PERFORM 1 FROM public.organizations o WHERE o.id=p_org AND o.is_active AND o.owner_user_id=p_user
   AND (o.org_type=p_type OR (p_type='vendor' AND o.org_type IN ('local_store','wholesale_supplier','garment_manufacturer'))) FOR UPDATE;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 END IF;
 SELECT * INTO app FROM public.verification_requests WHERE applicant_user_id=p_user AND creation_key=p_key;
 IF FOUND AND (app.partner_type<>p_type OR app.organization_id IS DISTINCT FROM p_org) THEN
  RAISE EXCEPTION 'Application key already belongs to a different draft' USING ERRCODE='TP409';
 END IF;
 IF NOT FOUND THEN
   SELECT * INTO app FROM public.verification_requests WHERE applicant_user_id=p_user AND partner_type=p_type
    AND organization_id IS NOT DISTINCT FROM p_org AND status NOT IN ('withdrawn','rejected')
    ORDER BY created_at DESC LIMIT 1;
 END IF;
 IF NOT FOUND THEN
  INSERT INTO public.verification_requests(applicant_user_id,partner_type,organization_id,creation_key,submitted_payload)
   VALUES(p_user,p_type,p_org,p_key,p_data) RETURNING * INTO app;
  PERFORM public.identity_audit(p_user,'application.draft','partner_application',app.id,p_request);
 END IF;
 RETURN to_jsonb(app)-'document_paths';
END $$;

CREATE FUNCTION public.identity_begin_document(p_user uuid,p_application uuid,p_doc uuid,p_path text,
 p_kind text,p_type text,p_size integer,p_replace uuid)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE app public.verification_requests;
BEGIN
 SELECT * INTO app FROM public.verification_requests WHERE id=p_application AND applicant_user_id=p_user
  AND status IN ('draft','changes_requested','reverification_required') FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF p_kind='business_registration' AND app.partner_type NOT IN ('vendor','local_store','boutique')
   OR p_kind='certificate' AND app.partner_type NOT IN ('technician','creator','trainer')
   OR p_kind='portfolio' AND app.partner_type IN ('vendor','local_store')
   THEN RETURN NULL; END IF;
 IF p_replace IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.verification_documents WHERE id=p_replace
  AND application_id=p_application AND document_kind=p_kind AND status='available') THEN RETURN NULL; END IF;
 IF EXISTS (SELECT 1 FROM public.verification_documents WHERE application_id=p_application
   AND status IN ('uploading','available') AND id IS DISTINCT FROM p_replace
   GROUP BY application_id HAVING count(*)>=20) THEN RETURN NULL; END IF;
 INSERT INTO public.verification_documents(id,application_id,object_path,document_kind,file_type,file_size,retain_until)
 VALUES(p_doc,p_application,p_path,p_kind,p_type,p_size,now()+interval '1 day');
 RETURN p_doc;
END $$;

CREATE FUNCTION public.identity_finish_document(p_user uuid,p_application uuid,p_doc uuid,p_replace uuid,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE result jsonb;
BEGIN
 PERFORM 1 FROM public.verification_requests WHERE id=p_application AND applicant_user_id=p_user
  AND status IN ('draft','changes_requested','reverification_required') FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Application is no longer editable' USING ERRCODE='TP409'; END IF;
 IF p_replace IS NOT NULL THEN
  UPDATE public.verification_documents SET status='replaced',retain_until=now()
   WHERE id=p_replace AND application_id=p_application AND status='available';
  IF NOT FOUND THEN RAISE EXCEPTION 'Document was already replaced' USING ERRCODE='TP409'; END IF;
 END IF;
 UPDATE public.verification_documents SET status='available',retain_until=NULL
 WHERE id=p_doc AND application_id=p_application AND status='uploading' AND retain_until>now()
 RETURNING to_jsonb(verification_documents)-'object_path'-'retain_until' INTO result;
 IF NOT FOUND THEN RAISE EXCEPTION 'Upload was no longer pending' USING ERRCODE='TP409'; END IF;
 PERFORM public.identity_audit(p_user,'verification_document.upload','verification_document',p_doc,p_request);
 RETURN result;
END $$;

CREATE FUNCTION public.identity_remove_document(p_user uuid,p_application uuid,p_doc uuid,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE result jsonb;
BEGIN
 PERFORM 1 FROM public.verification_requests WHERE id=p_application AND applicant_user_id=p_user
  AND status IN ('draft','changes_requested','reverification_required') FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 UPDATE public.verification_documents SET status='replaced',retain_until=now() WHERE id=p_doc AND application_id=p_application
  AND status IN ('available','uploading') RETURNING jsonb_build_object('id',id) INTO result;
 IF result IS NOT NULL THEN
  PERFORM public.identity_audit(p_user,'verification_document.remove','verification_document',p_doc,p_request);
 END IF;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.identity_open_application(uuid,text,uuid,uuid,jsonb,text),
 public.identity_begin_document(uuid,uuid,uuid,text,text,text,integer,uuid),
 public.identity_finish_document(uuid,uuid,uuid,uuid,text),
 public.identity_remove_document(uuid,uuid,uuid,text) FROM PUBLIC,anon,authenticated;



CREATE FUNCTION public.identity_auth_erasure_state(p_id uuid)
RETURNS TABLE(user_id uuid, auth_erased boolean) LANGUAGE sql SECURITY DEFINER
SET search_path=pg_catalog,public AS $$
 SELECT r.user_id, u.id IS NULL OR to_jsonb(u)->>'deleted_at' IS NOT NULL
 FROM public.account_privacy_requests r JOIN public.profiles p ON p.id=r.user_id AND p.account_status='deleted'
 LEFT JOIN auth.users u ON u.id=r.user_id WHERE r.id=p_id AND r.kind='deletion' AND r.status='auth_erasure_queued'
$$;

CREATE FUNCTION public.identity_auth_erasure_complete(p_id uuid)
RETURNS boolean LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE item public.account_privacy_requests;
BEGIN
 SELECT * INTO item FROM public.account_privacy_requests WHERE id=p_id AND kind='deletion' FOR UPDATE;
 IF NOT FOUND OR item.status NOT IN ('auth_erasure_queued','completed') THEN RETURN false; END IF;
 IF item.status='completed' THEN RETURN true; END IF;
 IF NOT EXISTS (SELECT 1 FROM public.identity_auth_erasure_state(p_id) WHERE auth_erased) THEN RETURN false; END IF;
 UPDATE public.account_privacy_requests SET status='completed',resolution='Account anonymized and Auth sign-in removed.' WHERE id=p_id;
 PERFORM public.identity_audit(item.processed_by,'privacy.auth_erasure_complete','privacy_request',p_id,NULL);
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.identity_auth_erasure_state(uuid),public.identity_auth_erasure_complete(uuid)
 FROM PUBLIC,anon,authenticated;

DO $$
BEGIN
 IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT USAGE ON SCHEMA public TO tailorpath_api;
  GRANT SELECT ON public.roles,public.permissions,public.role_permissions,public.organization_permissions TO tailorpath_api;
  GRANT SELECT,INSERT,UPDATE ON public.profiles,public.user_roles,public.user_preferences,public.notification_preferences,
   public.organizations,public.organization_members,public.organization_invitations,public.verification_requests,
   public.verification_documents,public.account_privacy_requests TO tailorpath_api;
  GRANT SELECT,INSERT,UPDATE,DELETE ON public.addresses TO tailorpath_api;
  GRANT SELECT,INSERT,DELETE ON public.notifications,public.device_tokens TO tailorpath_api;
  GRANT SELECT (job_type,status,payload),INSERT ON public.background_jobs TO tailorpath_api;
  GRANT SELECT,INSERT ON public.consent_records,public.partner_application_history,public.audit_logs TO tailorpath_api;
  GRANT SELECT ON public.categories,public.products,public.service_categories,public.local_stores,
   public.videos,public.video_media,public.creator_profiles TO tailorpath_api;
  GRANT SELECT (user_id) ON public.orders TO tailorpath_api;
  GRANT SELECT (customer_id) ON public.service_bookings TO tailorpath_api;
  GRANT SELECT (owner_user_id) ON public.financial_ledger_entries TO tailorpath_api;
  GRANT SELECT (opened_by) ON public.disputes TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.app_is_org_member(uuid,uuid),public.app_has_role(uuid,text),
   public.identity_initialize(uuid,uuid),public.identity_has_permission(uuid,text),
   public.identity_audit(uuid,text,text,uuid,text,jsonb),public.identity_address_default(uuid,uuid,boolean,boolean),
   public.identity_org_permission(uuid,uuid,text),public.identity_create_org(uuid,jsonb,text),
   public.identity_org_action(uuid,uuid,text,uuid,jsonb,text),public.identity_respond_invite(uuid,uuid,text,boolean,text),
   public.identity_open_application(uuid,text,uuid,uuid,jsonb,text),public.identity_partner_transition(uuid,uuid,text,text,jsonb,text),
   public.identity_begin_document(uuid,uuid,uuid,text,text,text,integer,uuid),public.identity_finish_document(uuid,uuid,uuid,uuid,text),
   public.identity_remove_document(uuid,uuid,uuid,text),public.identity_user_status(uuid,uuid,boolean,text,text),
   public.identity_privacy_process(uuid,uuid,text,text,text),public.identity_open_privacy(uuid,text,text) TO tailorpath_api;
 END IF;
 IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_worker') THEN
   GRANT EXECUTE ON FUNCTION public.identity_auth_erasure_state(uuid),public.identity_auth_erasure_complete(uuid),
    public.identity_audit(uuid,text,text,uuid,text,jsonb) TO tailorpath_worker;
   GRANT SELECT,UPDATE ON public.account_privacy_requests,public.verification_documents,public.organization_invitations,
    public.background_jobs TO tailorpath_worker;
   GRANT INSERT ON public.audit_logs TO tailorpath_worker;
 END IF;
END $$;
-- <<< END MIGRATION: 0010_identity_lifecycle.sql

-- >>> BEGIN MIGRATION: 0011_android_push_notifications.sql
-- A Firebase token belongs to the account currently using the installation.
-- Keep previous duplicate rows for reference, but only the newest can receive a push.
WITH duplicates AS (
  SELECT id, row_number() OVER (PARTITION BY token ORDER BY last_seen_at DESC, id DESC) AS position
  FROM public.device_tokens WHERE provider = 'fcm' AND platform = 'android' AND is_active
)
UPDATE public.device_tokens d SET is_active = false
FROM duplicates r WHERE r.id = d.id AND r.position > 1;

CREATE UNIQUE INDEX device_tokens_fcm_android_active_token
  ON public.device_tokens (token) WHERE provider = 'fcm' AND platform = 'android' AND is_active;

CREATE INDEX device_tokens_fcm_android_owner_seen
  ON public.device_tokens (user_id, last_seen_at) WHERE provider = 'fcm' AND platform = 'android' AND is_active;

CREATE FUNCTION public.android_push_allowed(p_category text, p_preferences public.notification_preferences)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, public AS $$
  SELECT p_preferences.push_enabled AND CASE p_category
    WHEN 'order' THEN p_preferences.order_updates
    WHEN 'quote' THEN p_preferences.order_updates
    WHEN 'booking' THEN p_preferences.booking_updates
    WHEN 'studio' THEN p_preferences.studio_reminders
    ELSE true
  END
$$;

CREATE FUNCTION public.queue_android_notification()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
BEGIN
  IF NEW.payload->>'marketing' = 'true' THEN RETURN NEW; END IF;
  INSERT INTO public.background_jobs (job_type, payload)
  SELECT 'notifications.android_delivery', jsonb_build_object('notificationId', NEW.id, 'deviceId', d.id)
  FROM public.device_tokens d
  JOIN public.notification_preferences p ON p.user_id = d.user_id
  WHERE d.user_id = NEW.user_id AND d.provider = 'fcm' AND d.platform = 'android' AND d.is_active
    AND d.last_seen_at > now() - interval '60 days' AND public.android_push_allowed(NEW.category, p);
  RETURN NEW;
END $$;

CREATE TRIGGER queue_android_notification
  AFTER INSERT ON public.notifications FOR EACH ROW EXECUTE FUNCTION public.queue_android_notification();

REVOKE ALL ON FUNCTION public.android_push_allowed(text,public.notification_preferences),
  public.queue_android_notification() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.device_tokens FROM anon, authenticated;

DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'tailorpath_api') THEN
    GRANT UPDATE ON public.device_tokens TO tailorpath_api;
    GRANT EXECUTE ON FUNCTION public.android_push_allowed(text,public.notification_preferences),
      public.queue_android_notification() TO tailorpath_api;
  END IF;
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'tailorpath_worker') THEN
    GRANT SELECT (id, user_id, category, created_at, read_at) ON public.notifications TO tailorpath_worker;
    GRANT SELECT (id, account_status) ON public.profiles TO tailorpath_worker;
    GRANT SELECT ON public.notification_preferences TO tailorpath_worker;
    GRANT SELECT, UPDATE (is_active) ON public.device_tokens TO tailorpath_worker;
    GRANT EXECUTE ON FUNCTION public.android_push_allowed(text,public.notification_preferences) TO tailorpath_worker;
  END IF;
END $$;
-- <<< END MIGRATION: 0011_android_push_notifications.sql
