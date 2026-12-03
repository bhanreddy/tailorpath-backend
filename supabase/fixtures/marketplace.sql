-- Demo data for disposable databases. Define app.allow_marketplace_fixtures in the current session.
DO $$
BEGIN
 IF current_setting('app.allow_marketplace_fixtures',true) IS DISTINCT FROM 'on' THEN
  RAISE EXCEPTION 'Marketplace fixtures require explicit opt-in on a development database';
 END IF;
END $$;

INSERT INTO auth.users(id,email) VALUES
 ('e3000000-0000-4000-8000-000000000001','demo-spools@example.test'),
 ('e3000000-0000-4000-8000-000000000002','demo-textiles@example.test'),
 ('e3000000-0000-4000-8000-000000000003','demo-operator@example.test'),
 ('e3000000-0000-4000-8000-000000000004','demo-shopper@example.test')
ON CONFLICT(id) DO NOTHING;
SELECT public.identity_initialize(id,NULL) FROM auth.users WHERE id IN (
 'e3000000-0000-4000-8000-000000000001','e3000000-0000-4000-8000-000000000002',
 'e3000000-0000-4000-8000-000000000003','e3000000-0000-4000-8000-000000000004');
UPDATE public.profiles SET onboarding_completed=true WHERE id IN (
 'e3000000-0000-4000-8000-000000000001','e3000000-0000-4000-8000-000000000002',
 'e3000000-0000-4000-8000-000000000003','e3000000-0000-4000-8000-000000000004');
INSERT INTO public.user_roles(user_id,role_id)
 SELECT 'e3000000-0000-4000-8000-000000000003',id FROM public.roles WHERE code='admin' ON CONFLICT DO NOTHING;
INSERT INTO public.organizations(id,owner_user_id,org_type,legal_name,trade_name,slug,verification_status,support_email)
VALUES
 ('e3000000-0000-4000-8000-000000000011','e3000000-0000-4000-8000-000000000001','local_store','Deccan Sewing Supplies','Deccan Sewing Supplies','deccan-sewing-demo','approved','deccan@example.test'),
 ('e3000000-0000-4000-8000-000000000012','e3000000-0000-4000-8000-000000000002','wholesale_supplier','Cotton & Hem Textiles','Cotton & Hem Textiles','cotton-hem-demo','approved','cotton-hem@example.test')
ON CONFLICT(id) DO NOTHING;
INSERT INTO public.organization_members(organization_id,user_id,member_role,status)
 SELECT id,owner_user_id,'owner','active' FROM public.organizations WHERE id IN (
 'e3000000-0000-4000-8000-000000000011','e3000000-0000-4000-8000-000000000012') ON CONFLICT DO NOTHING;
INSERT INTO public.vendors(id,organization_id,display_name,dispatch_pin_code,dispatch_state,verification_status,is_active)
VALUES
 ('e3000000-0000-4000-8000-000000000021','e3000000-0000-4000-8000-000000000011','Deccan Sewing Supplies','500003','Telangana','approved',true),
 ('e3000000-0000-4000-8000-000000000022','e3000000-0000-4000-8000-000000000012','Cotton & Hem Textiles','560001','Karnataka','approved',true)
ON CONFLICT(id) DO NOTHING;
INSERT INTO public.brands(slug,name) VALUES
 ('deccan-stitch-demo','Deccan Stitch'),('cotton-hem-demo','Cotton & Hem') ON CONFLICT(slug) DO NOTHING;
INSERT INTO public.products(id,category_id,brand_id,slug,title,subtitle,description,model_number,compatibility,moderation_status,published_at,proposed_by_vendor_id)
SELECT d.product_id::uuid,c.id,b.id,d.slug,d.title,d.subtitle,d.description,d.model,d.compatibility,d.status,
 CASE WHEN d.status='published' THEN now()-make_interval(days=>d.age) END,d.proposer::uuid
