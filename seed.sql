-- ============================================================================
-- TAILORPATH DEVELOPMENT & CANONICAL SYSTEM SEED DATA
-- Safe, idempotent seed script for local/staging Supabase environments.
-- NEVER run development sample partners/users in production.
-- ============================================================================

-- 1. Roles & Permissions
INSERT INTO public.roles (code, name, description, scope, is_system) VALUES
  ('customer', 'Customer', 'Standard marketplace and service booking customer', 'global', true),
  ('tailor_owner', 'Tailor / Boutique Owner', 'Owner of a TailorPath Studio organization', 'organization', true),
  ('tailor_staff', 'Tailor Staff', 'Staff member scoped to an authorized Tailor Studio', 'organization', true),
  ('vendor_owner', 'Vendor / Supplier Owner', 'Seller organization owner on TailorPath Marketplace', 'organization', true),
  ('vendor_staff', 'Vendor Staff', 'Fulfillment and inventory staff within a vendor organization', 'organization', true),
  ('technician', 'Sewing Machine Technician', 'Verified on-demand sewing machine repair specialist', 'global', true),
  ('creator', 'Creator / Trainer', 'Educational video, course, and pattern creator', 'global', true),
  ('institutional_buyer', 'Institutional Buyer', 'B2B organization procurement manager', 'organization', true),
  ('support_agent', 'Customer Support Executive', 'Support ticket and order assistance operator', 'platform_ops', true),
  ('content_moderator', 'Content Moderator', 'Reviews reported videos, comments, and reviews', 'platform_ops', true),
  ('finance_operator', 'Finance Operator', 'Manages refunds, settlements, and payment reconciliation', 'platform_ops', true),
  ('marketplace_ops', 'Marketplace Operations', 'Catalog moderation, banners, serviceable PINs, partner KYC', 'platform_ops', true),
  ('admin', 'Administrator', 'Cross-domain operational administrator', 'platform_ops', true),
  ('super_admin', 'Super Administrator', 'Platform-wide configuration and privileged governance', 'platform_ops', true)
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.permissions (code, domain, description) VALUES
  ('catalog.read', 'catalog', 'View public marketplace products'),
  ('orders.create', 'orders', 'Create marketplace orders'),
  ('orders.read.own', 'orders', 'Read own marketplace orders'),
  ('bookings.create', 'services', 'Create sewing machine service bookings'),
  ('bookings.quote.respond', 'services', 'Approve or reject repair quotes'),
  ('studio.overview.read', 'studio', 'View Tailor Studio overview metrics'),
  ('studio.customers.read', 'studio', 'View Tailor Studio customers'),
  ('studio.customers.write', 'studio', 'Create or update Tailor Studio customers'),
  ('studio.measurements.write', 'studio', 'Create or update customer measurements'),
  ('studio.orders.read', 'studio', 'Read tailoring orders'),
  ('studio.orders.write', 'studio', 'Create or transition tailoring orders'),
  ('studio.invoices.write', 'studio', 'Generate tailoring invoices'),
  ('cad.projects.read', 'cad', 'View CAD cutting projects'),
  ('cad.projects.write', 'cad', 'Create, edit, and export CAD cutting projects'),
  ('vendor.products.write', 'partner', 'Manage vendor offers and inventory'),
  ('vendor.orders.fulfill', 'partner', 'Pack and ship vendor orders'),
  ('technician.jobs.manage', 'partner', 'Accept jobs, submit inspection reports and quotes'),
  ('admin.kyc.approve', 'admin', 'Approve or reject vendor and technician KYC'),
  ('admin.catalog.moderate', 'admin', 'Approve or reject marketplace products'),
  ('admin.finance.reconcile', 'admin', 'Manage refunds, settlements, and reconciliation'),
  ('admin.settings.write', 'admin', 'Modify platform settings and feature flags')
ON CONFLICT (code) DO NOTHING;

-- Assign baseline permissions to key roles
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.id, p.id FROM public.roles r JOIN public.permissions p ON (
  (r.code = 'customer' AND p.code IN ('catalog.read', 'orders.create', 'orders.read.own', 'bookings.create', 'bookings.quote.respond')) OR
  (r.code = 'tailor_owner' AND p.code LIKE 'studio.%' OR (r.code = 'tailor_owner' AND p.code LIKE 'cad.%')) OR
  (r.code = 'tailor_staff' AND p.code IN ('studio.overview.read', 'studio.customers.read', 'studio.orders.read', 'studio.orders.write', 'cad.projects.read')) OR
  (r.code = 'vendor_owner' AND p.code IN ('vendor.products.write', 'vendor.orders.fulfill')) OR
  (r.code = 'technician' AND p.code IN ('technician.jobs.manage')) OR
  (r.code IN ('admin', 'super_admin') AND p.code IN (
    'admin.kyc.approve','admin.catalog.moderate','admin.finance.reconcile','admin.settings.write'))
)
ON CONFLICT DO NOTHING;

