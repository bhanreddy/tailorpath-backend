CREATE TABLE public.b2b_institutions (
  organization_id uuid PRIMARY KEY REFERENCES public.organizations(id) ON DELETE RESTRICT,
  buyer_type text NOT NULL CHECK (buyer_type IN ('education','corporate','healthcare','hospitality','industrial','retail','public_institution','nonprofit','other')),
  procurement_email text NOT NULL,
  finance_email text NOT NULL,
  preferences jsonb NOT NULL DEFAULT '{}',
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.b2b_units (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  parent_id uuid,
  kind text NOT NULL CHECK (kind IN ('business_unit','department','branch','campus','cost_center','project','delivery_location')),
  code text NOT NULL CHECK (code ~ '^[A-Z0-9][A-Z0-9_-]{1,31}$'),
  name text NOT NULL CHECK (char_length(trim(name)) BETWEEN 1 AND 120),
  delivery_address jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id), UNIQUE (organization_id,code),
  FOREIGN KEY (organization_id,parent_id) REFERENCES public.b2b_units(organization_id,id),
  CHECK (parent_id IS DISTINCT FROM id),
  CHECK ((kind='delivery_location') = (delivery_address IS NOT NULL))
);

INSERT INTO public.permissions(code,domain,description) VALUES
 ('b2b.read','b2b','Read scoped procurement records'),
 ('b2b.request','b2b','Prepare a procurement requisition'),
 ('b2b.budget.read','b2b','Read scoped procurement budgets'),
 ('b2b.approve','b2b','Decide assigned approval steps'),
 ('b2b.source','b2b','Manage institutional sourcing'),
 ('b2b.inspect','b2b','Record quality decisions when enabled'),
 ('b2b.receive','b2b','Record institutional receipts when enabled')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.organization_permissions(member_role,permission_code) VALUES
 ('b2b_procurement_manager','b2b.read'),('b2b_procurement_manager','b2b.request'),('b2b_procurement_manager','b2b.source'),
 ('b2b_department_manager','b2b.read'),('b2b_department_manager','b2b.request'),('b2b_department_manager','b2b.budget.read'),
 ('b2b_finance_manager','b2b.read'),('b2b_finance_manager','b2b.budget.read'),('b2b_finance_manager','b2b.approve'),
 ('b2b_authorized_approver','b2b.read'),('b2b_authorized_approver','b2b.approve'),
 ('b2b_quality_inspector','b2b.inspect'),('b2b_receiving_officer','b2b.receive'),
 ('b2b_auditor','b2b.read'),('b2b_auditor','b2b.budget.read')
ON CONFLICT DO NOTHING;

CREATE TABLE public.b2b_role_assignments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.b2b_institutions(organization_id),
  membership_id uuid NOT NULL REFERENCES public.organization_members(id) ON DELETE RESTRICT,
  membership_joined_at timestamptz,
  department_id uuid,
  role_code text NOT NULL CHECK (role_code IN ('procurement_manager','department_manager','finance_manager','authorized_approver','quality_inspector','receiving_officer','auditor')),
  approval_limit_minor bigint CHECK (approval_limit_minor BETWEEN 1 AND 999999999999999),
  assigned_by uuid NOT NULL REFERENCES public.profiles(id),
  granted_at timestamptz NOT NULL DEFAULT now(),
  revoked_at timestamptz,
  FOREIGN KEY (organization_id,department_id) REFERENCES public.b2b_units(organization_id,id),
  CHECK ((role_code IN ('finance_manager','authorized_approver')) = (approval_limit_minor IS NOT NULL))
);
CREATE UNIQUE INDEX b2b_role_assignments_active ON public.b2b_role_assignments(organization_id,membership_id,department_id,role_code)
  NULLS NOT DISTINCT WHERE revoked_at IS NULL;

CREATE TABLE public.b2b_budgets (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.b2b_institutions(organization_id),
  department_id uuid,
  currency char(3) NOT NULL DEFAULT 'INR' CHECK (currency='INR'),
  period_start date NOT NULL,
  period_end date NOT NULL,
  limit_minor bigint NOT NULL CHECK (limit_minor BETWEEN 1 AND 999999999999999),
  reserved_minor bigint NOT NULL DEFAULT 0 CHECK (reserved_minor >= 0 AND reserved_minor <= limit_minor),
  committed_minor bigint NOT NULL DEFAULT 0 CHECK (committed_minor >= 0 AND committed_minor <= reserved_minor),
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (period_end > period_start),
  UNIQUE (organization_id,id),
  FOREIGN KEY (organization_id,department_id) REFERENCES public.b2b_units(organization_id,id)
);
CREATE INDEX b2b_budget_scope_period ON public.b2b_budgets(organization_id,department_id,period_start,period_end);

