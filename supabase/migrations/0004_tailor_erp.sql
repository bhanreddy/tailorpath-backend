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
