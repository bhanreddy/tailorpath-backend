-- Digital commerce is independent of the physical order and payment workflows.
-- Legacy Academy records retain their IDs and data. Legacy receipts cannot establish access.
DO $$
DECLARE table_name text;
BEGIN
  FOREACH table_name IN ARRAY ARRAY[
    'courses', 'course_modules', 'course_lessons', 'course_enrollments', 'lesson_progress',
    'pattern_licenses', 'marketplace_patterns', 'pattern_purchases', 'content_entitlements',
    'subscription_plans', 'subscriptions'
  ] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', table_name);
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated', table_name);
  END LOOP;

  IF to_regclass('storage.objects') IS NOT NULL THEN
    CREATE POLICY digital_assets_server_only ON storage.objects AS RESTRICTIVE
      FOR ALL TO anon, authenticated
      USING (bucket_id NOT IN ('course-assets', 'purchased-patterns'))
      WITH CHECK (bucket_id NOT IN ('course-assets', 'purchased-patterns'));
    UPDATE storage.buckets SET public = false WHERE id IN ('course-assets', 'purchased-patterns');
  END IF;
END $$;

CREATE TABLE public.digital_products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE CHECK (code ~ '^[a-z0-9][a-z0-9_-]{2,79}$'),
  kind text NOT NULL CHECK (kind IN ('course', 'course_bundle', 'pattern', 'pattern_bundle', 'membership', 'capability')),
  label text NOT NULL CHECK (char_length(trim(label)) BETWEEN 1 AND 160),
  active boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.digital_resources (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  course_id uuid UNIQUE REFERENCES public.courses(id) ON DELETE RESTRICT,
  pattern_id uuid UNIQUE REFERENCES public.marketplace_patterns(id) ON DELETE RESTRICT,
  capability text UNIQUE CHECK (capability ~ '^[a-z][a-z0-9_.]{2,79}$'),
  CHECK (num_nonnulls(course_id, pattern_id, capability) = 1),
  CHECK (id = coalesce(course_id, pattern_id, id))
);

CREATE TABLE public.digital_product_resources (
  product_id uuid NOT NULL REFERENCES public.digital_products(id) ON DELETE RESTRICT,
  resource_id uuid NOT NULL REFERENCES public.digital_resources(id) ON DELETE RESTRICT,
  PRIMARY KEY (product_id, resource_id)
);

CREATE TABLE public.digital_store_skus (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES public.digital_products(id) ON DELETE RESTRICT,
  project_id text NOT NULL CHECK (project_id ~ '^proj[a-zA-Z0-9_-]+$'),
  environment text NOT NULL CHECK (environment IN ('sandbox', 'production')),
  store text NOT NULL CHECK (store IN ('app_store', 'play_store')),
  provider_app_id text NOT NULL CHECK (provider_app_id ~ '^app[a-zA-Z0-9_-]+$'),
  provider_product_id text NOT NULL CHECK (provider_product_id ~ '^prod[a-zA-Z0-9_-]+$'),
  store_sku text NOT NULL CHECK (char_length(store_sku) BETWEEN 1 AND 200),
  base_plan text CHECK (base_plan IS NULL OR (store = 'play_store' AND base_plan ~ '^[a-z0-9-]{1,63}$')),
  subscription_group text CHECK (subscription_group IS NULL OR (store = 'app_store' AND char_length(subscription_group) BETWEEN 1 AND 255)),
  config_version integer NOT NULL DEFAULT 1 CHECK (config_version > 0),
  sale_enabled boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (project_id, environment, provider_product_id),
  UNIQUE NULLS NOT DISTINCT (project_id, environment, provider_app_id, store_sku, base_plan)
);
CREATE INDEX digital_store_skus_product_idx ON public.digital_store_skus(product_id, project_id, environment, store);

CREATE TABLE public.digital_sku_storefronts (
  sku_id uuid NOT NULL REFERENCES public.digital_store_skus(id) ON DELETE RESTRICT,
  country text NOT NULL CHECK (country ~ '^[A-Z]{2}$'),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  PRIMARY KEY (sku_id, country)
);

