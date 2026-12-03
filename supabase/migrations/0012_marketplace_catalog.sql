-- Extend the foundation marketplace tables and preserve existing identifiers.
ALTER TABLE public.categories ADD COLUMN is_featured boolean NOT NULL DEFAULT false;
ALTER TABLE public.brands ADD COLUMN updated_at timestamptz NOT NULL DEFAULT now();
CREATE TRIGGER trg_brands_updated_at BEFORE UPDATE ON public.brands FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- An advisory transaction lock serializes hierarchy edits from different operators.
CREATE FUNCTION public.market_category_tree_guard() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.parent_id IS NULL OR (TG_OP='UPDATE' AND NEW.parent_id IS NOT DISTINCT FROM OLD.parent_id) THEN RETURN NEW; END IF;
 PERFORM pg_advisory_xact_lock(21083003);
 IF NEW.parent_id=NEW.id OR EXISTS (
   WITH RECURSIVE ancestors AS (
     SELECT id,parent_id FROM public.categories WHERE id=NEW.parent_id
     UNION
     SELECT c.id,c.parent_id FROM public.categories c JOIN ancestors a ON a.parent_id=c.id
   ) SELECT 1 FROM ancestors WHERE id=NEW.id
 ) THEN RAISE EXCEPTION 'A category cannot be its own ancestor' USING ERRCODE='TP409'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_market_category_tree BEFORE INSERT OR UPDATE OF parent_id ON public.categories
 FOR EACH ROW EXECUTE FUNCTION public.market_category_tree_guard();

CREATE VIEW public.market_categories AS
WITH RECURSIVE tree AS (
 SELECT c.*,ARRAY[c.id] AS path_ids,ARRAY[c.slug] AS path_slugs,ARRAY[c.name] AS path_names
 FROM public.categories c WHERE c.parent_id IS NULL AND c.is_active
 UNION ALL
 SELECT c.*,t.path_ids||c.id,t.path_slugs||c.slug,t.path_names||c.name
 FROM public.categories c JOIN tree t ON c.parent_id=t.id WHERE c.is_active
)
SELECT * FROM tree;

ALTER TABLE public.products
 ADD COLUMN proposed_by_vendor_id uuid REFERENCES public.vendors(id) ON DELETE RESTRICT,
 ADD COLUMN manufacturer text, ADD COLUMN model_number text, ADD COLUMN country_of_origin char(2),
 ADD COLUMN warranty text, ADD COLUMN care_instructions text, ADD COLUMN compatibility text,
 ADD COLUMN condition text NOT NULL DEFAULT 'new' CHECK (condition IN ('new','refurbished','used')),
 ADD COLUMN published_at timestamptz,
 ADD COLUMN revision integer NOT NULL DEFAULT 1 CHECK (revision>0);
ALTER TABLE public.products DROP CONSTRAINT products_moderation_status_check;
ALTER TABLE public.products ADD CHECK (moderation_status IN
 ('draft','pending','submitted','under_review','approved','published','changes_requested','rejected','unpublished','archived'));
ALTER TABLE public.products ALTER COLUMN moderation_status SET DEFAULT 'draft';
UPDATE public.products SET published_at=created_at WHERE moderation_status='approved';
CREATE INDEX market_products_vendor ON public.products(proposed_by_vendor_id,id);
CREATE INDEX market_products_brand ON public.products(brand_id,id);
CREATE INDEX market_products_published ON public.products(published_at DESC,id DESC)
 WHERE moderation_status IN ('published','approved') AND deleted_at IS NULL;

CREATE TABLE public.product_revisions (
 product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
 revision integer NOT NULL, snapshot jsonb NOT NULL,
 actor_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
 created_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY(product_id,revision)
);
INSERT INTO public.product_revisions(product_id,revision,snapshot)
 SELECT id,revision,to_jsonb(p)-'search_vector' FROM public.products p;

CREATE TABLE public.catalog_review_history (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
 revision integer NOT NULL, previous_status text NOT NULL, next_status text NOT NULL,
 actor_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL, reason text,
 created_at timestamptz NOT NULL DEFAULT now(),
 FOREIGN KEY(product_id,revision) REFERENCES public.product_revisions(product_id,revision)
);
CREATE INDEX market_reviews_product ON public.catalog_review_history(product_id,created_at DESC);