-- 2. Marketplace Categories & Brands
INSERT INTO public.categories (slug, name, description, icon_name, gst_rate_bps, hsn_code, sort_order) VALUES
  ('sewing-machines', 'Sewing Machines', 'Domestic, industrial lockstitch, overlock, and computerized embroidery machines', 'Cpu', 1800, '8452', 1),
  ('machine-accessories', 'Machine Accessories', 'Presser feet, rufflers, binder attachments, and tension assemblies', 'Wrench', 1800, '845290', 2),
  ('needles', 'Needles', 'Organ, Schmetz, and Groz-Beckert domestic and industrial needles', 'Sparkles', 1200, '7319', 3),
  ('threads', 'Threads & Zari', 'Spun polyester, mercerized cotton, silk, and metallic embroidery threads', 'Disc', 1200, '5401', 4),
  ('bobbins', 'Bobbins & Cases', 'Metal and plastic bobbins, rotary hooks, and bobbin cases', 'CircleDot', 1800, '845290', 5),
  ('fabrics', 'Fabrics', 'Cotton, silk, linen, crepe, georgette, and uniform suiting', 'Layers', 500, '5208', 6),
  ('linings', 'Linings & Interfacing', 'Pure cotton blouse lining, butter crepe, buckram, and fusible canvas', 'SquareStack', 500, '5208', 7),
  ('zippers', 'Zippers & Fasteners', 'Invisible, brass, nylon coil zippers, hooks, and snap buttons', 'GripVertical', 1200, '9607', 8),
  ('buttons', 'Buttons & Closures', 'Mother of pearl, wooden, shank, and covered kurta buttons', 'Circle', 1200, '9606', 9),
  ('stones-kundans', 'Stones & Kundans', 'Aari work beads, zardosi, kundan stones, and sequin packs', 'Gem', 1200, '7018', 10),
  ('embroidery-materials', 'Embroidery Materials', 'Aari frames, hoops, stabilizer backing, and needlework kits', 'Palette', 1200, '5810', 11),
  ('sewing-tables', 'Machine Tables & Stands', 'Heavy-duty laminated tables, pedal stands, and servo stands', 'Table', 1800, '845240', 12),
  ('oils-sprays', 'Oils & Sprays', 'White sewing machine oil, silicone thread lube, and stain removers', 'Droplet', 1800, '2710', 13),
  ('scissors', 'Tailoring Scissors', 'Forged steel fabric shears, pinking shears, and thread nippers', 'Scissors', 1200, '8213', 14),
  ('measurement-equipment', 'Measurement Tools', 'Fiberglass tapes, French curves, armhole scales, and chalk wheels', 'Ruler', 1200, '9017', 15),
  ('craft-supplies', 'Craft & Pattern Supplies', 'Brown kraft pattern paper, tracing wheels, and pins', 'Package', 1200, '4804', 16),
  ('spare-parts', 'Spare Parts', 'Servo motors, belts, timing gears, feed dogs, and LED lamps', 'Settings', 1800, '845290', 17),
  ('tailoring-equipment', 'Professional Equipment', 'Steam irons, vacuum pressing tables, and rotary fabric cutters', 'Zap', 1800, '8516', 18)
ON CONFLICT (slug) DO NOTHING;

INSERT INTO public.brands (slug, name, is_verified) VALUES
  ('juki', 'Juki', true),
  ('brother', 'Brother', true),
  ('usha-janome', 'Usha Janome', true),
  ('singer', 'Singer', true),
  ('jack', 'Jack', true),
  ('organ-needles', 'Organ Needles', true),
  ('schmetz', 'Schmetz', true),
  ('vardhman', 'Vardhman Threads', true),
  ('coats', 'Coats', true),
  ('kai-scissors', 'Kai Scissors', true)
ON CONFLICT (slug) DO NOTHING;