FROM (VALUES
 ('e3000000-0000-4000-8000-000000000031','domestic-machines','usha-janome','usha-stitch-magic-demo','Usha Janome Stitch Magic','Domestic zigzag sewing machine',
  'A domestic machine for garment alterations, seams and decorative stitching. Compare the seller’s warranty and fulfillment terms.','Stitch Magic',NULL,'published',2,NULL),
 ('e3000000-0000-4000-8000-000000000032','fabrics','cotton-hem-demo','cotton-cambric-demo','Cotton Cambric Fabric','Lightweight cotton by the meter',
  'A lightweight plain-weave fabric suited to blouse linings and summer garments. Cut lengths start at half a meter.','CAM-112',NULL,'published',1,NULL),
 ('e3000000-0000-4000-8000-000000000033','needles','deccan-stitch-demo','domestic-needles-demo','Universal Domestic Needles','Size 80/12 · pack of 10',
  'Universal point needles for light to medium woven fabrics. Check the needle system in your machine manual.','130/705 H',
  'Usha Janome Stitch Magic and compatible Singer 130/705 H models','published',4,NULL),
 ('e3000000-0000-4000-8000-000000000034','threads','cotton-hem-demo','polyester-thread-demo','All-purpose Polyester Thread','120 m spool',
  'A general-purpose polyester sewing thread suitable for machine stitching.','P120',NULL,'published',3,NULL),
 ('e3000000-0000-4000-8000-000000000035','bobbins','deccan-stitch-demo','class-15-bobbin-demo','Class 15 Clear Bobbins','Domestic machine accessory',
  'Transparent plastic bobbins for compatible top-loading mechanisms.','CLASS-15','Check machine model before use.','submitted',0,'e3000000-0000-4000-8000-000000000021')
) d(product_id,category,brand,slug,title,subtitle,description,model,compatibility,status,age,proposer)
JOIN public.categories c ON c.slug=d.category LEFT JOIN public.brands b ON b.slug=d.brand ON CONFLICT(id) DO NOTHING;
INSERT INTO public.product_revisions(product_id,revision,snapshot)
 SELECT id,revision,to_jsonb(p)-'search_vector' FROM public.products p WHERE slug LIKE '%-demo' ON CONFLICT DO NOTHING;
INSERT INTO public.product_variants(id,product_id,sku,title,mrp_minor,inventory_unit,combination) VALUES
 ('e3000000-0000-4000-8000-000000000041','e3000000-0000-4000-8000-000000000031','DEMO-STITCH-MAGIC','Standard',2200000,'piece','{}'),
 ('e3000000-0000-4000-8000-000000000042','e3000000-0000-4000-8000-000000000032','DEMO-CAM-NAT','Natural · 112 cm',0,'meter','{"color":"Natural","material":"Cotton","fabric_width":"112"}'),
 ('e3000000-0000-4000-8000-000000000043','e3000000-0000-4000-8000-000000000032','DEMO-CAM-INK','Ink · 112 cm',0,'meter','{"color":"Ink","material":"Cotton","fabric_width":"112"}'),
 ('e3000000-0000-4000-8000-000000000044','e3000000-0000-4000-8000-000000000033','DEMO-NEEDLE-80','80/12',0,'piece','{"needle_size":"80/12"}'),
 ('e3000000-0000-4000-8000-000000000045','e3000000-0000-4000-8000-000000000034','DEMO-THREAD-BLK','Black · 120 m',0,'spool','{"color":"Black","thread_length":"120"}'),
 ('e3000000-0000-4000-8000-000000000046','e3000000-0000-4000-8000-000000000035','DEMO-BOBBIN-15','Class 15',0,'piece','{}')
ON CONFLICT(id) DO NOTHING;
INSERT INTO public.variant_attribute_values(variant_id,attribute_id,value_text)
SELECT v.id,a.id,kv.value FROM public.product_variants v CROSS JOIN LATERAL jsonb_each_text(v.combination) kv
JOIN public.product_attributes a ON a.code=kv.key WHERE v.sku LIKE 'DEMO-%' ON CONFLICT DO NOTHING;
INSERT INTO public.product_attribute_values(product_id,attribute_id,value_text)
SELECT 'e3000000-0000-4000-8000-000000000033',a.id,n.value FROM (VALUES('machine_brand','Usha Janome'),('machine_brand','Singer'),
 ('machine_model','Stitch Magic'),('machine_model','1304')) n(code,value) JOIN public.product_attributes a USING(code) ON CONFLICT DO NOTHING;
SELECT public.market_index_product(id) FROM public.products WHERE slug LIKE '%-demo';

INSERT INTO public.vendor_offers(id,vendor_id,variant_id,seller_sku,unit_price_minor,mrp_minor,min_order_qty,quantity_step,pack_size,
 sell_unit,inventory_per_unit,is_wholesale,fulfillment_method,estimated_dispatch_days,return_terms,warranty_terms,status,moderation_status)
