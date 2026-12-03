-- Publish only an approved organization's public business records. The view has no residential address or coordinates.
CREATE VIEW public.market_tailors AS
 SELECT o.id,t.id AS business_id,t.business_name AS name,t.city,
   t.studio_settings->>'publicDescription' AS description,t.specializations
 FROM public.tailor_businesses t JOIN public.organizations o ON o.id=t.organization_id
 WHERE o.is_active AND o.verification_status='approved' AND o.org_type IN ('tailor_business','boutique')
   AND t.studio_settings->'publicListed'='true'::jsonb;
REVOKE ALL ON public.market_tailors FROM PUBLIC,anon,authenticated;
ALTER TABLE public.tailor_businesses ADD COLUMN marketplace_daily_capacity integer
 CHECK (marketplace_daily_capacity BETWEEN 1 AND 200);

-- Reuse the legacy request and Studio quotation records. Legacy data remains outside the new submit flow.
ALTER TABLE public.tailoring_requests ALTER COLUMN tailor_business_id DROP NOT NULL,ALTER COLUMN garment_type_id DROP NOT NULL,
 ADD COLUMN marketplace_version int,ADD COLUMN desired_date date,ADD COLUMN expires_at timestamptz;
CREATE UNIQUE INDEX marketplace_requests_order ON public.tailoring_requests(converted_tailoring_order_id)
 WHERE converted_tailoring_order_id IS NOT NULL AND marketplace_version IS NOT NULL;
ALTER TABLE public.tailoring_requests DROP CONSTRAINT tailoring_requests_status_check;
ALTER TABLE public.tailoring_requests ADD CHECK(status IN ('requested','consultation_scheduled','quoted','accepted','declined',
 'converted_to_order','cancelled','draft','submitted','withdrawn'));
CREATE INDEX marketplace_requests_customer ON public.tailoring_requests(customer_id,id) WHERE marketplace_version IS NOT NULL;

CREATE TABLE public.tailoring_request_items (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),request_id uuid NOT NULL REFERENCES public.tailoring_requests(id) ON DELETE CASCADE,
 position smallint NOT NULL CHECK(position BETWEEN 1 AND 20),
 garment_type_id uuid NOT NULL REFERENCES public.garment_types(id),quantity int NOT NULL CHECK(quantity BETWEEN 1 AND 50),
 preferences jsonb NOT NULL DEFAULT '{}',UNIQUE(request_id,position)
);
CREATE TABLE public.tailoring_request_recipients (
 request_id uuid NOT NULL REFERENCES public.tailoring_requests(id) ON DELETE RESTRICT,
 business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE RESTRICT,
 active boolean NOT NULL DEFAULT true,
 PRIMARY KEY(request_id,business_id)
);
CREATE INDEX tailoring_request_recipient_business ON public.tailoring_request_recipients(business_id,request_id);
ALTER TABLE public.tailoring_request_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tailoring_request_recipients ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.studio_quotes ALTER COLUMN order_id DROP NOT NULL,
 ADD COLUMN marketplace_request_id uuid,ADD COLUMN marketplace_business_id uuid,
 ADD FOREIGN KEY(marketplace_request_id,marketplace_business_id) REFERENCES public.tailoring_request_recipients(request_id,business_id),
 ADD CHECK((marketplace_request_id IS NULL)=(marketplace_business_id IS NULL)),
 ADD CHECK(order_id IS NOT NULL OR marketplace_request_id IS NOT NULL);
CREATE UNIQUE INDEX marketplace_quote_versions ON public.studio_quotes(marketplace_request_id,marketplace_business_id,version)
 WHERE marketplace_request_id IS NOT NULL;
CREATE UNIQUE INDEX marketplace_quote_accepted_once ON public.studio_quotes(marketplace_request_id)
 WHERE marketplace_request_id IS NOT NULL AND status IN ('accepted','converted');
ALTER TABLE public.studio_quotes DROP CONSTRAINT studio_quotes_status_check;
ALTER TABLE public.studio_quotes ADD CHECK(status IN ('draft','shared','viewed','accepted','rejected','superseded','converted'));

