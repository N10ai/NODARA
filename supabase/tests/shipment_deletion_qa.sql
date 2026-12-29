
begin;
do $qa$
declare o uuid;a uuid;cust uuid;j uuid:=gen_random_uuid();w uuid:=gen_random_uuid();cu uuid:=gen_random_uuid();co uuid;sh uuid:=gen_random_uuid();sh2 uuid:=gen_random_uuid();tx uuid;doc uuid:=gen_random_uuid();k text:='QA-SH-'||substr(gen_random_uuid()::text,1,8);p jsonb;blocked boolean;
begin
 select m.organization_id,m.user_id,e.id into o,a,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id order by m.created_at limit 1;
 perform set_config('request.jwt.claim.sub',a::text,true);execute 'set local role authenticated';
 insert into public.jobs(id,organization_id,job_number,customer_id) values(j,o,k,cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number) values(w,o,j,k);
 insert into public.cargo_units(id,organization_id,job_id,package_type,quantity,uom,status,processing_status,metadata) values(cu,o,j,'BOX',10,'BOX','received','processed','{"inventory_control_level":"INVENTORY"}');
 select cargo_object_id into co from public.cargo_units where id=cu;
 insert into public.shipments(id,organization_id,shipment_number,mode,direction,status,customer_id) values(sh,o,k,'AIR','EXPORT','DRAFT',cust),(sh2,o,k||'-2','AIR','EXPORT','DRAFT',cust);
 p:=public.nodara_shipment_delete_checked(sh);
 insert into public.cargo_assignments(organization_id,cargo_object_id,transaction_type,transaction_id,assignment_role,status) values(o,co,'SHIPMENT',sh,'SOURCE','ASSIGNED');
 blocked:=false;begin perform public.nodara_shipment_delete_checked(sh,p,p->>'shipment_number','QA stale');exception when others then blocked:=true;end;if not blocked then raise exception 'Stale shipment plan accepted';end if;
 select id into tx from public.transactions where organization_id=o and transaction_type='SHIPMENT' and domain_record_id=sh;
 insert into public.documents(id,organization_id,transaction_id,document_type,file_name,storage_path,status,is_current) values(doc,o,tx,'OTHER','QA-shipment','qa-only/'||sh,'ACTIVE',true);
 p:=public.nodara_shipment_delete_checked(sh);
 if jsonb_array_length(p->'blockers')<>0 or (p->>'assignment_count')::int<>1 then raise exception 'Shipment preview incorrect %',p;end if;
 perform public.nodara_shipment_delete_checked(sh,p,p->>'shipment_number','QA draft');
 if exists(select 1 from public.shipments where id=sh) or exists(select 1 from public.cargo_assignments where transaction_id=sh) or not exists(select 1 from public.cargo_units where id=cu and quantity=10) or not exists(select 1 from public.cargo_objects where id=co) or not exists(select 1 from public.warehouse_receipts where id=w) then raise exception 'Shipment deletion did not preserve original cargo';end if;
 if not exists(select 1 from public.documents where id=doc and transaction_id is null and status='ARCHIVED') or not exists(select 1 from public.shipment_deletion_history where shipment_id=sh) then raise exception 'Shipment document or deletion history lost';end if;
 update public.shipments set actual_departure=now() where id=sh2;
 p:=public.nodara_shipment_delete_checked(sh2);
 if jsonb_array_length(p->'blockers')=0 then raise exception 'Departed shipment allowed';end if;
 perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
 blocked:=false;begin perform public.nodara_shipment_delete_checked(sh2);exception when others then blocked:=true;end;if not blocked then raise exception 'Shipment tenant plan exposed';end if;
 if exists(select 1 from public.shipment_deletion_history where shipment_id=sh) then raise exception 'Shipment audit tenant exposure';end if;
 execute 'reset role';
end $qa$;
rollback;
select 'PASS: draft shipment deletion, stale review, shared cargo and document preservation, departed protection, tenant isolation' result;