ALTER TABLE public.product_attributes ADD COLUMN is_searchable boolean NOT NULL DEFAULT true;
CREATE TABLE public.category_attributes (
 category_id uuid NOT NULL REFERENCES public.categories(id) ON DELETE CASCADE,
 attribute_id uuid NOT NULL REFERENCES public.product_attributes(id) ON DELETE RESTRICT,
 required boolean NOT NULL DEFAULT false, variant boolean NOT NULL DEFAULT false,
 sort_order integer NOT NULL DEFAULT 0, PRIMARY KEY(category_id,attribute_id)
);
CREATE TABLE public.attribute_options (
 attribute_id uuid NOT NULL REFERENCES public.product_attributes(id) ON DELETE CASCADE,
 value text NOT NULL CHECK (btrim(value)<>''), label text NOT NULL, PRIMARY KEY(attribute_id,value)
);
CREATE INDEX market_product_attribute_filter ON public.product_attribute_values(attribute_id,value_text,product_id);

CREATE TABLE public.measurement_units (
 code text PRIMARY KEY, dimension text NOT NULL CHECK (dimension IN ('count','length','mass')),
 base_factor numeric NOT NULL CHECK (base_factor>0), fractional boolean NOT NULL
);
INSERT INTO public.measurement_units VALUES
 ('piece','count',1,false),('pair','count',2,false),('set','count',1,false),('pack','count',1,false),
 ('box','count',1,false),('spool','count',1,false),('roll','count',1,false),
 ('meter','length',1,true),('centimeter','length',0.01,true),('yard','length',0.9144,true),
 ('kilogram','mass',1000,true),('gram','mass',1,true);

ALTER TABLE public.product_variants ADD COLUMN inventory_unit text NOT NULL DEFAULT 'piece' REFERENCES public.measurement_units(code),
 ADD COLUMN specifications jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(specifications)='object'),
 ADD COLUMN combination jsonb CHECK (combination IS NULL OR jsonb_typeof(combination)='object'),
 ADD CONSTRAINT market_variant_product_unique UNIQUE(id,product_id);
CREATE FUNCTION public.market_variant_combination_key(values_by_code jsonb) RETURNS jsonb
 LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog,public AS $$
 SELECT COALESCE(jsonb_object_agg(key,lower(btrim(value))),'{}') FROM jsonb_each_text(values_by_code)
$$;
REVOKE ALL ON FUNCTION public.market_variant_combination_key(jsonb),public.market_category_tree_guard()
 FROM PUBLIC,anon,authenticated;
CREATE UNIQUE INDEX market_variant_combination ON public.product_variants(product_id,public.market_variant_combination_key(combination))
 WHERE combination IS NOT NULL AND is_active;
CREATE TABLE public.variant_attribute_values (
 variant_id uuid NOT NULL REFERENCES public.product_variants(id) ON DELETE CASCADE,
 attribute_id uuid NOT NULL REFERENCES public.product_attributes(id) ON DELETE RESTRICT,
 value_text text NOT NULL, PRIMARY KEY(variant_id,attribute_id)
);
CREATE INDEX market_variant_attribute_filter ON public.variant_attribute_values(attribute_id,value_text,variant_id);

-- Media remains private. Public reads only return approved image identifiers.
ALTER TABLE public.product_media ALTER COLUMN public_url DROP NOT NULL;
ALTER TABLE public.product_media ADD COLUMN moderation_status text NOT NULL DEFAULT 'pending'
 CHECK (moderation_status IN ('uploading','pending','approved','rejected','removed'));
ALTER TABLE public.product_media ADD COLUMN is_primary boolean NOT NULL DEFAULT false;
ALTER TABLE public.product_media ADD COLUMN uploaded_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL;
ALTER TABLE public.product_media ADD CONSTRAINT market_media_variant_product
 FOREIGN KEY(variant_id,product_id) REFERENCES public.product_variants(id,product_id) NOT VALID;
CREATE UNIQUE INDEX market_media_primary ON public.product_media(product_id,COALESCE(variant_id,'00000000-0000-0000-0000-000000000000'))
 WHERE is_primary AND moderation_status IN ('pending','approved');
CREATE INDEX market_media_cleanup ON public.product_media(created_at) WHERE moderation_status IN ('uploading','removed','rejected');

