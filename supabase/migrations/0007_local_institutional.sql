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
