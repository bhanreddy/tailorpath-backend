-- Legacy Supabase projects can grant access to newly created public objects by default.
-- Express owns domain authorization. Preserve only the existing direct read and RLS helper grants.
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON SEQUENCES FROM anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM anon, authenticated;
ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC, anon, authenticated;

DO $$
DECLARE
  object record;
  server_role text;
BEGIN
  -- Preserve server-side access to helpers that previously inherited PUBLIC EXECUTE.
  FOREACH server_role IN ARRAY ARRAY['tailorpath_api','tailorpath_worker'] LOOP
    IF EXISTS (SELECT FROM pg_roles WHERE rolname=server_role) THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION public.generate_business_code(text),
        public.geo_distance_meters(double precision,double precision,double precision,double precision),
        public.app_current_user_id(),public.market_category_is_public(uuid) TO %I',server_role);
    END IF;
  END LOOP;

  FOR object IN
    SELECT c.relname,c.relkind
    FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname='public' AND c.relkind IN ('r','p','v','m','S','f')
      AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid='pg_class'::regclass AND d.objid=c.oid AND d.deptype='e')
  LOOP
    EXECUTE format('REVOKE ALL ON %s public.%I FROM PUBLIC, anon, authenticated',
      CASE WHEN object.relkind='S' THEN 'SEQUENCE' ELSE 'TABLE' END,object.relname);
  END LOOP;

  FOR object IN
    SELECT p.proname,pg_get_function_identity_arguments(p.oid) AS arguments
    FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public'
      AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid='pg_proc'::regclass AND d.objid=p.oid AND d.deptype='e')
  LOOP
    EXECUTE format('REVOKE EXECUTE ON ROUTINE public.%I(%s) FROM PUBLIC, anon, authenticated',object.proname,object.arguments);
  END LOOP;
END $$;

GRANT SELECT ON public.garment_types,public.pattern_parameters,public.pattern_templates,
 public.service_categories,public.service_price_rules,public.services TO anon,authenticated;
GRANT SELECT ON public.conversation_participants,public.conversations,public.messages,
 public.notifications,public.order_items,public.orders,public.vendor_orders TO authenticated;
GRANT SELECT (id,category_id,brand_id,slug,title,moderation_status,deleted_at) ON public.products TO anon,authenticated;
GRANT SELECT (id,product_id,title,is_active) ON public.product_variants TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.market_category_is_public(uuid) TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.app_current_user_id(),public.app_has_role(uuid,text),
 public.app_is_org_member(uuid,uuid) TO authenticated;