CREATE TABLE public.digital_billing_accounts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  project_id text NOT NULL CHECK (project_id ~ '^proj[a-zA-Z0-9_-]+$'),
  environment text NOT NULL CHECK (environment IN ('sandbox', 'production')),
  last_snapshot_started_at timestamptz,
  next_manual_at timestamptz NOT NULL DEFAULT '-infinity',
  next_refresh_at timestamptz NOT NULL DEFAULT now() + interval '5 minutes',
  refresh_until timestamptz NOT NULL DEFAULT now() + interval '2 days',
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, project_id, environment)
);
CREATE INDEX digital_accounts_refresh_idx ON public.digital_billing_accounts(project_id, environment, next_refresh_at);

CREATE TABLE public.digital_billing_events (
  project_id text NOT NULL,
  environment text NOT NULL CHECK (environment IN ('sandbox', 'production')),
  provider_event_id text NOT NULL CHECK (char_length(provider_event_id) BETWEEN 1 AND 255),
  event_type text NOT NULL CHECK (char_length(event_type) BETWEEN 1 AND 80),
  payload_sha256 text NOT NULL CHECK (payload_sha256 ~ '^[a-f0-9]{64}$'),
  received_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (project_id, environment, provider_event_id)
);

CREATE TABLE public.digital_store_records (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  billing_account_id uuid NOT NULL REFERENCES public.digital_billing_accounts(id) ON DELETE RESTRICT,
  sku_id uuid NOT NULL REFERENCES public.digital_store_skus(id) ON DELETE RESTRICT,
  project_id text NOT NULL,
  environment text NOT NULL,
  store text NOT NULL CHECK (store IN ('app_store', 'play_store')),
  kind text NOT NULL CHECK (kind IN ('purchase', 'subscription')),
  provider_record_id text NOT NULL CHECK (char_length(provider_record_id) BETWEEN 1 AND 255),
  store_transaction_id text NOT NULL CHECK (char_length(store_transaction_id) BETWEEN 1 AND 255),
  status text NOT NULL CHECK (char_length(status) BETWEEN 1 AND 80),
  auto_renewal text CHECK (char_length(auto_renewal) BETWEEN 1 AND 80),
  accessible boolean NOT NULL,
  starts_at timestamptz NOT NULL,
  ends_at timestamptz,
  verified_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (kind = 'purchase' OR NOT accessible OR ends_at IS NOT NULL),
  UNIQUE (project_id, environment, store, kind, provider_record_id)
);
CREATE UNIQUE INDEX digital_store_purchase_transaction_uniq
  ON public.digital_store_records(environment, store, store_transaction_id) WHERE kind = 'purchase';
-- Subscription IDs can change on a product switch. A store transaction still has a single owner.
CREATE TABLE public.digital_subscription_transactions (
  environment text NOT NULL,
  store text NOT NULL CHECK (store IN ('app_store', 'play_store')),
  store_transaction_id text NOT NULL,
  billing_account_id uuid NOT NULL REFERENCES public.digital_billing_accounts(id) ON DELETE RESTRICT,
  PRIMARY KEY (environment, store, store_transaction_id)
);
CREATE INDEX digital_store_records_account_idx ON public.digital_store_records(billing_account_id, kind, id);

CREATE TABLE public.digital_access_grants (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  resource_id uuid NOT NULL REFERENCES public.digital_resources(id) ON DELETE RESTRICT,
  source text NOT NULL CHECK (source IN ('free', 'promotion', 'organization', 'admin')),
  source_ref uuid NOT NULL,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE RESTRICT,
  starts_at timestamptz NOT NULL DEFAULT now(),
  ends_at timestamptz CHECK (ends_at > starts_at),
  revoked_at timestamptz,
  revocation_reason text CHECK (char_length(trim(revocation_reason)) BETWEEN 1 AND 500),
  reason text NOT NULL CHECK (char_length(trim(reason)) BETWEEN 1 AND 500),
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((source = 'organization') = (organization_id IS NOT NULL)),
  CHECK ((revoked_at IS NULL) = (revocation_reason IS NULL)),
  UNIQUE (user_id, resource_id, source, source_ref)
);