-- 3. Service Categories, Services & Configurable Price Rules (₹50 Inspection Baseline)
INSERT INTO public.service_categories (slug, name, description, icon_name, sort_order) VALUES
  ('machine-inspection', 'Machine Inspection', 'Full mechanical & electrical diagnostic inspection at your doorstep', 'SearchCheck', 1),
  ('general-servicing', 'General Servicing', 'Deep cleaning, lint removal, oiling, timing calibration, and tension tuning', 'Wrench', 2),
  ('domestic-repair', 'Domestic Machine Repair', 'Feed dog, bobbin timing, stitch skipping, and pedal fixes for home models', 'Home', 3),
  ('industrial-repair', 'Industrial Machine Repair', 'High-speed lockstitch, overlock, flatlock, and bartack repairs', 'Factory', 4),
  ('embroidery-repair', 'Embroidery Machine Repair', 'Multi-needle and computerized embroidery head calibration & sensors', 'Sparkles', 5),
  ('motor-replacement', 'Motor Replacement', 'Energy-saving direct-drive servo motor and clutch motor upgrades', 'Gauge', 6),
  ('electrical-repair', 'Electrical & PCB Repair', 'Foot controller, wiring harness, LED light, and board diagnostics', 'Zap', 7),
  ('parts-replacement', 'Genuine Parts Replacement', 'Rotary hook, needle bar, belt, and gear replacements with warranty', 'Cog', 8),
  ('installation', 'Machine Installation', 'Table assembly, motor setup, threading demo, and test stitching', 'PackageCheck', 9),
  ('preventive-maintenance', 'Workshop AMC & Maintenance', 'Scheduled preventive servicing for boutiques and tailoring units', 'ShieldCheck', 10)
ON CONFLICT (slug) DO NOTHING;

INSERT INTO public.services (category_id, slug, name, description, machine_class, estimated_duration_mins, warranty_days)
SELECT sc.id, v.slug, v.name, v.description, v.machine_class, v.duration_mins, v.warranty_days
FROM (VALUES
  ('machine-inspection', 'doorstep-machine-inspection', 'Doorstep Sewing Machine Inspection', 'Certified technician inspects stitch quality, timing, motor load, and shares an itemized repair quote before work begins.', 'all', 30, 0),
  ('general-servicing', 'domestic-full-servicing', 'Complete Domestic Machine Servicing', 'Internal lint cleanup, oil bath, needle bar alignment, bobbin tension calibration, and test run.', 'domestic', 60, 30),
  ('industrial-repair', 'industrial-lockstitch-overhaul', 'Industrial Lockstitch Timing & Overhaul', 'Hook timing synchronization, oil pump check, feed dog calibration, and noise reduction.', 'industrial', 90, 45),
  ('motor-replacement', 'servo-motor-upgrade', 'Clutch to Energy-Saving Servo Upgrade', 'Replace noisy clutch motor with silent speed-controlled servo motor.', 'industrial', 75, 90)
) AS v(cat_slug, slug, name, description, machine_class, duration_mins, warranty_days)
JOIN public.service_categories sc ON sc.slug = v.cat_slug
ON CONFLICT (slug) DO NOTHING;

-- Default ₹50 (5000 paise) inspection fee as configurable rule (never hardcoded in app logic)
INSERT INTO public.service_price_rules (id, service_id, category_id, city, machine_class, inspection_fee_minor, base_service_charge_minor, currency, gst_rate_bps, priority, is_active)
SELECT
  '11111111-1111-4111-8111-111111111001'::uuid,
  NULL,
  NULL,
  NULL,
  'all',
  5000,
  24900,
  'INR',
  1800,
  1000,
  true
ON CONFLICT (id) DO NOTHING;

