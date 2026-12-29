begin;
do $test$
declare org uuid; actor uuid; cust uuid; job uuid:=gen_random_uuid(); wr uuid:=gen_random_uuid(); cr uuid:=gen_random_uuid(); sh uuid:=gen_random_uuid(); item uuid:=gen_random_uuid(); cu uuid; co uuid; unrelated uuid:=gen_random_uuid(); job2 uuid:=gen_random_uuid(); wr2 uuid:=gen_random_uuid(); preview jsonb; result jsonb; 
begin
 select m.organization_id,m.user_id,e.id into org,actor,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id limit 1;
 perform set_config('request.jwt.claim.sub',actor::text,true); execute 'set local role authenticated';
 insert into public.jobs(id,organization_id,job_number,customer_id) values(job,org,'QA-safe-'||job,cust),(job2,org,'QA-safe-'||job2,cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number) values(wr,org,job,'QA-safe-'||wr),(wr2,org,job2,'QA-safe-'||wr2);
 insert into public.inventory_items(id,organization_id,owner_entity_id,sku,part_number,base_uom) values(item,org,cust,'QA-'||item,'QA-'||item,'EA');
 result:=public.nodara_wr_build_packing(wr,gen_random_uuid(),jsonb_build_object('control','items','levels','[{"type":"BOX","uom":"BOX","count":2}]'::jsonb,'items',jsonb_build_array(jsonb_build_object('sku','QA SKU','part_number','QA PN','quantity',100,'uom','EA','inventory_item_id',item,'details','{"commercial":{"po":"QA PO","value":"2.5","currency":"USD"},"customs":{"hts":"8517.13","origin":"US"},"notes":{"text":"test note"}}'::jsonb))),null);
 if (select count(*) from public.cargo_units where job_id=job and inventory_item_id=item and metadata->'wr_details'->'customs'->>'hts'='8517.13' and metadata->'wr_details'->'commercial'->>'value_basis'='unit')<>2 then raise exception 'Shared details missing';end if;
 select id,cargo_object_id into cu,co from public.cargo_units where job_id=job and inventory_item_id=item limit 1;
 if not exists(select 1 from public.cargo_objects where id=co and metadata->'wr_details'->'customs'->>'hts'='8517.13') then raise exception 'Mirror missing details';end if;
 insert into public.cargo_units(id,organization_id,job_id,handling_unit_code,package_type,quantity,uom,status,processing_status,metadata) values(unrelated,org,job2,'QA-'||unrelated,'PIECE',5,'EA','received','processed','{"inventory_control_level":"INVENTORY","wr_details":{}}');
 cr:=public.nodara_cr_create_draft(org,gen_random_uuid(),cust,'QA-safe');
 insert into public.shipments(id,organization_id,shipment_number,mode,direction,status,customer_id) values(sh,org,'QA-safe-'||sh,'AIR','EXPORT','DRAFT',cust);
 insert into public.cargo_assignments(organization_id,cargo_object_id,transaction_type,transaction_id,assignment_role,status) values(org,co,'SHIPMENT',sh,'SOURCE','ASSIGNED'),(org,(select cargo_object_id from public.cargo_units where id=unrelated),'SHIPMENT',sh,'SOURCE','ASSIGNED');
 insert into public.documents(organization_id,warehouse_receipt_id,job_id,document_type,file_name,storage_path,status,is_current) values(org,wr,job,'OTHER','QA-AUDIT-'||wr,'qa-only/'||wr,'ACTIVE',true);
 preview:=public.nodara_wr_delete_checked(wr);
 if jsonb_array_length(preview->'blockers')>0 then raise exception 'Unexpected blocker: %',preview->'blockers';end if;
 if jsonb_array_length(preview->'shipments')<>1 then raise exception 'Preview missed links: %',preview;end if;
 begin perform public.nodara_wr_delete_checked(wr,preview->>'receipt_number',preview||'{"fingerprint":"stale"}'::jsonb); raise exception 'Stale preview should be rejected'; exception when others then if sqlerrm not like '%dependencies changed%' then raise;end if;end;
 result:=public.nodara_wr_delete_checked(wr,preview->>'receipt_number',preview);
 if not (result->>'deleted')::boolean or exists(select 1 from public.warehouse_receipts where id=wr) or exists(select 1 from public.cargo_units where job_id=job) or not exists(select 1 from public.cargo_releases where id=cr) or not exists(select 1 from public.shipments where id=sh) or not exists(select 1 from public.warehouse_receipts where id=wr2) then raise exception 'Deletion did not preserve linked records';end if;
 if not exists(select 1 from public.shipments where id=sh and pieces=5 and metadata->>'cargo_review_required'='true') then raise exception 'Shipment total not updated';end if;
 if not exists(select 1 from public.documents where file_name='QA-AUDIT-'||wr and status='ARCHIVED' and not is_current and warehouse_receipt_id is null and job_id is null) then raise exception 'Document archive missing';end if;
 if not exists(select 1 from public.wr_deletion_history where warehouse_receipt_id=wr) then raise exception 'Missing deletion audit';end if;
 execute 'reset role';

end $test$;
rollback;