CREATE FUNCTION public.digital_audit_grant() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'Digital grant history must be retained.' USING ERRCODE = '23514';
  END IF;
  IF TG_OP = 'UPDATE' AND (
    OLD.revoked_at IS NOT NULL OR NEW.revoked_at IS NULL OR
    (to_jsonb(NEW) - ARRAY['revoked_at', 'revocation_reason']) <> (to_jsonb(OLD) - ARRAY['revoked_at', 'revocation_reason'])
  ) THEN
    RAISE EXCEPTION 'A digital grant can only be revoked once.' USING ERRCODE = '23514';
  END IF;
  PERFORM public.identity_audit(NULL,
    CASE WHEN TG_OP = 'INSERT' THEN 'digital.access.granted' ELSE 'digital.access.revoked' END,
    'digital_access_grant', NEW.id, NULL,
    jsonb_build_object('source', NEW.source, 'resourceId', NEW.resource_id, 'databaseRole', session_user,
      'reason', coalesce(NEW.revocation_reason, NEW.reason)));
  RETURN NEW;
END $$;

CREATE TRIGGER digital_grant_history BEFORE INSERT OR UPDATE OR DELETE ON public.digital_access_grants
  FOR EACH ROW EXECUTE FUNCTION public.digital_audit_grant();

-- A mapped SKU cannot be reused for a different product or benefit. Set sale_enabled=false to retire it.
CREATE FUNCTION public.digital_guard_catalog() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
DECLARE product_key uuid;
BEGIN
  IF TG_TABLE_NAME = 'digital_products' THEN
    IF NEW.kind IS DISTINCT FROM OLD.kind THEN
      RAISE EXCEPTION 'Digital product kind is immutable.' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  ELSIF TG_TABLE_NAME = 'digital_store_skus' THEN
    IF TG_OP = 'DELETE' THEN
      RAISE EXCEPTION 'Digital SKU mappings must be retained.' USING ERRCODE = '23514';
    ELSIF TG_OP = 'UPDATE' THEN
      IF (to_jsonb(NEW) - ARRAY['sale_enabled', 'config_version']) <> (to_jsonb(OLD) - ARRAY['sale_enabled', 'config_version'])
        OR NEW.config_version < OLD.config_version THEN
        RAISE EXCEPTION 'Digital SKU identity is immutable.' USING ERRCODE = '23514';
      END IF;
    ELSE
      PERFORM 1 FROM public.digital_products WHERE id = NEW.product_id FOR UPDATE;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    RAISE EXCEPTION 'Replace digital product resources before mapping a SKU.' USING ERRCODE = '23514';
  END IF;
  product_key := CASE WHEN TG_OP = 'DELETE' THEN OLD.product_id ELSE NEW.product_id END;
  PERFORM 1 FROM public.digital_products WHERE id = product_key FOR UPDATE;
  IF EXISTS (SELECT 1 FROM public.digital_store_skus WHERE product_id = product_key) THEN
    RAISE EXCEPTION 'Resources of a mapped digital product are immutable.' USING ERRCODE = '23514';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER digital_product_kind_immutable BEFORE UPDATE ON public.digital_products
  FOR EACH ROW EXECUTE FUNCTION public.digital_guard_catalog();
CREATE TRIGGER digital_resource_identity_immutable BEFORE UPDATE ON public.digital_resources
  FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();
CREATE TRIGGER digital_sku_identity_immutable BEFORE INSERT OR UPDATE OR DELETE ON public.digital_store_skus
  FOR EACH ROW EXECUTE FUNCTION public.digital_guard_catalog();
CREATE TRIGGER digital_sku_resources_immutable BEFORE INSERT OR UPDATE OR DELETE ON public.digital_product_resources
  FOR EACH ROW EXECUTE FUNCTION public.digital_guard_catalog();

CREATE FUNCTION public.digital_course_product(p_product uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.digital_products p
    JOIN public.digital_product_resources pr ON pr.product_id = p.id
    JOIN public.digital_resources r ON r.id = pr.resource_id
    WHERE p.id = p_product AND p.kind IN ('course', 'course_bundle', 'membership')
    GROUP BY p.kind
    HAVING bool_and(r.course_id IS NOT NULL) AND (p.kind <> 'course' OR count(*) = 1)
  )
$$;

