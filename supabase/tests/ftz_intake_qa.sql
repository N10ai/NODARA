begin;
do $qa$
declare o uuid;a uuid;cust uuid;loc uuid:=gen_random_uuid();prod uuid:=gen_random_uuid();j1 uuid:=gen_random_uuid();j2 uuid:=gen_random_uuid();w1 uuid:=gen_random_uuid();w2 uuid:=gen_random_uuid();p1 uuid:=gen_random_uuid();p2 uuid:=gen_random_uuid();c1 uuid:=gen_random_uuid();c2 uuid:=gen_random_uuid();ad uuid;request uuid:=gen_random_uuid();k text:='QA-FTZ-'||substr(gen_random_uuid()::text,1,8);r jsonb;rows jsonb;blocked boolean;one_short uuid;cr uuid;j3 uuid:=gen_random_uuid();w3 uuid:=gen_random_uuid();c3 uuid:=gen_random_uuid();ad3 uuid;cr3 uuid;line_id uuid;ev uuid;sigpath text;cr_cancel uuid;g_loc uuid:=gen_random_uuid();g_job uuid:=gen_random_uuid();g_wr uuid:=gen_random_uuid();g_cargo uuid:=gen_random_uuid();req uuid:=gen_random_uuid();task_id uuid;task_req uuid:=gen_random_uuid();
doc uuid;dpath text;rolecode text;profile jsonb;version timestamptz;docs jsonb:='{}';st jsonb;
begin
 select m.organization_id,m.user_id,e.id into o,a,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id order by m.created_at limit 1;
 perform set_config('request.jwt.claim.sub',a::text,true);execute 'set local role authenticated';
 insert into public.warehouse_locations(id,organization_id,code,type,active,picking_enabled,ftz) values(loc,o,k,'BIN',true,true,true);
 insert into public.inventory_items(id,organization_id,owner_entity_id,part_number,base_uom) values(prod,o,cust,k,'EA');
 insert into public.jobs(id,organization_id,job_number,customer_id) values(j1,o,k||'-1',cust),(j2,o,k||'-2',cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number,received_at) values(w1,o,j1,k||'-1',now()-interval '5 days'),(w2,o,j2,k||'-2',now()-interval '2 days');
 insert into public.warehouse_receipt_parties(organization_id,warehouse_receipt_id,role,display_name) values(o,w1,'shipper','QA'),(o,w1,'consignee','QA'),(o,w2,'shipper','QA'),(o,w2,'consignee','QA');
 insert into public.cargo_units(id,organization_id,job_id,description,package_type,quantity,uom,status,processing_status,warehouse_location_id,metadata) values 
 (p1,o,j1,'QA packaging','PALLET',1,'PLT','received','processed',loc,'{"inventory_control_level":"PACKAGING","editor_draft":false}'),
 (p2,o,j2,'QA packaging','PALLET',1,'PLT','received','processed',loc,'{"inventory_control_level":"PACKAGING","editor_draft":false}');
 insert into public.cargo_units(id,organization_id,job_id,parent_id,inventory_item_id,description,part_number,lot_number,package_type,quantity,uom,status,processing_status,metadata) values
 (c1,o,j1,p1,prod,'QA part',k,'L01','PIECE',20,'EA','received','processed','{"inventory_control_level":"INVENTORY","editor_draft":false}'),
 (c2,o,j2,p2,prod,'QA part',k,'L01','PIECE',50,'EA','received','processed','{"inventory_control_level":"INVENTORY","editor_draft":false}');
 ad:=public.nodara_create_ftz_admission(o,k,'QA source','NPF');
 rows:=jsonb_build_array(jsonb_build_object('part_number',k,'description','QA part','quantity',30,'uom','EA','details',jsonb_build_object('lot_number','L01','hts','00123456','origin','JP','unit_value','2.5','currency','USD','inbond','QA INBOND-1','custom',jsonb_build_object('customer reference','QA'))),jsonb_build_object('part_number',k,'description','QA part','quantity',40,'uom','EA','details',jsonb_build_object('lot_number','L01','hts','00123456','origin','JP','unit_value','2.5','currency','USD','inbond','QA INBOND-2')),jsonb_build_object('part_number',k||'-SHORT','description','QA Short','quantity',5,'uom','EA','details',jsonb_build_object('unit_value','1','currency','USD')));
 r:=public.nodara_ftz_import_expected(ad,rows,request); if (r->>'count')::int<>3 then raise exception 'Import count incorrect';end if;
 r:=public.nodara_ftz_import_expected(ad,rows,request);if (r->>'existing')::boolean is distinct from true then raise exception 'Import retry failed';end if;
 perform public.nodara_link_ftz_receipt(ad,w1);perform public.nodara_link_ftz_receipt(ad,w2);
 blocked:=false;begin perform public.nodara_ftz_reconcile_admission(ad);exception when others then blocked:=true;end;if not blocked then raise exception 'Draft receipts reconciled';end if;
 profile:=jsonb_build_object('route','FTZ_TRANSFER','movement','INBOND','go_basis','ZONE_DIRECT','review_state','PENDING','review_hours',72,'docs','{}'::jsonb);
 st:=public.nodara_ftz_save_intake(ad,profile,null);version:=(st->>'updated_at')::timestamptz;
 if (st->>'ready')::boolean is true or not (st->'missing' ? 'HISTORY') or not (st->'missing' ? '7512') or (st->>'received_at')::date<>(now()-interval '5 days')::date then raise exception 'Incomplete intake or age incorrect %',st;end if;
 perform public.nodara_complete_receiving(w1,null);perform public.nodara_complete_receiving(w2,null);
 r:=public.nodara_ftz_reconcile_admission(ad);
 if (r->>'open_variances')::int<>1 or (r->>'received_lines')::int<>2 then raise exception 'Tally result wrong %',r;end if;
 if (select sum(received_quantity) from public.ftz_admission_reconciliation where admission_id=ad) is distinct from 70::numeric then raise exception 'Physical quantity duplicated';end if;
 if (select sum(expected_quantity) from public.ftz_admission_reconciliation where admission_id=ad) is distinct from 75::numeric then raise exception 'Expected quantity wrong';end if;
 select id into one_short from public.ftz_admission_reconciliation where admission_id=ad and variance_type='SHORT';
 perform public.nodara_resolve_ftz_variance(one_short,'QA discrepancy report reference and explanation');
 if (select resolution_status from public.ftz_admission_reconciliation where id=one_short)<>'EXPLAINED' then raise exception 'Variance did not resolve';end if;
 blocked:=false;begin perform public.nodara_ftz_post_verified_admission(ad,now());exception when others then blocked:=true;end;if not blocked then raise exception 'Unverified admission posted';end if;
 perform public.nodara_ftz_record_authorization(ad,cust,'NPF','QA SITE','CBP_214',k||'-AUTH',now()-interval '6 days',k||'-IDENTITY','QA');
 blocked:=false;begin perform public.nodara_ftz_post_verified_admission(ad,now());exception when others then if sqlerrm not ilike '%Managed intake%' then raise;end if;blocked:=true;end;if not blocked then raise exception 'Missing documents posted';end if;
 foreach rolecode in array array['214','INVOICE','BILL','HISTORY','7512','DISCREPANCY'] loop
 doc:=gen_random_uuid();dpath:=o::text||'/canonical/'||doc::text||'.pdf';
 execute 'reset role';insert into storage.objects(bucket_id,name,metadata) values('nodara-documents',dpath,'{"mimetype":"application/pdf","size":1}');execute 'set local role authenticated';
 insert into public.documents(id,organization_id,document_type,storage_path,file_name,category,status,is_current) values(doc,o,'DOCUMENT',dpath,'qa.pdf','FTZ','ACTIVE',true);
 insert into public.document_links(organization_id,document_id,context_type,context_id) values(o,doc,'FTZ_ADMISSION',ad);
 docs:=docs||jsonb_build_object(rolecode,jsonb_build_array(doc));
 end loop;
 profile:=profile||jsonb_build_object('docs',docs,'review_state','REPORTED','report_reference','QA report','reported_at',now()-interval '1 hour');
 st:=public.nodara_ftz_save_intake(ad,profile,version);version:=(st->>'updated_at')::timestamptz;
 if (st->>'ready')::boolean is not true then raise exception 'Complete documented case not ready %',st;end if;
 blocked:=false;begin perform public.nodara_ftz_save_intake(ad,profile,null);exception when others then blocked:=true;end;if not blocked then raise exception 'Stale review accepted';end if;
 update public.documents set is_current=false where id=doc;
 st:=public.nodara_ftz_intake_status(ad);if (st->>'ready')::boolean is true then raise exception 'Voided evidence accepted';end if;
 update public.documents set is_current=true where id=doc;
 if public.nodara_ftz_post_verified_admission(ad,now()-interval '1 day')<>2 then raise exception 'Wrong posting count';end if;

 perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
 if exists(select 1 from public.ftz_intake_cases where admission_id=ad) or exists(select 1 from storage.objects where bucket_id='nodara-documents' and name=dpath) then raise exception 'Intake/storage cross-tenant exposure';end if;
 blocked:=false;begin perform public.nodara_ftz_intake_status(ad);exception when others then blocked:=true;end;if not blocked then raise exception 'Cross-tenant status exposed';end if;
 execute 'reset role';
end $qa$;
select 'PASS: suspense receiving, actual receipt clock, route requirements, missing documents posting gate, valid file evidence, stale review, voided evidence, verified posting and tenant storage isolation' result;
rollback;