CREATE TABLE public.vendor_skus (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), vendor_id uuid NOT NULL REFERENCES public.vendors(id) ON DELETE RESTRICT,
 variant_id uuid NOT NULL REFERENCES public.product_variants(id) ON DELETE RESTRICT,
 code text NOT NULL CHECK (length(btrim(code)) BETWEEN 1 AND 80), created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(vendor_id,code), UNIQUE(id,vendor_id,variant_id), UNIQUE(id,vendor_id)
);
ALTER TABLE public.vendor_offers ADD COLUMN sku_id uuid,
 ADD COLUMN sell_unit text NOT NULL DEFAULT 'piece' REFERENCES public.measurement_units(code),
 ADD COLUMN quantity_step numeric NOT NULL DEFAULT 1 CHECK (quantity_step>0 AND scale(quantity_step)<=6),
 ADD COLUMN inventory_per_unit numeric NOT NULL DEFAULT 1 CHECK (inventory_per_unit>0 AND scale(inventory_per_unit)<=12),
 ADD COLUMN pack_size numeric NOT NULL DEFAULT 1 CHECK (pack_size>0 AND scale(pack_size)<=6),
 ADD COLUMN fulfillment_method text NOT NULL DEFAULT 'shipping' CHECK (fulfillment_method IN ('shipping','pickup','both')),
 ADD COLUMN return_terms text, ADD COLUMN warranty_terms text,
 ADD COLUMN mrp_minor bigint CHECK (mrp_minor IS NULL OR mrp_minor>=unit_price_minor),
 ADD COLUMN mrp_verified_at timestamptz,
 ADD COLUMN mrp_verified_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
 ADD COLUMN moderation_status text NOT NULL DEFAULT 'eligible' CHECK (moderation_status IN ('eligible','suspended'));
ALTER TABLE public.vendor_offers ALTER COLUMN min_order_qty DROP DEFAULT;
ALTER TABLE public.vendor_offers ALTER COLUMN min_order_qty TYPE numeric;
ALTER TABLE public.vendor_offers ALTER COLUMN min_order_qty SET DEFAULT 1;
ALTER TABLE public.vendor_offers ALTER COLUMN max_order_qty TYPE numeric;
ALTER TABLE public.vendor_offers DROP CONSTRAINT vendor_offers_min_order_qty_check;
ALTER TABLE public.vendor_offers ADD CHECK (min_order_qty>0 AND scale(min_order_qty)<=6
 AND (max_order_qty IS NULL OR (scale(max_order_qty)<=6 AND mod(max_order_qty-min_order_qty,quantity_step)=0)));
-- Duplicate legacy codes on different variants are ambiguous. Preserve the original on the first variant.
WITH legacy AS (
 SELECT *,dense_rank() OVER (PARTITION BY vendor_id,seller_sku ORDER BY variant_id) AS occurrence FROM public.vendor_offers
)
UPDATE public.vendor_offers o SET seller_sku=left(l.seller_sku,41)||'-'||l.variant_id::text
 FROM legacy l WHERE o.id=l.id AND (l.occurrence>1 OR length(btrim(l.seller_sku)) NOT BETWEEN 1 AND 80);
INSERT INTO public.vendor_skus(vendor_id,variant_id,code)
 SELECT DISTINCT vendor_id,variant_id,seller_sku FROM public.vendor_offers;
UPDATE public.vendor_offers o SET sku_id=s.id FROM public.vendor_skus s
 WHERE s.vendor_id=o.vendor_id AND s.code=o.seller_sku;
ALTER TABLE public.vendor_offers ADD FOREIGN KEY(sku_id,vendor_id,variant_id)
 REFERENCES public.vendor_skus(id,vendor_id,variant_id);
ALTER TABLE public.vendor_offers ALTER COLUMN sku_id SET NOT NULL;
CREATE FUNCTION public.market_offer_sku() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.sku_id IS NULL THEN
   INSERT INTO public.vendor_skus(vendor_id,variant_id,code) VALUES(NEW.vendor_id,NEW.variant_id,NEW.seller_sku)
    ON CONFLICT(vendor_id,code) DO NOTHING;
   SELECT id INTO NEW.sku_id FROM public.vendor_skus WHERE vendor_id=NEW.vendor_id AND code=NEW.seller_sku;
 ELSE
   SELECT code INTO NEW.seller_sku FROM public.vendor_skus WHERE id=NEW.sku_id;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_market_offer_sku BEFORE INSERT OR UPDATE OF sku_id,seller_sku ON public.vendor_offers
 FOR EACH ROW EXECUTE FUNCTION public.market_offer_sku();