CREATE FUNCTION public.digital_product_offer(p_product uuid, p_project text, p_environment text, p_store text, p_app text, p_country text)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
  SELECT jsonb_build_object('id', p.id, 'label', p.label, 'kind', p.kind, 'offer', (
    SELECT jsonb_build_object('store', s.store, 'sku', s.store_sku, 'basePlan', s.base_plan,
      'subscriptionGroup', s.subscription_group, 'currency', f.currency, 'configurationVersion', s.config_version,
      'providerProductId', s.provider_product_id, 'providerAppId', s.provider_app_id)
    FROM public.digital_store_skus s
    JOIN public.digital_sku_storefronts f ON f.sku_id = s.id AND f.country = p_country
    WHERE s.product_id = p.id AND s.project_id = p_project AND s.environment = p_environment
      AND s.store = p_store AND s.provider_app_id = p_app AND s.sale_enabled AND public.digital_course_product(p.id)
      AND NOT EXISTS (
        SELECT 1 FROM public.digital_product_resources pr JOIN public.courses c ON c.id = pr.resource_id
        WHERE pr.product_id = p.id AND c.moderation_status <> 'published'
      )
    ORDER BY s.config_version DESC, s.id LIMIT 1
  ))
  FROM public.digital_products p WHERE p.id = p_product AND p.active
$$;

CREATE FUNCTION public.digital_begin_billing(p_user uuid, p_project text, p_environment text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE billing_id uuid;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_user AND account_status = 'active') THEN
    RAISE EXCEPTION 'Account is unavailable.' USING ERRCODE = '42501';
  END IF;
  INSERT INTO public.digital_billing_accounts(user_id, project_id, environment)
  VALUES (p_user, p_project, p_environment)
  ON CONFLICT (user_id, project_id, environment)
    DO UPDATE SET refresh_until = greatest(digital_billing_accounts.refresh_until, now() + interval '2 days'),
      next_refresh_at = least(digital_billing_accounts.next_refresh_at, now() + interval '5 minutes')
  RETURNING id INTO billing_id;
  RETURN billing_id;
END $$;