-- Reuse linked CRM contacts; legacy unlinked customers are never matched by unverified phone alone.
CREATE INDEX marketplace_customer_link ON public.tailor_customers(tailor_business_id,linked_profile_id)
 WHERE linked_profile_id IS NOT NULL AND deleted_at IS NULL;

CREATE FUNCTION public.market_tailoring_request(p_actor uuid,p_id uuid,p_key uuid,p_action text,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE r public.tailoring_requests; cached jsonb; scope text:='marketplace.tailoring.request:'||p_action;
BEGIN
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('id',p_id));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 IF p_action='create' THEN
   INSERT INTO public.tailoring_requests(customer_id,status,notes,desired_date,marketplace_version)
   VALUES(p_actor,'draft',COALESCE(p->>'notes',''),(p->>'desiredDate')::date,1) RETURNING * INTO r;
 ELSE
   SELECT * INTO r FROM public.tailoring_requests WHERE id=p_id AND customer_id=p_actor AND marketplace_version IS NOT NULL FOR UPDATE;
   IF NOT FOUND THEN RETURN NULL; END IF;
   IF r.marketplace_version IS DISTINCT FROM (p->>'version')::int OR r.status NOT IN ('draft','submitted') THEN
     RAISE EXCEPTION 'Refresh this request before changing it.' USING ERRCODE='TP409'; END IF;
   IF p_action='edit' THEN
     UPDATE public.tailoring_requests SET notes=COALESCE(p->>'notes',''),desired_date=(p->>'desiredDate')::date,status='draft',
       expires_at=NULL,marketplace_version=marketplace_version+1 WHERE id=r.id RETURNING * INTO r;
     UPDATE public.tailoring_request_recipients SET active=false WHERE request_id=r.id;
     UPDATE public.studio_quotes SET status='superseded' WHERE marketplace_request_id=r.id AND status IN ('draft','shared','viewed');
     DELETE FROM public.tailoring_request_items WHERE request_id=r.id;
   ELSIF p_action='submit' AND r.status='draft' THEN
     IF NOT EXISTS(SELECT 1 FROM public.tailoring_request_items WHERE request_id=r.id) OR
        (r.desired_date IS NOT NULL AND r.desired_date<(now() AT TIME ZONE 'Asia/Kolkata')::date) THEN
       RAISE EXCEPTION 'Add garments and choose a current completion date.' USING ERRCODE='22023'; END IF;
     INSERT INTO public.tailoring_request_recipients(request_id,business_id)
       SELECT r.id,t.business_id FROM public.market_tailors t WHERE t.id=ANY(ARRAY(
         SELECT value::uuid FROM jsonb_array_elements_text(p->'tailorIds')))
       ON CONFLICT(request_id,business_id) DO UPDATE SET active=true;
     IF NOT FOUND OR (SELECT count(*) FROM public.tailoring_request_recipients WHERE request_id=r.id AND active)<>jsonb_array_length(p->'tailorIds') THEN
       RAISE EXCEPTION 'One or more tailors are no longer accepting marketplace requests.' USING ERRCODE='TP409'; END IF;
     UPDATE public.tailoring_requests SET status='submitted',marketplace_version=marketplace_version+1,
       expires_at=now()+interval '14 days' WHERE id=r.id RETURNING * INTO r;
     INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
       SELECT o.owner_user_id,'order','New tailoring request','Open Studio to review the garment requirements.',
         '/studio/marketplace',jsonb_build_object('requestId',r.id)
       FROM public.tailoring_request_recipients x JOIN public.tailor_businesses t ON t.id=x.business_id
       JOIN public.organizations o ON o.id=t.organization_id WHERE x.request_id=r.id AND x.active;
   ELSIF p_action='withdraw' THEN
     UPDATE public.tailoring_requests SET status='withdrawn',marketplace_version=marketplace_version+1 WHERE id=r.id RETURNING * INTO r;
     UPDATE public.studio_quotes SET status='superseded' WHERE marketplace_request_id=r.id AND status IN ('draft','shared','viewed');
   ELSE RAISE EXCEPTION 'This request action is unavailable.' USING ERRCODE='TP409';
   END IF;
 END IF;
 IF p_action IN ('create','edit') THEN
   INSERT INTO public.tailoring_request_items(request_id,position,garment_type_id,quantity,preferences)
     SELECT r.id,position,(item->>'garmentTypeId')::uuid,(item->>'quantity')::int,item-'garmentTypeId'-'quantity'
     FROM jsonb_array_elements(p->'items') WITH ORDINALITY AS payload(item,position)
     JOIN public.garment_types g ON g.id=(item->>'garmentTypeId')::uuid AND g.is_active;
   IF (SELECT count(*) FROM public.tailoring_request_items WHERE request_id=r.id)<>jsonb_array_length(p->'items')
   THEN RAISE EXCEPTION 'Choose currently active garment types.' USING ERRCODE='22023'; END IF;
 END IF;
 PERFORM public.identity_audit(p_actor,'marketplace.tailoring.request.'||p_action,'tailoring_request',r.id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,
   jsonb_build_object('id',r.id,'status',r.status,'version',r.marketplace_version));