CREATE TABLE public.b2b_approval_policies (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.b2b_institutions(organization_id),
  department_id uuid,
  category text,
  minimum_minor bigint NOT NULL CHECK (minimum_minor BETWEEN 0 AND 999999999999999),
  stages jsonb NOT NULL CHECK (jsonb_typeof(stages)='array' AND jsonb_array_length(stages) BETWEEN 1 AND 4),
  expires_in_days integer NOT NULL CHECK (expires_in_days BETWEEN 1 AND 90),
  retired_at timestamptz,
  FOREIGN KEY (organization_id,department_id) REFERENCES public.b2b_units(organization_id,id)
);
CREATE UNIQUE INDEX b2b_active_policy_scope ON public.b2b_approval_policies(organization_id,department_id,category,minimum_minor)
  NULLS NOT DISTINCT WHERE retired_at IS NULL;

CREATE TABLE public.b2b_requisitions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.b2b_institutions(organization_id),
  reference text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-PRQ'),
  created_by uuid NOT NULL REFERENCES public.profiles(id),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','pending','changes_requested','rejected','withdrawn','expired','approved','rfq_initiated')),
  revision integer NOT NULL DEFAULT 1 CHECK (revision > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id)
);

CREATE TABLE public.b2b_requisition_versions (
  organization_id uuid NOT NULL,
  requisition_id uuid NOT NULL,
  revision integer NOT NULL CHECK (revision > 0),
  changed_by uuid NOT NULL REFERENCES public.profiles(id),
  department_id uuid NOT NULL,
  category text NOT NULL,
  title text NOT NULL,
  purpose text NOT NULL,
  priority text NOT NULL CHECK (priority IN ('normal','high','urgent')),
  estimated_minor bigint NOT NULL CHECK (estimated_minor BETWEEN 1 AND 999999999999999),
  target_delivery date NOT NULL,
  cost_center_id uuid,
  project_id uuid,
  requirements jsonb NOT NULL CHECK (jsonb_typeof(requirements)='array' AND jsonb_array_length(requirements) BETWEEN 1 AND 100),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,requisition_id,revision),
  FOREIGN KEY (organization_id,requisition_id) REFERENCES public.b2b_requisitions(organization_id,id),
  FOREIGN KEY (organization_id,department_id) REFERENCES public.b2b_units(organization_id,id),
  FOREIGN KEY (organization_id,cost_center_id) REFERENCES public.b2b_units(organization_id,id),
  FOREIGN KEY (organization_id,project_id) REFERENCES public.b2b_units(organization_id,id)
);

CREATE TABLE public.b2b_approval_requests (
  organization_id uuid NOT NULL,
  requisition_id uuid NOT NULL,
  revision integer NOT NULL,
  policy_id uuid NOT NULL REFERENCES public.b2b_approval_policies(id),
  submitted_by uuid NOT NULL REFERENCES public.profiles(id),
  budget_date date NOT NULL,
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,requisition_id,revision),
  FOREIGN KEY (organization_id,requisition_id,revision) REFERENCES public.b2b_requisition_versions(organization_id,requisition_id,revision)
);
CREATE INDEX b2b_approval_expiry_idx ON public.b2b_approval_requests(expires_at,organization_id,requisition_id);

CREATE TABLE public.b2b_approval_steps (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  requisition_id uuid NOT NULL,
  revision integer NOT NULL,
  stage integer NOT NULL CHECK (stage BETWEEN 1 AND 4),
  required_role text NOT NULL CHECK (required_role IN ('finance_manager','authorized_approver')),
  UNIQUE (organization_id,requisition_id,revision,stage,required_role),
  FOREIGN KEY (organization_id,requisition_id,revision) REFERENCES public.b2b_approval_requests(organization_id,requisition_id,revision)
);

CREATE TABLE public.b2b_approval_decisions (
  organization_id uuid NOT NULL,
  requisition_id uuid NOT NULL,
  revision integer NOT NULL,
  step_id uuid PRIMARY KEY REFERENCES public.b2b_approval_steps(id),
  decided_by uuid NOT NULL REFERENCES public.profiles(id),
  assignment_id uuid NOT NULL REFERENCES public.b2b_role_assignments(id),
  approval_limit_minor bigint NOT NULL,
  decision text NOT NULL CHECK (decision IN ('approve','reject','request_changes')),
  reason text,
  decided_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,requisition_id,revision,decided_by),
  FOREIGN KEY (organization_id,requisition_id,revision) REFERENCES public.b2b_approval_requests(organization_id,requisition_id,revision)
);