CREATE FUNCTION public.digital_queue_refresh(p_user uuid, p_project text, p_environment text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE billing_id uuid;
BEGIN
  UPDATE public.digital_billing_accounts SET next_manual_at = now() + interval '1 minute'
  WHERE user_id = p_user AND project_id = p_project AND environment = p_environment AND next_manual_at <= now()
    AND EXISTS (SELECT 1 FROM public.profiles WHERE id = p_user AND account_status = 'active')
  RETURNING id INTO billing_id;
  IF billing_id IS NULL THEN RETURN false; END IF;
  INSERT INTO public.background_jobs(job_type, payload, priority)
  VALUES ('digital.reconcile', jsonb_build_object('billingAccountId', billing_id), 60);
  RETURN true;
END $$;

CREATE FUNCTION public.digital_receive_event(
  p_project text, p_environment text, p_event text, p_type text, p_hash text, p_accounts uuid[]
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
BEGIN
  INSERT INTO public.digital_billing_events(project_id, environment, provider_event_id, event_type, payload_sha256)
  VALUES (p_project, p_environment, p_event, p_type, p_hash) ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN RETURN false; END IF;
  INSERT INTO public.background_jobs(job_type, payload, priority)
  SELECT 'digital.reconcile', jsonb_build_object('billingAccountId', a.id, 'eventId', p_event), 75
  FROM public.digital_billing_accounts a
  WHERE a.id = ANY(p_accounts) AND a.project_id = p_project AND a.environment = p_environment;
  RETURN true;
END $$;

CREATE FUNCTION public.digital_schedule_reconciliation(p_project text, p_environment text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE scheduled integer;
BEGIN
  WITH due AS (
    SELECT a.id FROM public.digital_billing_accounts a
    JOIN public.profiles p ON p.id = a.user_id AND p.account_status = 'active'
    WHERE a.project_id = p_project AND a.environment = p_environment AND a.next_refresh_at <= now()
      AND (a.refresh_until > now() OR EXISTS (
        SELECT 1 FROM public.digital_store_records r WHERE r.billing_account_id = a.id
          AND r.accessible AND (r.ends_at IS NULL OR r.ends_at > now())
      ))
    ORDER BY a.next_refresh_at, a.id LIMIT 15 FOR UPDATE OF a SKIP LOCKED
  ), rescheduled AS (
    UPDATE public.digital_billing_accounts a SET next_refresh_at = now() + interval '1 hour'
    FROM due WHERE a.id = due.id RETURNING a.id
  )
  INSERT INTO public.background_jobs(job_type, payload, priority, max_attempts)
  SELECT 'digital.reconcile', jsonb_build_object('billingAccountId', id), 30, 4 FROM rescheduled;
  GET DIAGNOSTICS scheduled = ROW_COUNT;
  RETURN scheduled;
END $$;

CREATE FUNCTION public.digital_snapshot_request(p_id uuid, p_project text, p_environment text) RETURNS text
LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
  SELECT clock_timestamp()::text
  FROM public.digital_billing_accounts WHERE id = p_id AND project_id = p_project AND environment = p_environment
$$;

CREATE FUNCTION public.digital_snapshot_skus(p_project text, p_environment text, p_products text[])
RETURNS TABLE("productId" text, "appId" text, store text, sku text, "basePlan" text, recurring boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
  SELECT s.provider_product_id, s.provider_app_id, s.store, s.store_sku, s.base_plan, p.kind = 'membership'
  FROM public.digital_store_skus s JOIN public.digital_products p ON p.id = s.product_id
  WHERE s.project_id = p_project AND s.environment = p_environment AND s.provider_product_id = ANY(p_products)
    AND public.digital_course_product(p.id)
$$;

CREATE FUNCTION public.digital_apply_snapshot(p_account uuid, p_observed timestamptz, p_entries jsonb, p_request text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE account public.digital_billing_accounts;
DECLARE entry record;
DECLARE sku public.digital_store_skus;
DECLARE previous public.digital_store_records;
DECLARE updated_id uuid;
DECLARE eligible_ids uuid[] := '{}';
DECLARE has_records boolean := false;
BEGIN
  SELECT * INTO account FROM public.digital_billing_accounts WHERE id = p_account FOR UPDATE;
  IF NOT FOUND OR p_observed IS NULL OR p_observed > clock_timestamp()
    OR p_observed <= account.last_snapshot_started_at THEN RETURN false;
  END IF;

  FOR entry IN SELECT * FROM jsonb_to_recordset(p_entries) AS e(
    kind text, store text, "productId" text, "recordId" text, "storeTransactionId" text,
    "customerId" uuid, "originalCustomerId" uuid, environment text, ownership text, "appId" text, status text,
    accessible boolean, "startsAt" timestamptz, "endsAt" timestamptz, "autoRenewal" text
  ) ORDER BY store, kind, "storeTransactionId"
  LOOP
    IF entry."customerId" IS DISTINCT FROM account.id OR entry."originalCustomerId" IS DISTINCT FROM account.id
      OR entry.environment IS DISTINCT FROM account.environment OR entry.ownership IS DISTINCT FROM 'purchased' THEN
      CONTINUE;
    END IF;

    SELECT s.* INTO sku FROM public.digital_store_skus s JOIN public.digital_products p ON p.id = s.product_id
    WHERE s.project_id = account.project_id AND s.environment = account.environment
      AND s.provider_product_id = entry."productId" AND s.store = entry.store AND s.provider_app_id = entry."appId"
      AND (entry.kind = 'subscription') = (p.kind = 'membership')
      AND public.digital_course_product(p.id);
    IF NOT FOUND THEN CONTINUE; END IF;

    -- Serialize by store transaction before resolving global ownership.
    PERFORM pg_advisory_xact_lock(hashtextextended(account.environment || ':' || entry.store || ':' || entry.kind || ':' || entry."storeTransactionId", 0));
    IF entry.kind = 'subscription' THEN
      INSERT INTO public.digital_subscription_transactions(environment, store, store_transaction_id, billing_account_id)
      VALUES (account.environment, entry.store, entry."storeTransactionId", account.id) ON CONFLICT DO NOTHING;
      IF NOT EXISTS (
        SELECT 1 FROM public.digital_subscription_transactions
        WHERE environment = account.environment AND store = entry.store
          AND store_transaction_id = entry."storeTransactionId" AND billing_account_id = account.id
      ) THEN CONTINUE; END IF;
    ELSE
      IF EXISTS (
        SELECT 1 FROM public.digital_store_records r
        WHERE r.environment = account.environment AND r.store = entry.store AND r.kind = 'purchase'
          AND r.store_transaction_id = entry."storeTransactionId" AND
          (r.billing_account_id, r.provider_record_id) <> (account.id, entry."recordId")
      ) THEN CONTINUE; END IF;
    END IF;

    SELECT * INTO previous FROM public.digital_store_records r
    WHERE r.project_id = account.project_id AND r.environment = account.environment AND r.store = entry.store
      AND r.kind = entry.kind AND r.provider_record_id = entry."recordId";
    entry.accessible := coalesce(entry.accessible, false) AND
      (entry.kind = 'purchase' AND entry.status = 'owned' OR
       entry.kind = 'subscription' AND entry.status IN ('active', 'trialing', 'in_grace_period') AND entry."endsAt" IS NOT NULL);

    INSERT INTO public.digital_store_records(
      billing_account_id, sku_id, project_id, environment, store, kind, provider_record_id, store_transaction_id,
      status, auto_renewal, accessible, starts_at, ends_at, verified_at
    ) VALUES (
      account.id, sku.id, account.project_id, account.environment, entry.store, entry.kind, entry."recordId",
      entry."storeTransactionId", entry.status, entry."autoRenewal", entry.accessible, entry."startsAt", entry."endsAt", p_observed
    ) ON CONFLICT (project_id, environment, store, kind, provider_record_id)
    DO UPDATE SET sku_id = EXCLUDED.sku_id, status = EXCLUDED.status, auto_renewal = EXCLUDED.auto_renewal,
      accessible = EXCLUDED.accessible, ends_at = EXCLUDED.ends_at, verified_at = EXCLUDED.verified_at,
      starts_at = CASE WHEN digital_store_records.kind = 'subscription' THEN EXCLUDED.starts_at ELSE digital_store_records.starts_at END,
      store_transaction_id = EXCLUDED.store_transaction_id
    WHERE digital_store_records.billing_account_id = EXCLUDED.billing_account_id AND
      (digital_store_records.kind = 'subscription' OR
        (digital_store_records.sku_id, digital_store_records.store_transaction_id) = (EXCLUDED.sku_id, EXCLUDED.store_transaction_id))
    RETURNING id INTO updated_id;

    IF updated_id IS NOT NULL THEN
      eligible_ids := array_append(eligible_ids, updated_id);
      has_records := true;
      IF previous.id IS NULL OR (previous.accessible, previous.status, previous.sku_id, previous.auto_renewal, previous.ends_at)
        IS DISTINCT FROM (entry.accessible, entry.status, sku.id, entry."autoRenewal", entry."endsAt") THEN
        PERFORM public.identity_audit(NULL, 'digital.provider_state.changed', 'digital_store_record', updated_id, p_request,
          jsonb_build_object('status', entry.status, 'accessible', entry.accessible, 'productId', sku.product_id,
            'endsAt', entry."endsAt", 'autoRenewal', entry."autoRenewal"));
      END IF;
    END IF;
  END LOOP;

  -- Only a complete provider snapshot may remove access when an item disappears.
  FOR updated_id IN
    UPDATE public.digital_store_records SET accessible = false, status = 'unavailable', verified_at = p_observed
    WHERE billing_account_id = account.id AND accessible AND NOT (id = ANY(eligible_ids))
    RETURNING id
  LOOP
    PERFORM public.identity_audit(NULL, 'digital.provider_state.changed', 'digital_store_record', updated_id, p_request,
      jsonb_build_object('status', 'unavailable', 'accessible', false));
  END LOOP;

  UPDATE public.digital_billing_accounts SET last_snapshot_started_at = p_observed,
    next_refresh_at = now() + CASE WHEN has_records THEN interval '1 hour' ELSE interval '15 minutes' END
  WHERE id = account.id;
  RETURN true;
END $$;

CREATE FUNCTION public.digital_access_sources(p_user uuid, p_project text, p_environment text, p_resource uuid)
RETURNS TABLE(id uuid, resource_id uuid, source text, status text, active boolean, expires_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
  WITH actor AS (SELECT id FROM public.profiles WHERE id = p_user AND account_status = 'active')
  SELECT g.id, g.resource_id, g.source,
    CASE WHEN g.revoked_at IS NOT NULL THEN 'revoked'
      WHEN g.ends_at <= now() THEN 'expired' ELSE 'granted' END,
    g.revoked_at IS NULL AND g.starts_at <= now() AND (g.ends_at IS NULL OR g.ends_at > now())
      AND (g.organization_id IS NULL OR public.app_is_org_member(p_user, g.organization_id)),
    g.ends_at
  FROM actor a JOIN public.digital_access_grants g ON g.user_id = a.id
  WHERE p_resource IS NULL OR g.resource_id = p_resource
  UNION ALL
  SELECT r.id, pr.resource_id, r.kind, r.status,
    r.accessible AND r.starts_at <= now() AND (r.ends_at IS NULL OR r.ends_at > now())
      AND r.verified_at > now() - interval '24 hours', r.ends_at
  FROM actor a JOIN public.digital_billing_accounts ba ON ba.user_id = a.id
    AND ba.project_id = p_project AND ba.environment = p_environment
  JOIN public.digital_store_records r ON r.billing_account_id = ba.id
  JOIN public.digital_store_skus s ON s.id = r.sku_id
  JOIN public.digital_product_resources pr ON pr.product_id = s.product_id
  WHERE p_resource IS NULL OR pr.resource_id = p_resource
$$;

CREATE FUNCTION public.digital_has_access(p_user uuid, p_project text, p_environment text, p_resource uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
  SELECT p_resource IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.digital_access_sources(p_user, p_project, p_environment, p_resource) WHERE active
  )
$$;

CREATE FUNCTION public.digital_store_history(p_user uuid, p_project text, p_environment text, p_kind text, p_after uuid, p_limit integer)
RETURNS TABLE(id uuid, "productId" uuid, store text, status text, "autoRenewal" text, "startsAt" timestamptz,
  "endsAt" timestamptz, "verifiedAt" timestamptz, active boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
  SELECT r.id, s.product_id, r.store, r.status, r.auto_renewal, r.starts_at, r.ends_at, r.verified_at,
    r.accessible AND r.starts_at <= now() AND (r.ends_at IS NULL OR r.ends_at > now())
      AND r.verified_at > now() - interval '24 hours'
  FROM public.digital_billing_accounts a JOIN public.digital_store_records r ON r.billing_account_id = a.id
  JOIN public.digital_store_skus s ON s.id = r.sku_id
  JOIN public.profiles p ON p.id = a.user_id AND p.account_status = 'active'
  WHERE a.user_id = p_user AND a.project_id = p_project AND a.environment = p_environment AND r.kind = p_kind
    AND (p_after IS NULL OR r.id > p_after)
  ORDER BY r.id LIMIT least(greatest(p_limit, 1), 101)
$$;

DO $$
DECLARE table_name text;
BEGIN
  FOREACH table_name IN ARRAY ARRAY[
    'digital_products', 'digital_resources', 'digital_product_resources', 'digital_store_skus',
    'digital_sku_storefronts', 'digital_billing_accounts', 'digital_billing_events',
    'digital_store_records', 'digital_subscription_transactions', 'digital_access_grants'
  ] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', table_name);
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated', table_name);
  END LOOP;
END $$;

REVOKE ALL ON FUNCTION public.digital_audit_grant(), public.digital_guard_catalog(), public.digital_course_product(uuid),
  public.digital_product_offer(uuid,text,text,text,text,text), public.digital_begin_billing(uuid,text,text),
  public.digital_queue_refresh(uuid,text,text), public.digital_receive_event(text,text,text,text,text,uuid[]),
  public.digital_schedule_reconciliation(text,text), public.digital_snapshot_request(uuid,text,text),
  public.digital_snapshot_skus(text,text,text[]),
  public.digital_apply_snapshot(uuid,timestamptz,jsonb,text), public.digital_access_sources(uuid,text,text,uuid),
  public.digital_has_access(uuid,text,text,uuid), public.digital_store_history(uuid,text,text,text,uuid,integer)
FROM PUBLIC, anon, authenticated;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'tailorpath_api') THEN
    GRANT EXECUTE ON FUNCTION public.digital_product_offer(uuid,text,text,text,text,text),
      public.digital_begin_billing(uuid,text,text), public.digital_queue_refresh(uuid,text,text),
      public.digital_receive_event(text,text,text,text,text,uuid[]), public.digital_access_sources(uuid,text,text,uuid),
      public.digital_has_access(uuid,text,text,uuid), public.digital_store_history(uuid,text,text,text,uuid,integer)
    TO tailorpath_api;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'tailorpath_worker') THEN
    GRANT EXECUTE ON FUNCTION public.digital_schedule_reconciliation(text,text), public.digital_snapshot_request(uuid,text,text),
      public.digital_snapshot_skus(text,text,text[]),
      public.digital_apply_snapshot(uuid,timestamptz,jsonb,text) TO tailorpath_worker;
  END IF;
END $$;
