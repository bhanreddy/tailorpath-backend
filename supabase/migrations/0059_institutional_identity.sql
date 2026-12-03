-- Extend the shared partner application flow for institutional buyer verification.
ALTER TABLE public.verification_requests DROP CONSTRAINT verification_requests_partner_type_check;
ALTER TABLE public.verification_requests ADD CONSTRAINT verification_requests_partner_type_check
 CHECK (partner_type IN ('vendor','technician','tailor_business','creator','local_store','boutique','trainer','institution'));
INSERT INTO public.roles(code,name,description,scope,is_system)
 VALUES('institutional_buyer','Institutional Buyer','Verified institutional buyer organization','organization',true)
 ON CONFLICT(code) DO NOTHING;

CREATE OR REPLACE FUNCTION public.identity_open_application(p_user uuid,p_type text,p_org uuid,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE app public.verification_requests;
BEGIN
 IF p_type='institution' AND p_org IS NULL THEN RAISE insufficient_privilege; END IF;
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

CREATE OR REPLACE FUNCTION public.identity_partner_transition(p_actor uuid,p_id uuid,p_action text,p_reason text,p_payload jsonb,p_request text)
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
  WHEN 'vendor' THEN 'vendor_owner' WHEN 'local_store' THEN 'vendor_owner' WHEN 'institution' THEN 'institutional_buyer' ELSE app.partner_type END;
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
   (app.partner_type IN ('tailor_business','boutique','vendor','local_store','institution')) <> (app.organization_id IS NOT NULL)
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

CREATE OR REPLACE FUNCTION public.identity_begin_document(p_user uuid,p_application uuid,p_doc uuid,p_path text,
 p_kind text,p_type text,p_size integer,p_replace uuid)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE app public.verification_requests;
BEGIN
 SELECT * INTO app FROM public.verification_requests WHERE id=p_application AND applicant_user_id=p_user
  AND status IN ('draft','changes_requested','reverification_required') FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF p_kind='business_registration' AND app.partner_type NOT IN ('vendor','local_store','boutique','institution')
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

CREATE FUNCTION public.b2b_reverify_legal_identity() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
  IF OLD.org_type = 'institution' AND OLD.verification_status = 'approved'
    AND (NEW.legal_name,NEW.gstin,NEW.pan) IS DISTINCT FROM (OLD.legal_name,OLD.gstin,OLD.pan) THEN
    NEW.verification_status := 'reverification_required';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER b2b_reverify_legal_identity BEFORE UPDATE OF legal_name,gstin,pan ON public.organizations
  FOR EACH ROW EXECUTE FUNCTION public.b2b_reverify_legal_identity();
REVOKE ALL ON FUNCTION public.b2b_reverify_legal_identity() FROM PUBLIC,anon,authenticated;
