CREATE FUNCTION public.market_admin_save(p_actor uuid,p_kind text,p_id uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE output jsonb; attr uuid; target uuid:=COALESCE(p_id,gen_random_uuid());
BEGIN
 IF NOT public.identity_has_permission(p_actor,'marketplace.manage') THEN RAISE insufficient_privilege; END IF;
 CASE p_kind
 WHEN 'category' THEN
   IF p_id IS NULL OR EXISTS(SELECT 1 FROM public.categories WHERE id=p_id) THEN
     INSERT INTO public.categories(id,parent_id,slug,name,description,image_url,sort_order,is_active,is_featured)
     VALUES(target,(p->>'parentId')::uuid,p->>'slug',p->>'name',p->>'description',p->>'imageUrl',(p->>'sortOrder')::int,
        (p->>'active')::boolean,(p->>'featured')::boolean)
     ON CONFLICT(id) DO UPDATE SET (parent_id,slug,name,description,image_url,sort_order,is_active,is_featured)=
       (EXCLUDED.parent_id,EXCLUDED.slug,EXCLUDED.name,EXCLUDED.description,EXCLUDED.image_url,EXCLUDED.sort_order,EXCLUDED.is_active,EXCLUDED.is_featured)
     RETURNING to_jsonb(categories) INTO output;
   END IF;
 WHEN 'brand' THEN
   IF p_id IS NULL OR EXISTS(SELECT 1 FROM public.brands WHERE id=p_id) THEN
     INSERT INTO public.brands(id,slug,name,logo_url,website_url,is_active)
     VALUES(target,p->>'slug',p->>'name',p->>'logoUrl',p->>'websiteUrl',(p->>'active')::boolean)
     ON CONFLICT(id) DO UPDATE SET (slug,name,logo_url,website_url,is_active)=
       (EXCLUDED.slug,EXCLUDED.name,EXCLUDED.logo_url,EXCLUDED.website_url,EXCLUDED.is_active)
     RETURNING to_jsonb(brands) INTO output;
   END IF;
 WHEN 'attribute' THEN
   SELECT id INTO attr FROM public.product_attributes WHERE code=p->>'code' FOR UPDATE;
   IF EXISTS(SELECT 1 FROM public.product_attributes WHERE id=attr AND data_type<>p->>'type')
   AND (EXISTS(SELECT 1 FROM public.product_attribute_values WHERE attribute_id=attr)
     OR EXISTS(SELECT 1 FROM public.variant_attribute_values WHERE attribute_id=attr)) THEN
     RAISE EXCEPTION 'An attribute in use keeps its data type' USING ERRCODE='TP409';
   END IF;
   INSERT INTO public.product_attributes(code,name,data_type,is_searchable,is_filterable)
   VALUES(p->>'code',p->>'name',p->>'type',(p->>'searchable')::boolean,(p->>'filterable')::boolean)
   ON CONFLICT(code) DO UPDATE SET (name,data_type,is_searchable,is_filterable)=
      (EXCLUDED.name,EXCLUDED.data_type,EXCLUDED.is_searchable,EXCLUDED.is_filterable) RETURNING id INTO attr;
   INSERT INTO public.category_attributes(category_id,attribute_id,required,variant)
   VALUES((p->>'categoryId')::uuid,attr,(p->>'required')::boolean,(p->>'variant')::boolean)
   ON CONFLICT(category_id,attribute_id) DO UPDATE SET(required,variant)=(EXCLUDED.required,EXCLUDED.variant);
   INSERT INTO public.attribute_options(attribute_id,value,label)
   SELECT attr,value->>'value',value->>'label' FROM jsonb_array_elements(p->'options')
    ON CONFLICT(attribute_id,value) DO UPDATE SET label=EXCLUDED.label;
   PERFORM public.market_index_product(id) FROM public.products x WHERE EXISTS(
      SELECT 1 FROM public.product_attribute_values pv WHERE pv.product_id=x.id AND pv.attribute_id=attr
   ) OR EXISTS(SELECT 1 FROM public.product_variants v JOIN public.variant_attribute_values av ON av.variant_id=v.id
      WHERE v.product_id=x.id AND av.attribute_id=attr);
   target:=attr;
   output:=jsonb_build_object('id',attr);
 WHEN 'collection' THEN
   IF p_id IS NULL OR EXISTS(SELECT 1 FROM public.product_collections WHERE id=p_id AND vendor_id IS NULL) THEN
     INSERT INTO public.product_collections(id,slug,title,description,active,featured,sort_order)
      VALUES(target,p->>'slug',p->>'title',p->>'description',(p->>'active')::boolean,(p->>'featured')::boolean,(p->>'sortOrder')::integer)
      ON CONFLICT(id) DO UPDATE SET (slug,title,description,active,featured,sort_order)=
       (EXCLUDED.slug,EXCLUDED.title,EXCLUDED.description,EXCLUDED.active,EXCLUDED.featured,EXCLUDED.sort_order)
      RETURNING to_jsonb(product_collections) INTO output;
     DELETE FROM public.collection_items WHERE collection_id=target;
     INSERT INTO public.collection_items(collection_id,product_id,sort_order)
       SELECT target,value::uuid,n FROM jsonb_array_elements_text(p->'products') WITH ORDINALITY j(value,n);
   END IF;
 WHEN 'homepage' THEN
   INSERT INTO public.homepage_sections(title,collection_id,sort_order,active)
    VALUES(p->>'title',(p->>'collectionId')::uuid,(p->>'sortOrder')::integer,(p->>'active')::boolean)
    ON CONFLICT(collection_id) DO UPDATE SET (title,sort_order,active)=(EXCLUDED.title,EXCLUDED.sort_order,EXCLUDED.active)
    RETURNING id,to_jsonb(homepage_sections) INTO target,output;
 WHEN 'banner' THEN
   IF p_id IS NULL OR EXISTS(SELECT 1 FROM public.banners WHERE id=p_id AND placement IN ('home_hero','shop_top')) THEN
     INSERT INTO public.banners(id,placement,title,subtitle,image_url,deep_link,sort_order,is_active)
     VALUES(target,'shop_top',p->>'title',p->>'subtitle',p->>'imageUrl',
       CASE WHEN p->>'collectionId' IS NOT NULL THEN '/collection/'||(p->>'collectionId') END,
       (p->>'sortOrder')::integer,(p->>'active')::boolean)
     ON CONFLICT(id) DO UPDATE SET (title,subtitle,image_url,deep_link,sort_order,is_active)=
       (EXCLUDED.title,EXCLUDED.subtitle,EXCLUDED.image_url,EXCLUDED.deep_link,EXCLUDED.sort_order,EXCLUDED.is_active)
     RETURNING to_jsonb(banners) INTO output;
   END IF;
 WHEN 'synonym' THEN
   INSERT INTO public.search_synonyms(term,replacement) VALUES(public.market_normalize(p->>'term'),public.market_normalize(p->>'replacement'))
    ON CONFLICT(term) DO UPDATE SET replacement=EXCLUDED.replacement RETURNING to_jsonb(search_synonyms) INTO output;
 WHEN 'offer' THEN
   UPDATE public.vendor_offers SET moderation_status=p->>'status' WHERE id=p_id RETURNING to_jsonb(vendor_offers) INTO output;
 WHEN 'offer_mrp' THEN
   UPDATE public.vendor_offers SET mrp_verified_at=CASE WHEN (p->>'verified')::boolean THEN now() END,
    mrp_verified_by=CASE WHEN (p->>'verified')::boolean THEN p_actor END
   WHERE id=p_id AND mrp_minor=(p->>'mrpMinor')::bigint RETURNING to_jsonb(vendor_offers) INTO output;
 ELSE RAISE invalid_parameter_value;
 END CASE;
 IF output IS NOT NULL THEN PERFORM public.identity_audit(p_actor,'marketplace.'||p_kind||'.saved',p_kind,target,p_request,p); END IF;
 RETURN output;
END $$;

CREATE FUNCTION public.market_media_change(p_actor uuid,p_org uuid,p_product uuid,p_media uuid,p_action text,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE seller uuid; product public.products; asset public.product_media; vid uuid; replacing uuid;
BEGIN
 IF p_org IS NULL THEN
   IF NOT public.identity_has_permission(p_actor,'marketplace.manage') THEN RAISE insufficient_privilege; END IF;
 ELSE
   seller:=public.market_vendor(p_actor,p_org,'marketplace.catalog');
 END IF;
 SELECT * INTO product FROM public.products WHERE id=p_product AND deleted_at IS NULL
  AND (seller IS NULL OR proposed_by_vendor_id=seller) FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF seller IS NOT NULL AND (product.moderation_status NOT IN ('draft','rejected','changes_requested') OR product.published_at IS NOT NULL)
 THEN RAISE EXCEPTION 'Media changes require an editable draft' USING ERRCODE='TP409'; END IF;
 SELECT * INTO asset FROM public.product_media WHERE id=p_media AND product_id=p_product;
 CASE p_action
 WHEN 'begin' THEN
   IF product.moderation_status IN ('archived','submitted','under_review','pending','published','approved')
   THEN RAISE EXCEPTION 'Upload media while the product is an editable draft' USING ERRCODE='TP409'; END IF;
   vid:=(p->>'variantId')::uuid;
   IF vid IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.product_variants WHERE id=vid AND product_id=p_product AND is_active)
   THEN RAISE invalid_parameter_value; END IF;
   IF (SELECT count(*) FROM public.product_media WHERE product_id=p_product AND moderation_status IN ('uploading','pending','approved'))>=36
   THEN RAISE EXCEPTION 'Remove one image before adding another' USING ERRCODE='TP409'; END IF;
   INSERT INTO public.product_media(id,product_id,variant_id,storage_path,alt_text,sort_order,is_primary,moderation_status,uploaded_by)
   VALUES(p_media,p_product,vid,p_product::text||'/'||p_media::text,p->>'alt',(p->>'order')::integer,
     (p->>'primary')::boolean,'uploading',p_actor) RETURNING * INTO asset;
 WHEN 'finish' THEN
   IF asset.moderation_status IS DISTINCT FROM 'uploading' OR asset.uploaded_by IS DISTINCT FROM p_actor THEN RETURN NULL; END IF;
   replacing:=(p->>'replace')::uuid;
   IF replacing IS NOT NULL THEN
     UPDATE public.product_media SET moderation_status='removed',is_primary=false WHERE id=replacing
       AND product_id=p_product AND moderation_status IN ('pending','approved');
     IF NOT FOUND THEN RAISE EXCEPTION 'Replacement image is outside this catalog draft' USING ERRCODE='TP409'; END IF;
   END IF;
   IF asset.is_primary THEN UPDATE public.product_media SET is_primary=false
     WHERE product_id=p_product AND variant_id IS NOT DISTINCT FROM asset.variant_id AND id<>p_media; END IF;
   UPDATE public.product_media SET moderation_status='pending' WHERE id=p_media RETURNING * INTO asset;
 WHEN 'edit' THEN
   IF asset.moderation_status NOT IN ('pending','approved') OR asset.id IS NULL THEN RETURN NULL; END IF;
   vid:=(p->>'variantId')::uuid;
   IF vid IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.product_variants WHERE id=vid AND product_id=p_product AND is_active)
   THEN RAISE invalid_parameter_value; END IF;
   IF (p->>'primary')::boolean THEN UPDATE public.product_media SET is_primary=false
     WHERE product_id=p_product AND variant_id IS NOT DISTINCT FROM vid AND id<>p_media; END IF;
   UPDATE public.product_media SET variant_id=vid,alt_text=p->>'alt',sort_order=(p->>'order')::integer,
    is_primary=(p->>'primary')::boolean WHERE id=p_media RETURNING * INTO asset;
 WHEN 'approve','reject' THEN
   IF seller IS NOT NULL THEN RAISE insufficient_privilege; END IF;
   IF asset.moderation_status IS DISTINCT FROM 'pending' THEN RETURN NULL; END IF;
   UPDATE public.product_media SET moderation_status=CASE WHEN p_action='approve' THEN 'approved' ELSE 'rejected' END
    WHERE id=p_media RETURNING * INTO asset;
 WHEN 'remove' THEN
   IF asset.id IS NULL THEN RETURN NULL; END IF;
   UPDATE public.product_media SET moderation_status='removed',is_primary=false WHERE id=p_media RETURNING * INTO asset;
 ELSE RAISE invalid_parameter_value;
 END CASE;
 PERFORM public.identity_audit(p_actor,'marketplace.media.'||p_action,'product_media',p_media,p_request);
 RETURN to_jsonb(asset)-'public_url';