END $$;

CREATE FUNCTION public.market_tailoring_quote(p_actor uuid,p_org uuid,p_id uuid,p_key uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b uuid; r public.tailoring_requests; q public.studio_quotes;
 items jsonb; total bigint; tax_rate integer; cached jsonb; scope text:='marketplace.tailoring.quote:'||p_org;
BEGIN
 b:=public.studio_business(p_actor,p_org,'studio.orders');
 IF b IS NULL THEN RAISE insufficient_privilege; END IF;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('requestId',p_id));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 SELECT request.* INTO r FROM public.tailoring_requests request JOIN public.tailoring_request_recipients x ON x.request_id=request.id
   WHERE request.id=p_id AND x.business_id=b AND x.active FOR UPDATE OF request;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF r.status<>'submitted' OR r.expires_at<=clock_timestamp() OR (p->>'dueDate')::date<(now() AT TIME ZONE 'Asia/Kolkata')::date THEN
   RAISE EXCEPTION 'This request or completion date has expired.' USING ERRCODE='TP409'; END IF;
 SELECT * INTO q FROM public.studio_quotes WHERE marketplace_request_id=r.id AND marketplace_business_id=b ORDER BY version DESC LIMIT 1;
 IF COALESCE(q.version,0) IS DISTINCT FROM (p->>'previousVersion')::int THEN
   RAISE EXCEPTION 'Another quote revision exists. Refresh before submitting.' USING ERRCODE='TP409'; END IF;
 SELECT COALESCE((studio_settings->>'taxBps')::int,0) INTO tax_rate FROM public.tailor_businesses WHERE id=b FOR SHARE;
 WITH commercial AS (
   SELECT i.id,i.position,i.garment_type_id,g.name,i.quantity,i.preferences,
     COALESCE(l.unit_price_minor,g.default_base_price_minor) AS base,
     COALESCE((SELECT sum(value::bigint) FROM jsonb_each_text(charges->'extras')),0)::bigint AS additions,
     COALESCE((charges->>'discountMinor')::bigint,0) AS discount,charges->'extras' AS extras
   FROM public.tailoring_request_items i JOIN public.garment_types g ON g.id=i.garment_type_id AND g.is_active
   JOIN LATERAL (SELECT value AS charges FROM jsonb_array_elements(p->'lines') WHERE value->>'itemId'=i.id::text) quoted ON true
   LEFT JOIN public.studio_price_list l ON l.business_id=b AND l.garment_type_id=g.id WHERE i.request_id=r.id
 ), priced AS (
   SELECT *,base*quantity+additions-discount AS gross FROM commercial
 )
 SELECT jsonb_agg(jsonb_build_object('itemId',id,'garmentTypeId',garment_type_id,'title',name,'quantity',quantity,
   'preferences',preferences,'baseMinor',base::text,'extras',extras,'additionsMinor',additions::text,'discountMinor',discount::text,
   'totalMinor',gross::text,'taxMinor',round(gross::numeric*tax_rate/(10000+tax_rate))::text) ORDER BY position),
   sum(gross)::bigint INTO items,total FROM priced HAVING bool_and(gross>=0);
 IF items IS NULL OR jsonb_array_length(items)<>(SELECT count(*) FROM public.tailoring_request_items WHERE request_id=r.id)
   OR jsonb_array_length(items)<>jsonb_array_length(p->'lines') OR total<=0 OR total>999999999999 THEN
   RAISE EXCEPTION 'Quote every requested garment with an applicable price.' USING ERRCODE='22023'; END IF;
 UPDATE public.studio_quotes SET status='superseded' WHERE id=q.id AND status IN ('shared','viewed');
 INSERT INTO public.studio_quotes(marketplace_request_id,marketplace_business_id,version,status,terms,valid_until,created_by,snapshot)
 VALUES(r.id,b,COALESCE(q.version,0)+1,'shared',p->>'terms',least(r.expires_at,now()+make_interval(days=>(p->>'validDays')::int)),p_actor,
   jsonb_build_object('garments',items,'dueDate',p->>'dueDate','alterationPolicy',p->>'alterationPolicy',
     'trials',p->'trials','totalMinor',total::text,'taxBps',tax_rate,'currency','INR','advanceMinor','0'))
 RETURNING * INTO q;
 INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
   VALUES(r.customer_id,'order','Tailoring quotation received','Review the itemized price and completion date.',
     '/tailoring/requests/'||r.id,jsonb_build_object('requestId',r.id));
 PERFORM public.identity_audit(p_actor,'marketplace.tailoring.quote.submitted','studio_quote',q.id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',q.id,'version',q.version,'status',q.status));
END $$;

CREATE OR REPLACE FUNCTION public.studio_guard_quote() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF TG_OP='DELETE' OR
   (to_jsonb(NEW)-'status'-'approved_at'-'approval_note'-'order_id')<>(to_jsonb(OLD)-'status'-'approved_at'-'approval_note'-'order_id') OR
   (NEW.order_id IS DISTINCT FROM OLD.order_id AND NOT (OLD.order_id IS NULL AND NEW.order_id IS NOT NULL
      AND OLD.marketplace_request_id IS NOT NULL AND OLD.status IN ('shared','viewed') AND NEW.status='accepted'))
 THEN RAISE EXCEPTION 'Quotation versions are immutable.' USING ERRCODE='23514'; END IF;
 RETURN NEW;
END $$;

CREATE FUNCTION public.market_confirm_tailoring(p_actor uuid,p_quote uuid,p_key uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE r public.tailoring_requests; q public.studio_quotes; b public.tailor_businesses; profile public.profiles;
 customer uuid; phone_conflict boolean; order_record jsonb; garments jsonb; order_id_value uuid;
 due_date date; scope text:='marketplace.tailoring.decision'; cached jsonb;
BEGIN
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('quoteId',p_quote));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 SELECT request.* INTO r FROM public.tailoring_requests request
   JOIN public.studio_quotes offer ON offer.marketplace_request_id=request.id
   WHERE offer.id=p_quote AND request.customer_id=p_actor FOR UPDATE OF request;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO q FROM public.studio_quotes WHERE id=p_quote FOR UPDATE;
 IF (p->>'action')='accept' AND q.status='converted' AND q.order_id=r.converted_tailoring_order_id THEN
   RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',q.id,'status','accepted','orderId',q.order_id));
 END IF;
 IF r.status<>'submitted' OR r.expires_at<=clock_timestamp() OR q.valid_until<=clock_timestamp() OR
     q.status NOT IN ('shared','viewed') OR q.version IS DISTINCT FROM (p->>'version')::int THEN
   RAISE EXCEPTION 'This quotation is no longer available.' USING ERRCODE='TP409'; END IF;
 IF (p->>'action') IN ('view','reject') THEN
   UPDATE public.studio_quotes SET status=CASE WHEN p->>'action'='view' THEN 'viewed' ELSE 'rejected' END WHERE id=q.id;
   PERFORM public.identity_audit(p_actor,'marketplace.tailoring.quote.'||(p->>'action'),'studio_quote',q.id,p_request);
   RETURN public.commerce_end_command(p_actor,scope,p_key,
     jsonb_build_object('id',q.id,'status',CASE WHEN p->>'action'='view' THEN 'viewed' ELSE 'rejected' END));
 END IF;
 IF p->>'action' IS DISTINCT FROM 'accept' OR (p->>'shareContact')::boolean IS DISTINCT FROM true OR
     q.snapshot->>'totalMinor' IS DISTINCT FROM p->>'totalMinor' OR q.snapshot->>'advanceMinor' IS DISTINCT FROM '0'
 THEN RAISE EXCEPTION 'Confirm the exact price and contact sharing before booking.' USING ERRCODE='TP409'; END IF;

 -- Lock the Studio business row while checking capacity and linking the CRM contact.
 SELECT t.* INTO b FROM public.tailor_businesses t JOIN public.market_tailors mt ON mt.business_id=t.id
   WHERE t.id=q.marketplace_business_id FOR UPDATE OF t;
 IF NOT FOUND OR b.marketplace_daily_capacity IS NULL THEN
   RAISE EXCEPTION 'The tailor has not configured marketplace booking capacity.' USING ERRCODE='TP409'; END IF;
 due_date:=(q.snapshot->>'dueDate')::date;
 IF due_date<(now() AT TIME ZONE 'Asia/Kolkata')::date OR (
   SELECT COALESCE(sum(g.quantity),0) FROM public.tailoring_orders o
    JOIN public.tailoring_order_items g ON g.tailoring_order_id=o.id AND g.item_status<>'cancelled'
    WHERE o.tailor_business_id=b.id AND (o.delivery_due_at AT TIME ZONE 'Asia/Kolkata')::date=due_date
      AND o.status NOT IN ('cancelled','draft')
      AND EXISTS(SELECT 1 FROM public.tailoring_requests linked WHERE linked.converted_tailoring_order_id=o.id
        AND linked.marketplace_version IS NOT NULL)
 )+(SELECT sum((value->>'quantity')::integer) FROM jsonb_array_elements(q.snapshot->'garments'))>b.marketplace_daily_capacity
 THEN RAISE EXCEPTION 'The proposed completion date is no longer available.' USING ERRCODE='TP409'; END IF;

 SELECT * INTO profile FROM public.profiles WHERE id=p_actor AND account_status='active';
 IF NOT FOUND OR profile.phone_e164 IS NULL OR NOT profile.phone_verified THEN
   RAISE EXCEPTION 'A verified phone number is required for the Studio booking contact.' USING ERRCODE='TP409'; END IF;
 SELECT count(*)<>1,(array_agg(id))[1] INTO phone_conflict,customer FROM public.tailor_customers
   WHERE tailor_business_id=b.id AND linked_profile_id=p_actor AND deleted_at IS NULL;
 IF phone_conflict AND customer IS NOT NULL THEN
   RAISE EXCEPTION 'Studio must resolve duplicate linked customer records before booking.' USING ERRCODE='TP409'; END IF;
 IF customer IS NULL THEN
   INSERT INTO public.tailor_customers(tailor_business_id,linked_profile_id,full_name,phone_e164)
   VALUES(b.id,p_actor,profile.full_name,profile.phone_e164) ON CONFLICT(tailor_business_id,phone_e164) DO NOTHING
   RETURNING id INTO customer;
   IF customer IS NULL THEN RAISE EXCEPTION 'Studio must verify the existing phone record before booking.' USING ERRCODE='TP409'; END IF;
 END IF;

 SELECT jsonb_agg((value-'preferences'-'extras'-'itemId'-'taxMinor'-'totalMinor'-'baseMinor')||
   jsonb_build_object('fit',value->'preferences'->'fit','fabric',value->'preferences'->'fabricSource',
     'instructions',value->'preferences'->'instructions','customization',jsonb_strip_nulls(jsonb_build_object(
       'neckline',value->'preferences'->'neckline','sleeve',value->'preferences'->'sleeve'))))
 INTO garments FROM jsonb_array_elements(q.snapshot->'garments') WITH ORDINALITY;
 order_record:=public.studio_create_order(q.created_by,b.organization_id,q.id,
   jsonb_build_object('customerId',customer,'priority','normal','dueAt',(due_date+time '18:00') AT TIME ZONE 'Asia/Kolkata',
     'notes',r.notes,'garments',garments),p_request);
 order_id_value:=(order_record->>'id')::uuid;
 IF order_id_value IS NULL OR order_record->>'totalMinor' IS DISTINCT FROM q.snapshot->>'totalMinor' OR EXISTS(
   SELECT garment_type_id,quantity,pricing_snapshot->>'baseMinor',pricing_snapshot->>'totalMinor',pricing_snapshot->>'taxMinor'
   FROM public.tailoring_order_items WHERE tailoring_order_id=order_id_value
   EXCEPT ALL
   SELECT (value->>'garmentTypeId')::uuid,(value->>'quantity')::int,value->>'baseMinor',value->>'totalMinor',value->>'taxMinor'
   FROM jsonb_array_elements(q.snapshot->'garments')
 ) THEN RAISE EXCEPTION 'Studio pricing changed. Ask for a fresh quotation.' USING ERRCODE='TP409'; END IF;
 UPDATE public.studio_quotes SET order_id=order_id_value,status='accepted',approved_at=now() WHERE id=q.id;
 PERFORM public.studio_confirm_order(q.created_by,b.organization_id,order_id_value,1,p_request);
 UPDATE public.studio_quotes SET status='superseded' WHERE marketplace_request_id=r.id AND id<>q.id AND status IN ('draft','shared','viewed');
 UPDATE public.tailoring_requests SET status='converted_to_order',tailor_business_id=b.id,
   converted_tailoring_order_id=order_id_value,marketplace_version=marketplace_version+1 WHERE id=r.id;
 INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
   VALUES(p_actor,'order','Tailoring booking confirmed','Track your garments and appointments from the order.',
     '/tailoring/bookings/'||order_id_value,jsonb_build_object('orderId',order_id_value));
 PERFORM public.identity_audit(p_actor,'marketplace.tailoring.quote.accepted','studio_quote',q.id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',q.id,'status','accepted','orderId',order_id_value));
END $$;

CREATE FUNCTION public.market_tailoring_capacity(p_actor uuid,p_org uuid,p_capacity int,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b uuid;
BEGIN
 b:=public.studio_business(p_actor,p_org,'studio.settings');
 IF b IS NULL THEN RETURN NULL; END IF;
 UPDATE public.tailor_businesses SET marketplace_daily_capacity=p_capacity WHERE id=b;
 PERFORM public.identity_audit(p_actor,'marketplace.tailoring.capacity.saved','tailor_business',b,p_request);
 RETURN jsonb_build_object('id',b,'dailyCapacity',p_capacity);
END $$;

REVOKE ALL ON public.tailoring_requests,public.tailoring_request_items,public.tailoring_request_recipients FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.market_tailoring_request(uuid,uuid,uuid,text,jsonb,text),
 public.market_tailoring_quote(uuid,uuid,uuid,uuid,jsonb,text),public.market_confirm_tailoring(uuid,uuid,uuid,jsonb,text),
 public.market_tailoring_capacity(uuid,uuid,int,text) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  CREATE POLICY market_request_api ON public.tailoring_requests FOR SELECT TO tailorpath_api USING (true);
  CREATE POLICY market_request_item_api ON public.tailoring_request_items FOR SELECT TO tailorpath_api USING (true);
  CREATE POLICY market_request_recipient_api ON public.tailoring_request_recipients FOR SELECT TO tailorpath_api USING (true);
  GRANT SELECT ON public.market_tailors,public.tailoring_requests,public.tailoring_request_items,public.tailoring_request_recipients TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.market_tailoring_request(uuid,uuid,uuid,text,jsonb,text),
   public.market_tailoring_quote(uuid,uuid,uuid,uuid,jsonb,text),public.market_confirm_tailoring(uuid,uuid,uuid,jsonb,text),
   public.market_tailoring_capacity(uuid,uuid,int,text) TO tailorpath_api;
 END IF;
END
$migration$;

CREATE TABLE public.tailoring_quote_messages (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),quote_id uuid NOT NULL REFERENCES public.studio_quotes(id),
 actor_id uuid NOT NULL REFERENCES public.profiles(id),from_customer boolean NOT NULL,
 message text NOT NULL CHECK(char_length(message) BETWEEN 1 AND 1200),created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX tailoring_quote_message_order ON public.tailoring_quote_messages(quote_id,id);
ALTER TABLE public.tailoring_quote_messages ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.tailoring_quote_messages FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.market_tailoring_quote_access(p_actor uuid,p_org uuid,p_quote uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT EXISTS(SELECT 1 FROM public.studio_quotes q JOIN public.tailoring_requests r ON r.id=q.marketplace_request_id
   JOIN public.tailor_businesses b ON b.id=q.marketplace_business_id
   JOIN public.tailoring_request_recipients recipient ON recipient.request_id=r.id AND recipient.business_id=b.id
   WHERE q.id=p_quote AND (r.customer_id=p_actor OR (
      b.organization_id=p_org AND public.identity_org_permission(p_actor,p_org,'studio.orders')
      AND recipient.active AND (
         (r.status='submitted' AND r.expires_at>now()) OR
         (r.status='converted_to_order' AND r.tailor_business_id=b.id)
      )
   )))
$$;
CREATE FUNCTION public.market_tailoring_message(p_actor uuid,p_org uuid,p_quote uuid,p_key uuid,p_message text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE r public.tailoring_requests; q public.studio_quotes; saved uuid; own boolean; recipient uuid; cached jsonb;
 scope text:='marketplace.tailoring.message';
BEGIN
 IF NOT public.market_tailoring_quote_access(p_actor,p_org,p_quote) THEN RETURN NULL; END IF;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('quoteId',p_quote,'message',p_message));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 SELECT request.* INTO r FROM public.tailoring_requests request JOIN public.studio_quotes offer ON offer.marketplace_request_id=request.id
  WHERE offer.id=p_quote FOR UPDATE OF request;
 SELECT * INTO q FROM public.studio_quotes WHERE id=p_quote;
 IF NOT public.market_tailoring_quote_access(p_actor,p_org,p_quote) THEN RETURN NULL; END IF;
 IF r.status<>'submitted' OR r.expires_at<=clock_timestamp() OR q.valid_until<=clock_timestamp() OR q.status NOT IN ('shared','viewed') THEN
   RAISE EXCEPTION 'This quotation is closed to new messages.' USING ERRCODE='TP409'; END IF;
 IF (SELECT count(*) FROM public.tailoring_quote_messages WHERE quote_id=p_quote)>=100 THEN
   RAISE EXCEPTION 'This quotation reached its clarification limit.' USING ERRCODE='TP409'; END IF;
 own:=r.customer_id=p_actor;
 INSERT INTO public.tailoring_quote_messages(quote_id,actor_id,from_customer,message)
 VALUES(q.id,p_actor,own,p_message) RETURNING id INTO saved;
 SELECT CASE WHEN own THEN o.owner_user_id ELSE r.customer_id END INTO recipient
 FROM public.tailor_businesses t JOIN public.organizations o ON o.id=t.organization_id WHERE t.id=q.marketplace_business_id;
 INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
 VALUES(recipient,'order','New quotation clarification','Open the quotation to read the message.',
   CASE WHEN own THEN '/studio/marketplace' ELSE '/tailoring/requests/'||r.id END,jsonb_build_object('quoteId',q.id));
 PERFORM public.identity_audit(p_actor,'marketplace.tailoring.clarified','studio_quote',q.id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',saved));
END $$;

REVOKE ALL ON FUNCTION public.market_tailoring_quote_access(uuid,uuid,uuid),
 public.market_tailoring_message(uuid,uuid,uuid,uuid,text,text) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  CREATE POLICY tailoring_quote_message_api ON public.tailoring_quote_messages FOR SELECT TO tailorpath_api USING (true);
  GRANT SELECT ON public.tailoring_quote_messages TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.market_tailoring_quote_access(uuid,uuid,uuid),
   public.market_tailoring_message(uuid,uuid,uuid,uuid,text,text) TO tailorpath_api;
 END IF;
END
$migration$;