-- 4. Garment Types & Measurement Templates
INSERT INTO public.garment_types (code, name, category, default_base_price_minor) VALUES
  ('blouse', 'Women''s Blouse', 'womens', 85000),
  ('kurti', 'Kurti / Kameez', 'womens', 95000),
  ('salwar', 'Salwar / Churidar', 'womens', 65000),
  ('lehenga', 'Lehenga & Choli', 'womens', 350000),
  ('shirt', 'Tailored Formal Shirt', 'mens', 75000),
  ('trouser', 'Formal Trouser', 'mens', 90000),
  ('uniform_set', 'School / Institutional Uniform Set', 'uniform', 60000)
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.measurement_templates (id, tailor_business_id, garment_type_id, name, fields, unit, is_system)
SELECT
  '22222222-2222-4222-8222-222222222001'::uuid,
  NULL,
  gt.id,
  'Standard Indian Saree Blouse',
  '[
    {"key": "blouse_length", "label": "Blouse Length", "min": 11, "max": 20, "required": true},
    {"key": "upper_chest", "label": "Upper Chest", "min": 28, "max": 52, "required": true},
    {"key": "full_bust", "label": "Full Bust", "min": 28, "max": 54, "required": true},
    {"key": "waist", "label": "Waist", "min": 22, "max": 48, "required": true},
    {"key": "shoulder", "label": "Shoulder", "min": 12, "max": 19, "required": true},
    {"key": "armhole", "label": "Armhole", "min": 13, "max": 24, "required": true},
    {"key": "sleeve_length", "label": "Sleeve Length", "min": 3, "max": 24, "required": true},
    {"key": "sleeve_round", "label": "Sleeve Round", "min": 8, "max": 20, "required": true},
    {"key": "front_neck_depth", "label": "Front Neck Depth", "min": 4, "max": 10, "required": true},
    {"key": "back_neck_depth", "label": "Back Neck Depth", "min": 3, "max": 13, "required": true},
    {"key": "apex_point", "label": "Shoulder to Apex", "min": 8, "max": 14, "required": true}
  ]'::jsonb,
  'in',
  true
FROM public.garment_types gt WHERE gt.code = 'blouse'
ON CONFLICT (id) DO NOTHING;

-- 5. CAD Parametric Templates & Reference Validation Cases
INSERT INTO public.pattern_templates (id, code, name, garment_category, description) VALUES
  ('33333333-3333-4333-8333-333333333001'::uuid, 'princess_blouse_v1', 'Princess Cut Saree Blouse', 'blouse', 'Classic front-open or back-open princess cut blouse with calibrated armhole, bust ease, and waist shaping.'),
  ('33333333-3333-4333-8333-333333333002'::uuid, 'straight_kurti_v1', 'Straight Cut Kurti', 'kurti', 'Everyday tailored straight kurti with configurable bust/hip ease, side slits, and sleeve draft.'),
  ('33333333-3333-4333-8333-333333333003'::uuid, 'basic_sleeve_v1', 'Calibrated Set-in Sleeve', 'sleeve', 'Balanced sleeve cap height calculated from armhole circumference and bicep width.'),
  ('33333333-3333-4333-8333-333333333004'::uuid, 'classic_shirt_v1', 'Tailored Formal Shirt', 'shirt', 'Experimental multi-piece formal shirt block requiring master-cutter sign-off before verified badge.')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.pattern_template_versions (id, template_id, version_number, verification_status, canonical_unit, formula_spec_version, default_seam_allowance_mm, piece_definitions, verified_by_pattern_maker, verified_at) VALUES
  ('44444444-4444-4444-8444-444444444001'::uuid, '33333333-3333-4333-8333-333333333001'::uuid, 1, 'experimental', 'cm', 'tp-blouse-1.0.0', 12, '["front_center", "front_side_princess", "back_panel", "sleeve"]'::jsonb, NULL, NULL),
  ('44444444-4444-4444-8444-444444444002'::uuid, '33333333-3333-4333-8333-333333333002'::uuid, 1, 'experimental', 'cm', 'tp-kurti-1.0.0', 15, '["front_bodice", "back_bodice", "sleeve"]'::jsonb, NULL, NULL),
  ('44444444-4444-4444-8444-444444444003'::uuid, '33333333-3333-4333-8333-333333333003'::uuid, 1, 'experimental', 'cm', 'tp-sleeve-1.0.0', 12, '["sleeve"]'::jsonb, NULL, NULL),
  ('44444444-4444-4444-8444-444444444004'::uuid, '33333333-3333-4333-8333-333333333004'::uuid, 1, 'experimental', 'cm', 'tp-shirt-0.9.0-exp', 12, '["front", "back", "yoke", "sleeve", "collar"]'::jsonb, NULL, NULL)
ON CONFLICT (template_id, version_number) DO NOTHING;