CREATE INDEX market_offers_sku ON public.vendor_offers(sku_id);
ALTER TABLE public.price_tiers ALTER COLUMN min_qty TYPE numeric;
ALTER TABLE public.price_tiers DROP CONSTRAINT price_tiers_min_qty_check;
ALTER TABLE public.price_tiers ADD CHECK (min_qty>0 AND scale(min_qty)<=6);

CREATE TABLE public.inventory_locations (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), vendor_id uuid NOT NULL REFERENCES public.vendors(id) ON DELETE RESTRICT,
 name text NOT NULL, kind text NOT NULL CHECK (kind IN ('warehouse','store')),
 is_active boolean NOT NULL DEFAULT true, created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now(), UNIQUE(vendor_id,name), UNIQUE(id,vendor_id)
);
CREATE TRIGGER trg_inventory_locations_updated BEFORE UPDATE ON public.inventory_locations FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
ALTER TABLE public.inventories ADD COLUMN vendor_id uuid, ADD COLUMN sku_id uuid, ADD COLUMN location_id uuid,
 ADD COLUMN damaged_qty numeric NOT NULL DEFAULT 0,
 ADD COLUMN safety_qty numeric NOT NULL DEFAULT 0, ADD COLUMN version bigint NOT NULL DEFAULT 0;
ALTER TABLE public.inventories ALTER COLUMN available_qty TYPE numeric;
ALTER TABLE public.inventories ALTER COLUMN reserved_qty TYPE numeric;
ALTER TABLE public.inventories ALTER COLUMN low_stock_threshold TYPE numeric;
ALTER TABLE public.inventories ALTER COLUMN offer_id DROP NOT NULL;
ALTER TABLE public.inventories ADD CHECK (damaged_qty>=0 AND safety_qty>=0
 AND available_qty>=reserved_qty+damaged_qty);
ALTER TABLE public.inventories ADD COLUMN sellable_qty numeric
 GENERATED ALWAYS AS (GREATEST(0,available_qty-reserved_qty-damaged_qty-safety_qty)) STORED;
ALTER TABLE public.inventories ADD FOREIGN KEY(sku_id,vendor_id) REFERENCES public.vendor_skus(id,vendor_id);
ALTER TABLE public.inventories ADD FOREIGN KEY(location_id,vendor_id) REFERENCES public.inventory_locations(id,vendor_id);
-- Each old offer had an independent balance. Retain independent balances in named migration locations.
INSERT INTO public.inventory_locations(vendor_id,name,kind)
 SELECT o.vendor_id,'Legacy stock '||o.id,'warehouse' FROM public.inventories i JOIN public.vendor_offers o ON o.id=i.offer_id;
UPDATE public.inventories i SET vendor_id=o.vendor_id,sku_id=o.sku_id,location_id=l.id
 FROM public.vendor_offers o JOIN public.inventory_locations l ON l.vendor_id=o.vendor_id AND l.name='Legacy stock '||o.id
 WHERE i.offer_id=o.id;
ALTER TABLE public.inventories ALTER COLUMN vendor_id SET NOT NULL, ALTER COLUMN sku_id SET NOT NULL,
 ALTER COLUMN location_id SET NOT NULL, ADD UNIQUE(sku_id,location_id);
CREATE INDEX market_inventory_vendor ON public.inventories(vendor_id,location_id,id);
CREATE FUNCTION public.market_legacy_inventory() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.offer_id IS NOT NULL AND NEW.sku_id IS NULL THEN
   SELECT vendor_id,sku_id INTO NEW.vendor_id,NEW.sku_id FROM public.vendor_offers WHERE id=NEW.offer_id;
   INSERT INTO public.inventory_locations(vendor_id,name,kind)
    VALUES (NEW.vendor_id,'Legacy stock '||NEW.offer_id,'warehouse')
    ON CONFLICT (vendor_id,name) DO NOTHING;
   SELECT id INTO NEW.location_id FROM public.inventory_locations WHERE vendor_id=NEW.vendor_id AND name='Legacy stock '||NEW.offer_id;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_market_legacy_inventory BEFORE INSERT ON public.inventories
 FOR EACH ROW EXECUTE FUNCTION public.market_legacy_inventory();