END $$;

CREATE FUNCTION public.market_wishlist_add(p_user uuid,p_products uuid[])
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE list uuid;
BEGIN
 INSERT INTO public.wishlists(user_id) VALUES(p_user) ON CONFLICT(user_id) DO UPDATE SET user_id=EXCLUDED.user_id RETURNING id INTO list;
 INSERT INTO public.wishlist_items(wishlist_id,product_id)
 SELECT list,id FROM public.market_products WHERE id=ANY(p_products) ON CONFLICT DO NOTHING;
 RETURN jsonb_build_object('saved',COALESCE((SELECT jsonb_agg(product_id) FROM public.wishlist_items
   WHERE wishlist_id=list AND product_id=ANY(p_products)),'[]'));
END $$;

CREATE FUNCTION public.market_recent(p_user uuid,p_product uuid) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 PERFORM 1 FROM public.profiles WHERE id=p_user FOR UPDATE;
 INSERT INTO public.recently_viewed_products(user_id,product_id)
 SELECT p_user,id FROM public.market_products WHERE id=p_product
 ON CONFLICT(user_id,product_id) DO UPDATE SET viewed_at=now();
 DELETE FROM public.recently_viewed_products WHERE user_id=p_user AND product_id IN (
   SELECT product_id FROM public.recently_viewed_products WHERE user_id=p_user ORDER BY viewed_at DESC,product_id DESC OFFSET 100
 );
 RETURN jsonb_build_object('saved',true);
