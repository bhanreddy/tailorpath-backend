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
