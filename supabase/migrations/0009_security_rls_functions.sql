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