END $$;

CREATE TABLE public.catalog_imports (
 id uuid PRIMARY KEY, vendor_id uuid NOT NULL REFERENCES public.vendors(id), organization_id uuid NOT NULL REFERENCES public.organizations(id),
 actor_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL, input jsonb NOT NULL, state text NOT NULL DEFAULT 'queued'
 CHECK(state IN ('queued','completed','failed')), result jsonb, created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.catalog_imports ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.catalog_imports FROM PUBLIC,anon,authenticated;
CREATE TRIGGER trg_catalog_import_updated BEFORE UPDATE ON public.catalog_imports FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE FUNCTION public.market_begin_import(p_actor uuid,p_org uuid,p_id uuid,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE seller uuid; job public.catalog_imports;
BEGIN
 seller:=public.market_vendor(p_actor,p_org,'marketplace.offers');
 IF jsonb_array_length(p_input->'offers') NOT BETWEEN 1 AND 100 THEN RAISE invalid_parameter_value; END IF;
 INSERT INTO public.catalog_imports(id,vendor_id,organization_id,actor_id,input) VALUES(p_id,seller,p_org,p_actor,p_input)
  ON CONFLICT DO NOTHING RETURNING * INTO job;
 IF FOUND THEN
   INSERT INTO public.background_jobs(job_type,payload) VALUES('marketplace.offer_import',jsonb_build_object('id',p_id));
 ELSE
   SELECT * INTO job FROM public.catalog_imports WHERE id=p_id AND vendor_id=seller FOR UPDATE;
   IF NOT FOUND THEN RETURN NULL; END IF;
   IF job.input<>p_input THEN RAISE EXCEPTION 'This key was used for a different CSV' USING ERRCODE='TP410'; END IF;
 END IF;
 RETURN jsonb_build_object('id',p_id,'state',job.state);
END $$;

CREATE FUNCTION public.market_run_import(p_id uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE job public.catalog_imports; item jsonb; applied int:=0; index int:=0; failure text;
BEGIN
 SELECT * INTO job FROM public.catalog_imports WHERE id=p_id FOR UPDATE;
 IF NOT FOUND OR job.state<>'queued' THEN RETURN; END IF;
 BEGIN
   FOR item IN SELECT value FROM jsonb_array_elements(job.input->'offers') LOOP
     index:=index+1;
     IF public.market_offer(job.actor_id,job.organization_id,gen_random_uuid(),item,'catalog-import:'||p_id) IS NULL
     THEN RAISE EXCEPTION 'Matching variant is no longer eligible' USING ERRCODE='22023'; END IF;
     applied:=applied+1;
   END LOOP;
   UPDATE public.catalog_imports SET state='completed',result=jsonb_build_object('created',applied) WHERE id=p_id;
 EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value OR unique_violation OR foreign_key_violation
   OR check_violation OR SQLSTATE 'TP409' THEN
   GET STACKED DIAGNOSTICS failure = MESSAGE_TEXT;
   UPDATE public.catalog_imports SET state='failed',result=jsonb_build_object('row',index+1,'message',failure,'created',0) WHERE id=p_id;
 END;
END $$;

REVOKE ALL ON FUNCTION public.market_admin_save(uuid,text,uuid,jsonb,text),public.market_media_change(uuid,uuid,uuid,uuid,text,jsonb,text),
 public.market_wishlist_add(uuid,uuid[]),public.market_recent(uuid,uuid),public.market_begin_import(uuid,uuid,uuid,jsonb),
 public.market_run_import(uuid) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
   GRANT EXECUTE ON FUNCTION public.market_admin_save(uuid,text,uuid,jsonb,text),public.market_media_change(uuid,uuid,uuid,uuid,text,jsonb,text),
    public.market_wishlist_add(uuid,uuid[]),public.market_recent(uuid,uuid),public.market_begin_import(uuid,uuid,uuid,jsonb) TO tailorpath_api;
   GRANT SELECT ON public.catalog_imports TO tailorpath_api;
 END IF;
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
   GRANT EXECUTE ON FUNCTION public.market_run_import(uuid),public.release_expired_inventory_reservations() TO tailorpath_worker;
   GRANT SELECT ON public.product_media TO tailorpath_worker;
   GRANT DELETE ON public.product_media,public.search_events TO tailorpath_worker;
 END IF;
END $$;