INSERT INTO public.pattern_parameters (template_version_id, param_key, label, canonical_unit, min_value, max_value, default_value, step_value, sort_order) VALUES
  ('44444444-4444-4444-8444-444444444001'::uuid, 'bust_cm', 'Full Bust', 'cm', 70.0, 140.0, 91.5, 0.5, 1),
  ('44444444-4444-4444-8444-444444444001'::uuid, 'waist_cm', 'Waist', 'cm', 56.0, 130.0, 76.0, 0.5, 2),
  ('44444444-4444-4444-8444-444444444001'::uuid, 'shoulder_cm', 'Shoulder Width', 'cm', 30.0, 50.0, 37.0, 0.5, 3),
  ('44444444-4444-4444-8444-444444444001'::uuid, 'length_cm', 'Blouse Length', 'cm', 28.0, 52.0, 37.0, 0.5, 4),
  ('44444444-4444-4444-8444-444444444001'::uuid, 'armhole_cm', 'Armhole Circumference', 'cm', 32.0, 60.0, 41.0, 0.5, 5),
  ('44444444-4444-4444-8444-444444444001'::uuid, 'sleeve_length_cm', 'Sleeve Length', 'cm', 8.0, 62.0, 23.0, 0.5, 6),
  ('44444444-4444-4444-8444-444444444001'::uuid, 'apex_cm', 'Shoulder to Apex', 'cm', 19.0, 36.0, 25.5, 0.5, 7)
ON CONFLICT (template_version_id, param_key) DO NOTHING;

INSERT INTO public.cad_validation_cases (id, template_version_id, case_name, input_measurements_cm, expected_dimensions_cm, tolerance_cm, supplied_by) VALUES
  ('55555555-5555-4555-8555-555555555001'::uuid, '44444444-4444-4444-8444-444444444001'::uuid, 'Size 36 Standard Princess Blouse', '{"bust_cm": 91.5, "waist_cm": 76.0, "shoulder_cm": 37.0, "length_cm": 37.0, "armhole_cm": 41.0, "sleeve_length_cm": 23.0, "apex_cm": 25.5}'::jsonb, '{"quarter_bust_with_ease_cm": 24.13, "quarter_waist_cm": 19.0, "armhole_depth_cm": 16.4}'::jsonb, 0.15, 'Legacy arithmetic fixture (unreviewed)')
ON CONFLICT (id) DO NOTHING;

-- 6. Commission Rules, Subscription Plans, Pattern Licenses, Feature Flags & Settings
INSERT INTO public.commission_rules (id, domain, category_id, rate_bps, flat_fee_minor, is_active) VALUES
  ('66666666-6666-4666-8666-666666666001'::uuid, 'marketplace', NULL, 800, 0, true),
  ('66666666-6666-4666-8666-666666666002'::uuid, 'service', NULL, 1500, 0, true),
  ('66666666-6666-4666-8666-666666666003'::uuid, 'academy', NULL, 2000, 0, true)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.pattern_licenses (code, name, allows_commercial_garment_sales, allows_resale_of_pattern_file, terms_text) VALUES
  ('commercial-boutique', 'Boutique Commercial License', true, false, 'Allows unlimited physical garment production and sales; prohibits redistribution or resale of digital CAD files.')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.subscription_plans (code, name, target_persona, billing_interval, price_minor, features) VALUES
  ('studio-starter-free', 'Studio Starter', 'tailor_studio', 'monthly', 0, '["Up to 50 customers", "Digital order book", "Experimental CAD preview"]'::jsonb),
  ('studio-pro-monthly', 'TailorPath Studio Pro', 'tailor_studio', 'monthly', 49900, '["Unlimited customers & staff", "Verified CAD PDF/SVG exports", "WhatsApp invoice sharing", "Inventory & expense reports"]'::jsonb)
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.feature_flags (key, description, is_enabled, rollout_percentage) VALUES
  ('cad.pdf_tiled_export', 'Enable true-scale A4 tiled PDF export queue', true, 100),
  ('marketplace.cod_enabled', 'Allow Cash on Delivery on eligible PINs and offers', true, 100),
  ('academy.iap_enabled', 'Enable Apple/Google Play Billing for paid courses and patterns', false, 0)
ON CONFLICT (key) DO NOTHING;

INSERT INTO public.application_settings (key, value, description, is_public) VALUES
  ('service.default_inspection_fee', '{"amountMinor": 5000, "currency": "INR"}'::jsonb, 'Baseline inspection visit fee shown when no city/brand override applies', true),
  ('checkout.reservation_ttl_minutes', '{"minutes": 15}'::jsonb, 'Inventory reservation hold window during online payment checkout', false),
  ('supported_languages', '["en", "kn", "te", "hi"]'::jsonb, 'Officially configured application localization bundles', true)
ON CONFLICT (key) DO NOTHING;