ALTER TABLE public.inventory_movements ALTER COLUMN delta_qty TYPE numeric;
ALTER TABLE public.inventory_movements DROP CONSTRAINT inventory_movements_movement_type_check;
ALTER TABLE public.inventory_movements ADD CHECK (movement_type IN ('restock','adjustment','reserve','release',
 'commit_sale','return_restock','initial','received','damaged','recovered','transfer_in','transfer_out','correction','threshold'));
ALTER TABLE public.inventory_movements ADD COLUMN balance_after jsonb;
ALTER TABLE public.inventory_reservations ALTER COLUMN quantity TYPE numeric;
CREATE TABLE public.stock_adjustments (
 vendor_id uuid NOT NULL REFERENCES public.vendors(id) ON DELETE RESTRICT, idempotency_key uuid NOT NULL,
 fingerprint jsonb NOT NULL, result jsonb, created_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY(vendor_id,idempotency_key)
);

ALTER TABLE public.local_stores ADD COLUMN photo_urls text[] NOT NULL DEFAULT '{}';
CREATE TABLE public.store_inventory_locations (
 store_id uuid NOT NULL REFERENCES public.local_stores(id) ON DELETE CASCADE,
 location_id uuid NOT NULL UNIQUE REFERENCES public.inventory_locations(id) ON DELETE RESTRICT,
 PRIMARY KEY(store_id,location_id)
);
CREATE TABLE public.recently_viewed_products (
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
 viewed_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY(user_id,product_id)
);
CREATE INDEX market_recent_cursor ON public.recently_viewed_products(user_id,viewed_at DESC,product_id DESC);

CREATE TABLE public.product_collections (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), slug text NOT NULL UNIQUE, title text NOT NULL,
 description text, vendor_id uuid REFERENCES public.vendors(id) ON DELETE RESTRICT,
 active boolean NOT NULL DEFAULT false, featured boolean NOT NULL DEFAULT false,
 sort_order integer NOT NULL DEFAULT 0, updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TRIGGER trg_market_collections_updated BEFORE UPDATE ON public.product_collections FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE TABLE public.collection_items (
 collection_id uuid NOT NULL REFERENCES public.product_collections(id) ON DELETE CASCADE,
 product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
 sort_order integer NOT NULL DEFAULT 0, PRIMARY KEY(collection_id,product_id)
);
CREATE TABLE public.homepage_sections (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), title text NOT NULL,
 collection_id uuid NOT NULL UNIQUE REFERENCES public.product_collections(id) ON DELETE CASCADE,
 sort_order integer NOT NULL DEFAULT 0, active boolean NOT NULL DEFAULT false
);
CREATE TABLE public.search_synonyms (
 term text PRIMARY KEY CHECK (term=lower(btrim(term)) AND term<>''),
 replacement text NOT NULL CHECK (btrim(replacement)<>''),
 language text NOT NULL DEFAULT 'und' CHECK (language='und')
);
CREATE TABLE public.search_events (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), query text NOT NULL,
 result_count integer NOT NULL CHECK (result_count>=0), filters jsonb NOT NULL,
 selected_product_id uuid REFERENCES public.products(id) ON DELETE SET NULL,
 created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX market_search_event_expiry ON public.search_events(created_at);

INSERT INTO public.permissions(code,domain,description) VALUES
 ('marketplace.manage','marketplace','Manage canonical catalog and public marketplace'),
 ('marketplace.inventory','marketplace','View and adjust assigned vendor inventory'),
 ('marketplace.offers','marketplace','Manage offers for the assigned vendor'),
 ('marketplace.catalog','marketplace','Prepare proposals for the assigned vendor')
 ON CONFLICT (code) DO NOTHING;
INSERT INTO public.role_permissions(role_id,permission_id)
 SELECT r.id,p.id FROM public.roles r JOIN public.permissions p ON p.code='marketplace.manage'
 WHERE r.code IN ('marketplace_ops','admin','super_admin') ON CONFLICT DO NOTHING;
INSERT INTO public.organization_permissions(member_role,permission_code)
 SELECT role,permission FROM (VALUES ('manager')) roles(role)
 CROSS JOIN (VALUES ('marketplace.inventory'),('marketplace.offers'),('marketplace.catalog')) permissions(permission)
 ON CONFLICT DO NOTHING;