CREATE TABLE public.b2b_budget_reservations (
  organization_id uuid NOT NULL,
  requisition_id uuid NOT NULL,
  revision integer NOT NULL,
  budget_id uuid NOT NULL,
  amount_minor bigint NOT NULL CHECK (amount_minor > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  released_at timestamptz,
  PRIMARY KEY (organization_id,requisition_id,revision,budget_id),
  FOREIGN KEY (organization_id,budget_id) REFERENCES public.b2b_budgets(organization_id,id),
  FOREIGN KEY (organization_id,requisition_id,revision) REFERENCES public.b2b_approval_requests(organization_id,requisition_id,revision)
);

CREATE TRIGGER b2b_requisition_version_immutable BEFORE UPDATE OR DELETE ON public.b2b_requisition_versions
  FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();
CREATE TRIGGER b2b_approval_decision_immutable BEFORE UPDATE OR DELETE ON public.b2b_approval_decisions
  FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();
CREATE TRIGGER b2b_approval_step_immutable BEFORE UPDATE OR DELETE ON public.b2b_approval_steps
  FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();
CREATE TRIGGER b2b_approval_request_immutable BEFORE UPDATE OR DELETE ON public.b2b_approval_requests
  FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();

CREATE FUNCTION public.b2b_actor(p_actor uuid,p_org uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
  SELECT public.app_is_org_member(p_actor,p_org) AND EXISTS (
    SELECT 1 FROM public.organizations o WHERE o.id=p_org AND o.org_type='institution' AND o.verification_status='approved'
  )
$$;

CREATE FUNCTION public.b2b_allowed(p_actor uuid,p_org uuid,p_department uuid,p_permission text) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
  SELECT public.b2b_actor(p_actor,p_org) AND (
    (p_permission <> 'b2b.approve' AND EXISTS (SELECT 1 FROM public.organizations WHERE id=p_org AND owner_user_id=p_actor)) OR
    EXISTS (
      SELECT 1 FROM public.organization_members m JOIN public.b2b_role_assignments a ON a.membership_id=m.id AND a.organization_id=m.organization_id
      JOIN public.organization_permissions op ON op.member_role='b2b_'||a.role_code AND op.permission_code=p_permission
      WHERE m.organization_id=p_org AND m.user_id=p_actor AND m.status='active' AND a.revoked_at IS NULL
        AND a.membership_joined_at IS NOT DISTINCT FROM m.joined_at
        AND (a.department_id IS NULL OR a.department_id=p_department)
    )
  )
$$;

CREATE FUNCTION public.b2b_semantic_unit(p_org uuid,p_unit uuid,p_kind text) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
  SELECT EXISTS (SELECT 1 FROM public.b2b_units WHERE organization_id=p_org AND id=p_unit AND kind=p_kind)
$$;

CREATE FUNCTION public.b2b_configure(p_actor uuid,p_org uuid,p_action text,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE org public.organizations; scope text := 'b2b.config:'||p_org; cached jsonb; saved uuid;
  department uuid := (p_data->>'departmentId')::uuid; member public.organization_members; stage jsonb;
BEGIN
  SELECT * INTO org FROM public.organizations WHERE id=p_org FOR UPDATE;
  IF NOT FOUND OR NOT public.b2b_actor(p_actor,p_org) OR org.owner_user_id<>p_actor THEN RAISE insufficient_privilege; END IF;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('action',p_action,'data',p_data));
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  IF department IS NOT NULL AND NOT public.b2b_semantic_unit(p_org,department,'department') THEN
    RAISE EXCEPTION 'Select a department in this institution.' USING ERRCODE='22023';
  END IF;

  CASE p_action
  WHEN 'profile' THEN
    INSERT INTO public.b2b_institutions(organization_id,buyer_type,procurement_email,finance_email,preferences)
    VALUES(p_org,p_data->>'buyerType',p_data->>'procurementEmail',p_data->>'financeEmail',p_data->'preferences')
    ON CONFLICT (organization_id) DO UPDATE SET buyer_type=EXCLUDED.buyer_type,procurement_email=EXCLUDED.procurement_email,
      finance_email=EXCLUDED.finance_email,preferences=EXCLUDED.preferences,updated_at=now();
    saved:=p_org;
  WHEN 'unit' THEN
    IF NOT EXISTS (SELECT 1 FROM public.b2b_institutions WHERE organization_id=p_org) THEN
      RAISE EXCEPTION 'Configure the institutional profile first.' USING ERRCODE='TP409';
    END IF;
    INSERT INTO public.b2b_units(organization_id,parent_id,kind,code,name,delivery_address)
    VALUES(p_org,(p_data->>'parentId')::uuid,p_data->>'kind',p_data->>'code',p_data->>'name',NULLIF(p_data->'deliveryAddress','null'::jsonb))
    RETURNING id INTO saved;
  WHEN 'grant' THEN
    SELECT * INTO member FROM public.organization_members WHERE organization_id=p_org AND id=(p_data->>'membershipId')::uuid AND status='active';
    IF NOT FOUND OR (member.user_id=p_actor AND p_data->>'role' IN ('finance_manager','authorized_approver')) THEN RAISE insufficient_privilege; END IF;
    UPDATE public.b2b_role_assignments SET revoked_at=now()
    WHERE organization_id=p_org AND membership_id=member.id AND role_code=p_data->>'role'
      AND department_id IS NOT DISTINCT FROM department AND revoked_at IS NULL;
    INSERT INTO public.b2b_role_assignments(organization_id,membership_id,membership_joined_at,department_id,role_code,approval_limit_minor,assigned_by)
    VALUES(p_org,member.id,member.joined_at,department,p_data->>'role',(p_data->>'approvalLimitMinor')::bigint,p_actor) RETURNING id INTO saved;
  WHEN 'revoke' THEN
    UPDATE public.b2b_role_assignments SET revoked_at=now() WHERE organization_id=p_org AND id=(p_data->>'assignmentId')::uuid
      AND revoked_at IS NULL RETURNING id INTO saved;
  WHEN 'budget' THEN
    IF EXISTS (SELECT 1 FROM public.b2b_budgets WHERE organization_id=p_org AND department_id IS NOT DISTINCT FROM department
      AND daterange(period_start,period_end,'[)') && daterange((p_data->>'startsOn')::date,(p_data->>'endsBefore')::date,'[)')) THEN
      RAISE EXCEPTION 'Budget periods for this scope cannot overlap.' USING ERRCODE='TP409';
    END IF;
    INSERT INTO public.b2b_budgets(organization_id,department_id,period_start,period_end,limit_minor)
    VALUES(p_org,department,(p_data->>'startsOn')::date,(p_data->>'endsBefore')::date,(p_data->>'limitMinor')::bigint) RETURNING id INTO saved;
  WHEN 'policy' THEN
    FOR stage IN SELECT value FROM jsonb_array_elements(p_data->'stages') LOOP
      IF jsonb_typeof(stage)<>'array' OR jsonb_array_length(stage) NOT BETWEEN 1 AND 2 OR EXISTS (
        SELECT 1 FROM jsonb_array_elements_text(stage) r WHERE r NOT IN ('authorized_approver','finance_manager')
      ) OR (SELECT count(DISTINCT value) FROM jsonb_array_elements_text(stage))<>jsonb_array_length(stage) THEN
        RAISE EXCEPTION 'Use distinct authorized approval roles per stage.' USING ERRCODE='22023';
      END IF;
    END LOOP;
    UPDATE public.b2b_approval_policies SET retired_at=now() WHERE organization_id=p_org AND retired_at IS NULL
      AND department_id IS NOT DISTINCT FROM department AND category IS NOT DISTINCT FROM p_data->>'category'
      AND minimum_minor=(p_data->>'minimumMinor')::bigint;
    INSERT INTO public.b2b_approval_policies(organization_id,department_id,category,minimum_minor,stages,expires_in_days)
    VALUES(p_org,department,p_data->>'category',(p_data->>'minimumMinor')::bigint,p_data->'stages',(p_data->>'expiresInDays')::int) RETURNING id INTO saved;
  ELSE RAISE invalid_parameter_value;
  END CASE;

  IF saved IS NULL THEN RETURN NULL; END IF;
  PERFORM public.identity_audit(p_actor,'b2b.configuration.'||p_action,'institution',saved,p_request,jsonb_build_object('organizationId',p_org));
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',saved));
END $$;

-- Tenant views are filtered inside privileged RPCs. The API role cannot query their source tables.
CREATE FUNCTION public.b2b_workspace(p_actor uuid,p_org uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT jsonb_build_object('id',o.id,'name',o.trade_name,'configured',i.organization_id IS NOT NULL,
    'canConfigure',o.owner_user_id=p_actor,'buyerType',i.buyer_type)
  FROM public.organizations o LEFT JOIN public.b2b_institutions i ON i.organization_id=o.id
  WHERE o.id=p_org AND public.b2b_actor(p_actor,p_org)
$$;

CREATE FUNCTION public.b2b_units_page(p_actor uuid,p_org uuid,p_kind text,p_after uuid,p_limit integer)
RETURNS TABLE(id uuid,kind text,code text,name text,"parentId" uuid,"deliveryAddress" jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT u.id,u.kind,u.code,u.name,u.parent_id,u.delivery_address
  FROM public.b2b_units u WHERE u.organization_id=p_org AND public.b2b_actor(p_actor,p_org)
  AND (p_kind IS NULL OR u.kind=p_kind) AND (p_after IS NULL OR u.id>p_after)
  ORDER BY u.id LIMIT least(greatest(p_limit,1),101)
$$;

CREATE FUNCTION public.b2b_budget_page(p_actor uuid,p_org uuid,p_after uuid,p_limit integer)
RETURNS TABLE(id uuid,"departmentId" uuid,currency text,"startsOn" date,"endsBefore" date,"limitMinor" text,"reservedMinor" text,"committedMinor" text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT b.id,b.department_id,b.currency::text,b.period_start,b.period_end,b.limit_minor::text,b.reserved_minor::text,b.committed_minor::text
  FROM public.b2b_budgets b WHERE b.organization_id=p_org AND (p_after IS NULL OR b.id>p_after)
    AND public.b2b_allowed(p_actor,p_org,b.department_id,'b2b.budget.read')
  ORDER BY b.id LIMIT least(greatest(p_limit,1),101)
$$;

CREATE FUNCTION public.b2b_track(p_actor uuid,p_org uuid,p_id uuid,p_revision int,p_action text,p_request text,p_reason text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
  PERFORM public.identity_audit(p_actor,'b2b.requisition.'||p_action,'b2b_requisition',p_id,p_request,
    jsonb_build_object('organizationId',p_org,'revision',p_revision,'reason',p_reason));
  INSERT INTO public.outbox_events(aggregate_type,aggregate_id,event_type,payload)
  VALUES('b2b_requisition',p_id,'b2b.requisition.'||p_action,jsonb_build_object('organizationId',p_org,'revision',p_revision));
END $$;

CREATE FUNCTION public.b2b_requisition_save(p_actor uuid,p_org uuid,p_id uuid,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE req public.b2b_requisitions; department uuid := (p_data->>'departmentId')::uuid; line jsonb;
  scope text := 'b2b.requisition:'||p_org; cached jsonb;
BEGIN
  PERFORM 1 FROM public.organizations WHERE id=p_org FOR SHARE;
  IF NOT public.b2b_allowed(p_actor,p_org,department,'b2b.request') THEN RAISE insufficient_privilege; END IF;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('id',p_id,'data',p_data));
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  IF NOT public.b2b_semantic_unit(p_org,department,'department')
    OR (p_data->>'costCenterId' IS NOT NULL AND NOT public.b2b_semantic_unit(p_org,(p_data->>'costCenterId')::uuid,'cost_center'))
    OR (p_data->>'projectId' IS NOT NULL AND NOT public.b2b_semantic_unit(p_org,(p_data->>'projectId')::uuid,'project'))
    OR (p_data->>'targetDelivery')::date<(now() AT TIME ZONE 'Asia/Kolkata')::date THEN
    RAISE EXCEPTION 'The organizational scope or delivery date is invalid.' USING ERRCODE='22023';
  END IF;

  FOR line IN SELECT value FROM jsonb_array_elements(p_data->'lines') LOOP
    IF NOT public.b2b_semantic_unit(p_org,(line->>'locationId')::uuid,'delivery_location')
      OR (line->>'quantity')::numeric <= 0 THEN
      RAISE EXCEPTION 'Each line needs a positive quantity and an institutional delivery location.' USING ERRCODE='22023';
    END IF;
  END LOOP;

  IF p_id IS NULL THEN
    INSERT INTO public.b2b_requisitions(organization_id,created_by) VALUES(p_org,p_actor) RETURNING * INTO req;
  ELSE
    SELECT * INTO req FROM public.b2b_requisitions WHERE organization_id=p_org AND id=p_id AND created_by=p_actor FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF req.status NOT IN ('draft','changes_requested','rejected','expired','withdrawn') OR req.revision IS DISTINCT FROM (p_data->>'revision')::int THEN
      RAISE EXCEPTION 'The requisition cannot be revised from this state or version.' USING ERRCODE='TP409';
    END IF;
    UPDATE public.b2b_requisitions SET revision=revision+1,status='draft' WHERE organization_id=p_org AND id=p_id RETURNING * INTO req;
  END IF;
  INSERT INTO public.b2b_requisition_versions(organization_id,requisition_id,revision,changed_by,department_id,category,title,purpose,
    priority,estimated_minor,target_delivery,cost_center_id,project_id,requirements)
  VALUES(p_org,req.id,req.revision,p_actor,department,p_data->>'category',p_data->>'title',p_data->>'purpose',p_data->>'priority',
    (p_data->>'estimatedMinor')::bigint,(p_data->>'targetDelivery')::date,(p_data->>'costCenterId')::uuid,(p_data->>'projectId')::uuid,p_data->'lines');
  PERFORM public.b2b_track(p_actor,p_org,req.id,req.revision,'draft',p_request);
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',req.id,'status','draft','revision',req.revision,'reference',req.reference));
END $$;

CREATE FUNCTION public.b2b_budget_reserve(p_org uuid,p_requisition uuid,p_revision int,p_department uuid,p_budget_date date,p_amount bigint)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE budget public.b2b_budgets; org_budget boolean := false; dept_budget boolean := false;
BEGIN
  FOR budget IN SELECT * FROM public.b2b_budgets b
    WHERE b.organization_id=p_org AND (b.department_id IS NULL OR b.department_id=p_department)
      AND b.period_start<=p_budget_date AND p_budget_date<b.period_end
    ORDER BY b.id FOR UPDATE
  LOOP
    IF budget.limit_minor-budget.reserved_minor<p_amount THEN
      RAISE EXCEPTION 'The approved amount exceeds the available budget.' USING ERRCODE='TP409';
    END IF;
    org_budget:=org_budget OR budget.department_id IS NULL;
    dept_budget:=dept_budget OR budget.department_id IS NOT NULL;
    UPDATE public.b2b_budgets SET reserved_minor=reserved_minor+p_amount WHERE organization_id=p_org AND id=budget.id;
    INSERT INTO public.b2b_budget_reservations(organization_id,requisition_id,revision,budget_id,amount_minor)
    VALUES(p_org,p_requisition,p_revision,budget.id,p_amount);
  END LOOP;
  IF NOT org_budget OR (NOT dept_budget AND EXISTS (
    SELECT 1 FROM public.b2b_budgets WHERE organization_id=p_org AND department_id=p_department
  )) THEN
    RAISE EXCEPTION 'Configure an effective budget for each applicable scope.' USING ERRCODE='TP409';
  END IF;
END $$;

CREATE FUNCTION public.b2b_budget_release(p_org uuid,p_id uuid,p_revision int)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE budget record;
BEGIN
  FOR budget IN SELECT b.id,r.amount_minor FROM public.b2b_budget_reservations r
    JOIN public.b2b_budgets b ON b.id=r.budget_id AND b.organization_id=r.organization_id
    WHERE r.organization_id=p_org AND r.requisition_id=p_id AND r.revision=p_revision AND r.released_at IS NULL
    ORDER BY b.id FOR UPDATE OF b
  LOOP
    UPDATE public.b2b_budgets SET reserved_minor=reserved_minor-budget.amount_minor WHERE organization_id=p_org AND id=budget.id;
  END LOOP;
  UPDATE public.b2b_budget_reservations SET released_at=now()
    WHERE organization_id=p_org AND requisition_id=p_id AND revision=p_revision AND released_at IS NULL;
END $$;

CREATE FUNCTION public.b2b_requisition_transition(p_actor uuid,p_org uuid,p_id uuid,p_action text,p_key uuid,p_revision integer,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE req public.b2b_requisitions; version public.b2b_requisition_versions; policy public.b2b_approval_policies;
  scope text := 'b2b.requisition:'||p_org; cached jsonb; next_status text;
BEGIN
  PERFORM 1 FROM public.organizations WHERE id=p_org FOR SHARE;
  SELECT * INTO req FROM public.b2b_requisitions WHERE organization_id=p_org AND id=p_id AND created_by=p_actor FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT * INTO version FROM public.b2b_requisition_versions WHERE organization_id=p_org AND requisition_id=p_id AND revision=req.revision;
  IF NOT public.b2b_allowed(p_actor,p_org,version.department_id,'b2b.request') THEN RAISE insufficient_privilege; END IF;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('id',p_id,'action',p_action,'revision',p_revision));
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  IF req.revision<>p_revision THEN RAISE EXCEPTION 'Reload the requisition before continuing.' USING ERRCODE='TP409'; END IF;

  IF p_action='submit' AND req.status='draft' THEN
    SELECT * INTO policy FROM public.b2b_approval_policies p WHERE p.organization_id=p_org AND p.retired_at IS NULL
      AND (p.department_id IS NULL OR p.department_id=version.department_id)
      AND (p.category IS NULL OR p.category=version.category) AND p.minimum_minor<=version.estimated_minor
    ORDER BY (p.department_id IS NOT NULL) DESC,(p.category IS NOT NULL) DESC,p.minimum_minor DESC LIMIT 1;
    IF NOT FOUND THEN RAISE EXCEPTION 'Configure an applicable approval policy.' USING ERRCODE='TP409'; END IF;
    INSERT INTO public.b2b_approval_requests(organization_id,requisition_id,revision,policy_id,submitted_by,budget_date,expires_at)
    VALUES(p_org,p_id,p_revision,policy.id,p_actor,(now() AT TIME ZONE 'Asia/Kolkata')::date,now()+make_interval(days=>policy.expires_in_days));
    INSERT INTO public.b2b_approval_steps(organization_id,requisition_id,revision,stage,required_role)
    SELECT p_org,p_id,p_revision,s.ordinality::int,r.value
    FROM jsonb_array_elements(policy.stages) WITH ORDINALITY s(value,ordinality) CROSS JOIN LATERAL jsonb_array_elements_text(s.value) r;
    next_status:='pending';
  ELSIF p_action='withdraw' AND req.status IN ('draft','pending','approved','changes_requested') THEN
    PERFORM public.b2b_budget_release(p_org,p_id,p_revision);
    next_status:='withdrawn';
  ELSE
    RAISE EXCEPTION 'This requisition cannot perform that transition.' USING ERRCODE='TP409';
  END IF;
  UPDATE public.b2b_requisitions SET status=next_status WHERE organization_id=p_org AND id=p_id;
  PERFORM public.b2b_track(p_actor,p_org,p_id,p_revision,next_status,p_request);
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',p_id,'status',next_status,'revision',p_revision));
END $$;

CREATE FUNCTION public.b2b_decide(p_actor uuid,p_org uuid,p_step uuid,p_key uuid,p_action text,p_reason text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE step public.b2b_approval_steps; req public.b2b_requisitions; version public.b2b_requisition_versions;
  approval public.b2b_approval_requests; assignment public.b2b_role_assignments;
  scope text := 'b2b.approval:'||p_org; cached jsonb; next_status text := 'pending';
BEGIN
  PERFORM 1 FROM public.organizations WHERE id=p_org FOR SHARE;
  IF NOT public.b2b_actor(p_actor,p_org) THEN RAISE insufficient_privilege; END IF;
  SELECT * INTO step FROM public.b2b_approval_steps WHERE organization_id=p_org AND id=p_step;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT * INTO req FROM public.b2b_requisitions WHERE organization_id=p_org AND id=step.requisition_id FOR UPDATE;
  SELECT * INTO version FROM public.b2b_requisition_versions
    WHERE organization_id=p_org AND requisition_id=req.id AND revision=step.revision;
  SELECT * INTO approval FROM public.b2b_approval_requests WHERE organization_id=p_org AND requisition_id=req.id AND revision=step.revision;

  IF p_actor IN (req.created_by,version.changed_by,approval.submitted_by) THEN RAISE insufficient_privilege; END IF;
  SELECT a.* INTO assignment
  FROM public.b2b_role_assignments a JOIN public.organization_members m ON m.id=a.membership_id AND m.organization_id=a.organization_id
  JOIN public.organization_permissions op ON op.member_role='b2b_'||a.role_code AND op.permission_code='b2b.approve'
  WHERE a.organization_id=p_org AND m.user_id=p_actor AND m.status='active' AND a.revoked_at IS NULL
    AND a.membership_joined_at IS NOT DISTINCT FROM m.joined_at AND a.role_code=step.required_role
    AND (a.department_id IS NULL OR a.department_id=version.department_id) AND a.approval_limit_minor>=version.estimated_minor
  ORDER BY a.approval_limit_minor,a.id LIMIT 1;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;

  cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('step',p_step,'action',p_action,'reason',p_reason));
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  IF req.status<>'pending' OR req.revision<>step.revision OR approval.expires_at<=clock_timestamp()
    OR EXISTS(SELECT 1 FROM public.b2b_approval_decisions d WHERE d.organization_id=p_org AND d.requisition_id=req.id
      AND d.revision=req.revision AND (d.step_id=p_step OR d.decided_by=p_actor))
    OR EXISTS(SELECT 1 FROM public.b2b_approval_steps s LEFT JOIN public.b2b_approval_decisions d ON d.step_id=s.id
      WHERE s.organization_id=p_org AND s.requisition_id=req.id AND s.revision=req.revision AND s.stage<step.stage AND d.step_id IS NULL)
  THEN RAISE EXCEPTION 'The approval step is expired, resolved or waiting for an earlier stage.' USING ERRCODE='TP409'; END IF;
  IF p_action NOT IN ('approve','reject','request_changes') OR (p_action<>'approve' AND nullif(trim(p_reason),'') IS NULL) THEN
    RAISE EXCEPTION 'A reason is required for this decision.' USING ERRCODE='22023';
  END IF;

  INSERT INTO public.b2b_approval_decisions(organization_id,requisition_id,revision,step_id,decided_by,assignment_id,approval_limit_minor,decision,reason)
  VALUES(p_org,req.id,req.revision,step.id,p_actor,assignment.id,assignment.approval_limit_minor,p_action,p_reason);
  IF p_action='reject' THEN next_status:='rejected';
  ELSIF p_action='request_changes' THEN next_status:='changes_requested';
  ELSIF NOT EXISTS (
    SELECT 1 FROM public.b2b_approval_steps s LEFT JOIN public.b2b_approval_decisions d ON d.step_id=s.id
    WHERE s.organization_id=p_org AND s.requisition_id=req.id AND s.revision=req.revision AND d.step_id IS NULL
  ) THEN
    PERFORM public.b2b_budget_reserve(p_org,req.id,req.revision,version.department_id,approval.budget_date,version.estimated_minor);
    next_status:='approved';
  END IF;

  UPDATE public.b2b_requisitions SET status=next_status WHERE organization_id=p_org AND id=req.id;
  PERFORM public.b2b_track(p_actor,p_org,req.id,req.revision,
    CASE WHEN next_status='pending' THEN 'step_approved' ELSE next_status END,p_request,p_reason);
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',req.id,'status',next_status,'revision',req.revision));
END $$;

CREATE FUNCTION public.b2b_requisition_list(p_actor uuid,p_org uuid,p_after uuid,p_limit int)
RETURNS TABLE(id uuid,reference text,status text,revision int,title text,"departmentId" uuid,"estimatedMinor" text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT r.id,r.reference,CASE WHEN r.status='pending' AND a.expires_at<=now() THEN 'expired' ELSE r.status END,
    r.revision,v.title,v.department_id,v.estimated_minor::text
  FROM public.b2b_requisitions r JOIN public.b2b_requisition_versions v
    ON (v.organization_id,v.requisition_id,v.revision)=(r.organization_id,r.id,r.revision)
  LEFT JOIN public.b2b_approval_requests a ON (a.organization_id,a.requisition_id,a.revision)=(r.organization_id,r.id,r.revision)
  WHERE r.organization_id=p_org AND (p_after IS NULL OR r.id>p_after)
    AND public.b2b_allowed(p_actor,p_org,v.department_id,'b2b.read')
  ORDER BY r.id LIMIT least(greatest(p_limit,1),101)
$$;

CREATE FUNCTION public.b2b_requisition_get(p_actor uuid,p_org uuid,p_id uuid,p_revision int)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT jsonb_build_object('id',r.id,'reference',r.reference,'revision',r.revision,
    'status',CASE WHEN r.status='pending' AND current_approval.expires_at<=now() THEN 'expired' ELSE r.status END,
    'version',to_jsonb(v)-'organization_id'-'requisition_id'-'estimated_minor'||jsonb_build_object('estimatedMinor',v.estimated_minor::text),
    'steps',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',s.id,'stage',s.stage,'role',s.required_role,
      'decision',d.decision,'decidedAt',d.decided_at,'reason',d.reason) ORDER BY s.stage,s.required_role)
      FROM public.b2b_approval_steps s LEFT JOIN public.b2b_approval_decisions d ON d.step_id=s.id
      WHERE s.organization_id=p_org AND s.requisition_id=r.id AND s.revision=v.revision),'[]'::jsonb))
  FROM public.b2b_requisitions r JOIN public.b2b_requisition_versions current_version
    ON (current_version.organization_id,current_version.requisition_id,current_version.revision)=(r.organization_id,r.id,r.revision)
  JOIN public.b2b_requisition_versions v ON (v.organization_id,v.requisition_id,v.revision)=(r.organization_id,r.id,coalesce(p_revision,r.revision))
  LEFT JOIN public.b2b_approval_requests current_approval
    ON (current_approval.organization_id,current_approval.requisition_id,current_approval.revision)=(r.organization_id,r.id,r.revision)
  WHERE r.organization_id=p_org AND r.id=p_id
    AND public.b2b_allowed(p_actor,p_org,current_version.department_id,'b2b.read')
    AND public.b2b_allowed(p_actor,p_org,v.department_id,'b2b.read')
$$;

CREATE FUNCTION public.b2b_expire_approvals() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE item record; expired int:=0;
BEGIN
  FOR item IN SELECT r.organization_id,r.id,r.revision FROM public.b2b_approval_requests a JOIN public.b2b_requisitions r
    ON (r.organization_id,r.id,r.revision)=(a.organization_id,a.requisition_id,a.revision)
    WHERE r.status='pending' AND a.expires_at<=now()
    ORDER BY a.expires_at,r.id LIMIT 100 FOR UPDATE OF r SKIP LOCKED
  LOOP
    UPDATE public.b2b_requisitions SET status='expired' WHERE organization_id=item.organization_id AND id=item.id;
    PERFORM public.b2b_track(NULL,item.organization_id,item.id,item.revision,'expired',NULL);
    expired:=expired+1;
  END LOOP;
  RETURN expired;
END $$;

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['b2b_institutions','b2b_units','b2b_role_assignments','b2b_budgets','b2b_approval_policies',
    'b2b_requisitions','b2b_requisition_versions','b2b_approval_steps','b2b_approval_requests','b2b_approval_decisions','b2b_budget_reservations',
    'institutional_requests','institutional_quotes','institutional_quote_items']
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',t);
    EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC,anon,authenticated',t);
  END LOOP;
END $$;

REVOKE ALL ON FUNCTION public.b2b_actor(uuid,uuid),public.b2b_allowed(uuid,uuid,uuid,text),public.b2b_semantic_unit(uuid,uuid,text),
  public.b2b_track(uuid,uuid,uuid,int,text,text,text),public.b2b_budget_reserve(uuid,uuid,int,uuid,date,bigint),public.b2b_budget_release(uuid,uuid,int),
  public.b2b_configure(uuid,uuid,text,uuid,jsonb,text),public.b2b_workspace(uuid,uuid),public.b2b_units_page(uuid,uuid,text,uuid,int),
  public.b2b_budget_page(uuid,uuid,uuid,int),public.b2b_requisition_save(uuid,uuid,uuid,uuid,jsonb,text),
  public.b2b_requisition_transition(uuid,uuid,uuid,text,uuid,int,text),public.b2b_decide(uuid,uuid,uuid,uuid,text,text,text),
  public.b2b_requisition_list(uuid,uuid,uuid,int),public.b2b_requisition_get(uuid,uuid,uuid,int),public.b2b_expire_approvals()
FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_api') THEN
    GRANT EXECUTE ON FUNCTION public.b2b_configure(uuid,uuid,text,uuid,jsonb,text),public.b2b_workspace(uuid,uuid),
      public.b2b_units_page(uuid,uuid,text,uuid,int),public.b2b_budget_page(uuid,uuid,uuid,int),
      public.b2b_requisition_save(uuid,uuid,uuid,uuid,jsonb,text),public.b2b_requisition_transition(uuid,uuid,uuid,text,uuid,int,text),
      public.b2b_decide(uuid,uuid,uuid,uuid,text,text,text),public.b2b_requisition_list(uuid,uuid,uuid,int),
      public.b2b_requisition_get(uuid,uuid,uuid,int) TO tailorpath_api;
  END IF;
  IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_worker') THEN
    GRANT EXECUTE ON FUNCTION public.b2b_expire_approvals() TO tailorpath_worker;
  END IF;
END $$;