VALUES
 ('e3000000-0000-4000-8000-000000000051','e3000000-0000-4000-8000-000000000021','e3000000-0000-4000-8000-000000000041','STITCH-MAGIC',1829000,2200000,1,1,1,'piece',1,false,'both',2,'Contact the seller for applicable returns.','Manufacturer warranty terms apply.','active','eligible'),
 ('e3000000-0000-4000-8000-000000000052','e3000000-0000-4000-8000-000000000022','e3000000-0000-4000-8000-000000000041','MACHINE-STITCH',1785000,2200000,1,1,1,'piece',1,false,'shipping',4,NULL,NULL,'active','eligible'),
 ('e3000000-0000-4000-8000-000000000053','e3000000-0000-4000-8000-000000000022','e3000000-0000-4000-8000-000000000042','CAM-NAT',18500,NULL,0.5,0.25,1,'meter',1,false,'shipping',2,NULL,NULL,'active','eligible'),
 ('e3000000-0000-4000-8000-000000000054','e3000000-0000-4000-8000-000000000022','e3000000-0000-4000-8000-000000000043','CAM-INK',19500,NULL,0.5,0.25,1,'meter',1,false,'shipping',2,NULL,NULL,'active','eligible'),
 ('e3000000-0000-4000-8000-000000000055','e3000000-0000-4000-8000-000000000021','e3000000-0000-4000-8000-000000000044','NEEDLE-80',14000,NULL,1,1,10,'pack',10,false,'both',1,NULL,NULL,'active','eligible'),
 ('e3000000-0000-4000-8000-000000000056','e3000000-0000-4000-8000-000000000022','e3000000-0000-4000-8000-000000000045','POLY-BLK',2400,NULL,12,1,1,'spool',1,true,'shipping',3,NULL,NULL,'active','eligible'),
 ('e3000000-0000-4000-8000-000000000057','e3000000-0000-4000-8000-000000000021','e3000000-0000-4000-8000-000000000045','POLY-BLK-PAUSED',2600,NULL,1,1,1,'spool',1,false,'both',2,NULL,NULL,'active','suspended')
ON CONFLICT(id) DO NOTHING;
INSERT INTO public.price_tiers(offer_id,min_qty,unit_price_minor) VALUES
 ('e3000000-0000-4000-8000-000000000053',10,16200),('e3000000-0000-4000-8000-000000000053',30,14800),
 ('e3000000-0000-4000-8000-000000000055',10,12500),('e3000000-0000-4000-8000-000000000056',36,2050) ON CONFLICT DO NOTHING;
INSERT INTO public.inventory_locations(id,vendor_id,name,kind) VALUES
 ('e3000000-0000-4000-8000-000000000061','e3000000-0000-4000-8000-000000000021','Secunderabad storefront','store'),
 ('e3000000-0000-4000-8000-000000000062','e3000000-0000-4000-8000-000000000021','Secunderabad warehouse','warehouse'),
 ('e3000000-0000-4000-8000-000000000063','e3000000-0000-4000-8000-000000000022','Bengaluru warehouse','warehouse')
ON CONFLICT(id) DO NOTHING;
INSERT INTO public.inventories(vendor_id,sku_id,location_id,available_qty,low_stock_threshold)
 SELECT o.vendor_id,o.sku_id,l.location_id::uuid,l.stock,l.threshold FROM (VALUES
 ('e3000000-0000-4000-8000-000000000051','e3000000-0000-4000-8000-000000000061',4,2),
 ('e3000000-0000-4000-8000-000000000052','e3000000-0000-4000-8000-000000000063',3,2),
 ('e3000000-0000-4000-8000-000000000053','e3000000-0000-4000-8000-000000000063',54.75,5),
 ('e3000000-0000-4000-8000-000000000054','e3000000-0000-4000-8000-000000000063',0,5),
 ('e3000000-0000-4000-8000-000000000055','e3000000-0000-4000-8000-000000000061',340,50),
 ('e3000000-0000-4000-8000-000000000056','e3000000-0000-4000-8000-000000000063',180,24)
 ) l(offer_id,location_id,stock,threshold) JOIN public.vendor_offers o ON o.id=l.offer_id::uuid ON CONFLICT(sku_id,location_id) DO NOTHING;
INSERT INTO public.local_stores(id,organization_id,store_name,description,category,address_line1,locality,city,state,pin_code,verification_status,is_active,
 supports_click_and_collect,supports_local_delivery) VALUES
 ('e3000000-0000-4000-8000-000000000071','e3000000-0000-4000-8000-000000000011','Deccan Sewing Supplies',
  'Development storefront for sewing machines, needles and parts.','Machines and accessories','Demo Market Road','Secunderabad',
  'Hyderabad','Telangana','500003','approved',true,false,false) ON CONFLICT(id) DO NOTHING;
INSERT INTO public.store_inventory_locations(store_id,location_id) VALUES
 ('e3000000-0000-4000-8000-000000000071','e3000000-0000-4000-8000-000000000061') ON CONFLICT DO NOTHING;
INSERT INTO public.store_operating_hours(store_id,day_of_week,opens_at,closes_at)
 SELECT 'e3000000-0000-4000-8000-000000000071',d,'10:00','18:00' FROM generate_series(1,6) d ON CONFLICT DO NOTHING;
INSERT INTO public.product_collections(id,slug,title,description,active,featured)
 VALUES('e3000000-0000-4000-8000-000000000081','sewing-room-essentials','Set up your sewing room','Machines, needles and thread for daily work.',true,true)
 ON CONFLICT(id) DO NOTHING;
INSERT INTO public.collection_items(collection_id,product_id,sort_order)
 SELECT 'e3000000-0000-4000-8000-000000000081',id,0 FROM public.products WHERE slug IN
 ('usha-stitch-magic-demo','domestic-needles-demo','polyester-thread-demo') ON CONFLICT DO NOTHING;
