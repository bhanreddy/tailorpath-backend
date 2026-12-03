-- Disposable service fixtures. Requires marketplace fixture participants.
DO $$ BEGIN
 IF current_setting('app.allow_service_fixtures',true) IS DISTINCT FROM 'on' THEN RAISE EXCEPTION 'Disposable service fixtures only'; END IF;
END $$;
INSERT INTO public.user_roles(user_id,role_id)
 SELECT 'e3000000-0000-4000-8000-000000000001',id FROM public.roles WHERE code='technician' ON CONFLICT DO NOTHING;
INSERT INTO public.verification_requests(id,applicant_user_id,partner_type,status)
VALUES('e5000000-0000-4000-8000-000000000002','e3000000-0000-4000-8000-000000000001','technician','approved') ON CONFLICT DO NOTHING;
INSERT INTO public.technicians(id,user_id,display_name,experience_years,verification_status,is_active,organization_id,languages,daily_capacity)
VALUES('e5000000-0000-4000-8000-000000000001','e3000000-0000-4000-8000-000000000001','Fixture Machine Services',8,'approved',true,
 'e3000000-0000-4000-8000-000000000011',ARRAY['English'],8) ON CONFLICT DO NOTHING;
INSERT INTO public.technician_skills(technician_id,service_category_id,brand_name,proficiency,approved)
 SELECT 'e5000000-0000-4000-8000-000000000001',id,'all','certified',true FROM public.service_categories WHERE slug='machine-inspection'
 ON CONFLICT DO NOTHING;
INSERT INTO public.technician_service_areas(technician_id,pin_code,city)
VALUES('e5000000-0000-4000-8000-000000000001','560001','Bengaluru') ON CONFLICT DO NOTHING;
INSERT INTO public.technician_availability(technician_id,weekday,start_time,end_time)
SELECT 'e5000000-0000-4000-8000-000000000001',day,'08:00','19:00' FROM generate_series(1,7) day ON CONFLICT DO NOTHING;
INSERT INTO public.addresses(id,user_id,label,recipient_name,phone_e164,line1,city,state,pin_code,is_service_default)
VALUES ('e5000000-0000-4000-8000-000000000005','e3000000-0000-4000-8000-000000000004','Home','Fixture Customer','+919999999999','Test Workshop','Bengaluru','Karnataka','560001',true),
 ('e5000000-0000-4000-8000-000000000006','e3000000-0000-4000-8000-000000000002','Work','Second Fixture Customer','+919999999998','Test Centre','Bengaluru','Karnataka','560001',true)
ON CONFLICT DO NOTHING;