INSERT INTO storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
 VALUES ('catalog-private','catalog-private',false,5242880,ARRAY['image/jpeg','image/png','image/webp'])
 ON CONFLICT (id) DO UPDATE SET public=false,file_size_limit=EXCLUDED.file_size_limit,allowed_mime_types=EXCLUDED.allowed_mime_types;
CREATE POLICY tp_catalog_api_only ON storage.objects AS RESTRICTIVE FOR ALL TO anon,authenticated
 USING (bucket_id <> 'catalog-private') WITH CHECK (bucket_id <> 'catalog-private');

-- Public catalog access is mediated by the API and its explicit projections.
REVOKE ALL ON public.categories,public.brands,public.products,public.product_variants,public.product_attributes,
 public.product_attribute_values,public.product_media,public.vendors,public.vendor_offers,public.price_tiers,
 public.inventories,public.inventory_movements,public.inventory_reservations,public.wishlists,public.wishlist_items,
 public.local_stores,public.store_operating_hours,public.banners FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.reserve_inventory_stock(uuid,uuid,integer,integer),
 public.release_expired_inventory_reservations() FROM PUBLIC,anon,authenticated;
DO $$
DECLARE name text;
BEGIN
 FOREACH name IN ARRAY ARRAY['product_revisions','catalog_review_history','category_attributes','attribute_options',
   'measurement_units','variant_attribute_values','vendor_skus','inventory_locations','stock_adjustments',
   'store_inventory_locations','recently_viewed_products','product_collections','collection_items','homepage_sections',
   'search_synonyms','search_events']
 LOOP
   EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',name);
   EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC,anon,authenticated',name);
 END LOOP;
END $$;
REVOKE ALL ON public.market_categories FROM PUBLIC,anon,authenticated;

-- Preserve the legacy read-only RLS projection used by existing Supabase consumers.
GRANT SELECT(id,category_id,brand_id,slug,title,moderation_status,deleted_at) ON public.products TO anon,authenticated;
GRANT SELECT(id,product_id,title,is_active) ON public.product_variants TO anon,authenticated;
DROP POLICY products_public_read ON public.products;
CREATE POLICY products_public_read ON public.products FOR SELECT USING (
 moderation_status IN ('approved','published') AND deleted_at IS NULL AND EXISTS (
   SELECT 1 FROM public.market_categories c WHERE c.id=products.category_id
 ));
