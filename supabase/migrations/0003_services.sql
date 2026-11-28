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
