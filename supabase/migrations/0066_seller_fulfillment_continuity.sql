-- Commercial verification gates new sales. Active assigned staff can finish existing orders after verification is restricted.
CREATE OR REPLACE FUNCTION public.market_vendor(p_actor uuid,p_org uuid,p_permission text)
RETURNS uuid LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE seller uuid;
BEGIN
 IF p_org IS NULL OR NOT public.identity_org_permission(p_actor,p_org,p_permission) THEN RAISE insufficient_privilege; END IF;
 SELECT v.id INTO seller FROM public.vendors v JOIN public.organizations o ON o.id=v.organization_id
 WHERE o.id=p_org AND o.is_active AND (
  (p_permission='commerce.fulfill' AND o.verification_status IN ('approved','suspended','reverification_required')
    AND v.verification_status IN ('approved','suspended','reverification_required'))
  OR (o.verification_status='approved' AND v.is_active AND v.verification_status='approved')
 ) FOR SHARE OF v,o;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 RETURN seller;
END $$;

INSERT INTO public.permissions(code,domain,description) VALUES
 ('partners.review','partners','Read the submitted application queue'),
 ('partners.documents.read','partners','Open private partner verification evidence')
ON CONFLICT (code) DO NOTHING;

-- Preserve access for the existing, explicitly approved partner reviewers.
INSERT INTO public.role_permissions(role_id,permission_id)
 SELECT rp.role_id,p.id FROM public.role_permissions rp
 JOIN public.permissions previous ON previous.id=rp.permission_id AND previous.code='partners.approve'
 JOIN public.roles r ON r.id=rp.role_id AND r.scope='platform_ops'
 CROSS JOIN public.permissions p
 WHERE p.code IN ('partners.review','partners.documents.read')
ON CONFLICT DO NOTHING;