-- The security definer returns eligibility only, keeping hierarchy records private.
CREATE FUNCTION public.market_category_is_public(p_id uuid) RETURNS boolean
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT EXISTS(SELECT 1 FROM public.market_categories WHERE id=p_id)
$$;
REVOKE ALL ON FUNCTION public.market_category_is_public(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.market_category_is_public(uuid) TO anon,authenticated;
ALTER POLICY products_public_read ON public.products USING (
 moderation_status IN ('approved','published') AND deleted_at IS NULL AND public.market_category_is_public(category_id)
);

INSERT INTO public.categories(slug,name,sort_order,is_featured) VALUES
 ('sewing-machines','Sewing machines',10,true),('machine-accessories','Sewing accessories',20,true),
 ('tailoring-materials','Tailoring materials',30,true),('embroidery-decoration','Embroidery and decoration',40,true),
 ('tailoring-equipment','Tools and equipment',50,true),('craft-supplies','Craft supplies',60,true)
 ON CONFLICT(slug) DO NOTHING;
INSERT INTO public.categories(parent_id,slug,name,sort_order)
SELECT p.id,d.slug,d.title,d.position FROM (VALUES
 ('sewing-machines','domestic-machines','Domestic sewing machines',1),('sewing-machines','industrial-machines','Industrial sewing machines',2),
 ('sewing-machines','overlock-machines','Overlock machines',3),('sewing-machines','embroidery-machines','Embroidery machines',4),
 ('sewing-machines','computerized-machines','Computerized machines',5),('sewing-machines','portable-machines','Portable machines',6),
 ('sewing-machines','specialized-machines','Specialized garment machines',7),
 ('machine-accessories','needles','Needles',1),('machine-accessories','bobbins','Bobbins',2),('machine-accessories','presser-feet','Presser feet',3),
 ('machine-accessories','machine-belts','Machine belts',4),('machine-accessories','motors','Motors',5),
 ('machine-accessories','attachments','Attachments',6),('machine-accessories','spare-parts','Spare parts',7),
 ('tailoring-materials','threads','Threads',1),('tailoring-materials','fabrics','Fabrics',2),
 ('tailoring-materials','linings','Linings',3),('tailoring-materials','interfacing','Interfacing',4),
 ('tailoring-materials','elastic','Elastic',5),('tailoring-materials','zippers','Zippers',6),('tailoring-materials','buttons','Buttons',7),
 ('tailoring-materials','hooks','Hooks',8),('tailoring-materials','lace','Lace',9),('tailoring-materials','ribbons','Ribbons',10),('tailoring-materials','trims','Trims',11),
 ('embroidery-decoration','stones-kundans','Stones and kundans',1),('embroidery-decoration','beads','Beads',2),
 ('embroidery-decoration','embroidery-stones','Stones',7),('embroidery-decoration','kundans','Kundans',8),
 ('embroidery-decoration','sequins','Sequins',3),('embroidery-decoration','embroidery-threads','Embroidery threads',4),
 ('embroidery-decoration','embroidery-frames','Embroidery frames',5),('embroidery-decoration','embroidery-materials','Decorative materials',6),
 ('tailoring-equipment','scissors','Tailoring scissors',1),('tailoring-equipment','rotary-cutters','Rotary cutters',2),
 ('tailoring-equipment','measurement-equipment','Measuring tapes',3),('tailoring-equipment','rulers','Rulers',4),
 ('tailoring-equipment','pattern-tools','Pattern-making tools',5),('tailoring-equipment','cutting-mats','Cutting mats',6),
 ('tailoring-equipment','marking-tools','Marking tools',7),('tailoring-equipment','irons','Irons',8),
 ('tailoring-equipment','sewing-tables','Sewing machine tables',9),('tailoring-equipment','oils-sprays','Machine oils and sprays',10),
 ('craft-supplies','diy-sewing-kits','DIY sewing kits',1),('craft-supplies','craft-accessories','Craft accessories',2),
 ('craft-supplies','quilting-materials','Quilting materials',3),('craft-supplies','fabric-decoration','Fabric decoration supplies',4),
 ('craft-supplies','training-materials','Training materials',5)
) d(parent,slug,title,position) JOIN public.categories p ON p.slug=d.parent
ON CONFLICT(slug) DO UPDATE SET parent_id=EXCLUDED.parent_id;
INSERT INTO public.product_attributes(code,name,data_type) VALUES
 ('color','Color','text'),('size','Size','text'),('material','Material','text'),('fabric_type','Fabric type','text'),
 ('fabric_width','Fabric width (cm)','number'),('thread_thickness','Thread thickness','text'),('thread_length','Thread length (m)','number'),
 ('needle_size','Needle size','text'),('machine_brand','Compatible brand','text'),('machine_model','Compatible model','text'),
 ('voltage','Voltage (V)','number'),('motor_power','Motor power (W)','number'),('package_quantity','Items per package','number'),
 ('weight','Weight (g)','number'),('dimensions','Dimensions','text') ON CONFLICT(code) DO NOTHING;
INSERT INTO public.category_attributes(category_id,attribute_id,variant)
SELECT c.id,a.id,d.variant FROM (VALUES
 ('fabrics','color',true),('fabrics','material',true),('fabrics','fabric_width',true),('fabrics','fabric_type',false),
 ('threads','color',true),('threads','thread_thickness',true),('threads','thread_length',true),
 ('embroidery-threads','color',true),('embroidery-threads','thread_length',true),('needles','needle_size',true),
 ('machine-accessories','machine_brand',false),('machine-accessories','machine_model',false),
 ('machine-accessories','package_quantity',false),('sewing-machines','voltage',false),('sewing-machines','motor_power',false),
 ('sewing-machines','weight',false),('sewing-machines','dimensions',false)
) d(slug,code,variant) JOIN public.categories c USING(slug) JOIN public.product_attributes a USING(code)
ON CONFLICT DO NOTHING;

INSERT INTO public.search_synonyms(term,replacement) VALUES
 ('silai machine','sewing machine'),('stitching machine','sewing machine'),('blouse lining','lining'),
 ('aari work','aari embroidery'),('overlocker','overlock') ON CONFLICT DO NOTHING;
