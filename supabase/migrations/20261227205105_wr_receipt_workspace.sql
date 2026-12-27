alter table public.warehouse_receipts add column if not exists compliance_details jsonb not null default '{}'::jsonb;
CREATE OR REPLACE FUNCTION public.nodara_complete_receiving(p_wr_id uuid, p_transport_quantity numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare w public.warehouse_receipts%rowtype; l public.transport_receiving_links%rowtype; count_links integer; cumulative numeric; expected numeric; v_status text;
begin
 select * into w from public.warehouse_receipts where id=p_wr_id for update;
 if w.id is null or not public.is_org_member(w.organization_id) then raise exception 'Receipt access denied' using errcode='42501';end if;
 if w.completed_at is not null then return jsonb_build_object('completed',true,'existing',true);end if;
 if not exists(select 1 from public.jobs where id=w.job_id and organization_id=w.organization_id and customer_id is not null)
 or not exists(select 1 from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)='shipper' and nullif(trim(display_name),'') is not null)
 or not exists(select 1 from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)='consignee' and nullif(trim(display_name),'') is not null)
 then raise exception 'Save customer, shipper and consignee before completion';end if;
 if not exists(select 1 from public.cargo_units where job_id=w.job_id and parent_id is null)
 or exists(select 1 from public.cargo_units where job_id=w.job_id and (processing_status is distinct from 'processed' or metadata->>'editor_draft'='true'
 or (parent_id is null and coalesce(current_location_id,warehouse_location_id) is null))) then
 raise exception 'Process all cargo and assign root cargo locations before completion';end if;
 if exists(select 1 from public.warehouse_visits where warehouse_receipt_id=w.id and direction='inbound' and time_in is not null and driver_id_verified is distinct from true) then
 raise exception 'Verify the checked-in driver ID before completion';end if;
 if exists(select 1 from public.operational_flags where warehouse_receipt_id=w.id and active) then raise exception 'Resolve open exceptions before completion';end if;
 if exists(select 1 from public.receiving_controls where warehouse_receipt_id=w.id and not((verified and lower(status) not in ('pending','hold')) or lower(status) in ('complete','cleared','released'))) then
 raise exception 'Resolve receiving compliance controls before completion';end if;
 select count(*) into count_links from public.transport_receiving_links where warehouse_receipt_id=w.id and status<>'CANCELLED';
 if count_links>1 then raise exception 'Multiple transport links require individual reconciliation';end if;
 if count_links=1 then
 select * into l from public.transport_receiving_links where warehouse_receipt_id=w.id and status<>'CANCELLED';
 if p_transport_quantity is null or p_transport_quantity<0 or p_transport_quantity='NaN'::numeric or p_transport_quantity='Infinity'::numeric then raise exception 'Enter confirmed transport quantity in the transport unit';end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(w.organization_id::text||':wr-transport:'||l.transport_order_id::text,0));
 select pieces into expected from public.transport_orders where id=l.transport_order_id and organization_id=w.organization_id;
 select coalesce(sum(received_quantity),0)+p_transport_quantity into cumulative from public.transport_receiving_links where transport_order_id=l.transport_order_id and id<>l.id and status<>'CANCELLED';
 v_status:=case when expected>0 and cumulative<expected then 'PARTIAL' else 'RECEIVED' end;
 update public.transport_receiving_links set received_quantity=p_transport_quantity,status=v_status,updated_at=now() where id=l.id;
 end if;
 update public.warehouse_receipts set status='completed',completed_at=now(),received_at=coalesce(received_at,now()),processing_status='completed' where id=w.id;
 insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id) values(w.organization_id,w.job_id,w.id,'STEP_COMPLETED',jsonb_build_object('step_key','complete','transport_quantity',p_transport_quantity,'transport_state',v_status),auth.uid());
 return jsonb_build_object('completed',true,'transport_state',v_status);
end $function$
;
create or replace function public.nodara_save_wr_party(p_wr_id uuid,p_role text,p_entity_id uuid,p_display_name text,p_address_id uuid,p_contact_id uuid)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare w public.warehouse_receipts%rowtype; e public.entities%rowtype; a public.entity_addresses%rowtype; c public.entity_contacts%rowtype; r text; nm text;
begin
 select * into w from public.warehouse_receipts where id=p_wr_id for update;
 if w.id is null or not public.is_org_member(w.organization_id) then raise exception 'Receipt access denied' using errcode='42501'; end if;
 r:=lower(p_role);
 if r not in ('customer','shipper','consignee') then raise exception 'Invalid party role';end if;
 nm:=nullif(trim(p_display_name),'');
 if p_entity_id is not null then
 select * into e from public.entities where id=p_entity_id and organization_id=w.organization_id;
 if e.id is null then raise exception 'Entity unavailable' using errcode='42501';end if;
 nm:=e.name;
 end if;
 if p_address_id is not null then
 select * into a from public.entity_addresses where id=p_address_id and entity_id=e.id and organization_id=w.organization_id;
 if a.id is null then raise exception 'Address unavailable' using errcode='42501';end if;
 end if;
 if p_contact_id is not null then
 select * into c from public.entity_contacts where id=p_contact_id and entity_id=e.id and organization_id=w.organization_id;
 if c.id is null then raise exception 'Contact unavailable' using errcode='42501';end if;
 end if;
 if r='customer' and nm is not null and e.id is null then raise exception 'Customer must be a saved entity';end if;
 if nm is null then
 delete from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)=r;
 else
 select role into r from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)=lower(p_role) limit 1;
 r:=coalesce(r,lower(p_role));
 insert into public.warehouse_receipt_parties(organization_id,warehouse_receipt_id,role,entity_id,display_name,phone,email,address_id,contact_id,address_text,contact_text)
 values(w.organization_id,w.id,r,e.id,nm,coalesce(c.phone,e.phone),coalesce(c.email,e.email),a.id,c.id,nullif(concat_ws(', ',a.line1,a.line2,a.city,a.state_region,a.postal_code),''),nullif(concat_ws(' · ',c.name,c.phone,c.email),''))
 on conflict(warehouse_receipt_id,role) do update set entity_id=excluded.entity_id,display_name=excluded.display_name,phone=excluded.phone,email=excluded.email,address_id=excluded.address_id,contact_id=excluded.contact_id,address_text=excluded.address_text,contact_text=excluded.contact_text;
 end if;
 if lower(p_role)='customer' then update public.jobs set customer_id=e.id where id=w.job_id and organization_id=w.organization_id;end if;
 update public.warehouse_receipts set identification_status=case when exists(select 1 from public.jobs where id=w.job_id and customer_id is not null) and exists(select 1 from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)='shipper' and nullif(trim(display_name),'') is not null) and exists(select 1 from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)='consignee' and nullif(trim(display_name),'') is not null) then 'identified' else 'pending' end where id=w.id;
 return jsonb_build_object('saved',true);
end $$;
revoke all on function public.nodara_save_wr_party(uuid,text,uuid,text,uuid,uuid) from public,anon;
grant execute on function public.nodara_save_wr_party(uuid,text,uuid,text,uuid,uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.nodara_sync_cargo_unit_object()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare j jsonb:=to_jsonb(new); v_org uuid:=nullif(j->>'organization_id','')::uuid; v_source uuid; v_parent uuid:=nullif(coalesce(j->>'parent_id',j->>'parent_cargo_id'),'')::uuid;
begin
  v_source:=nullif(coalesce(j->>'warehouse_receipt_id',j->>'receipt_id',j->'metadata'->>'warehouse_receipt_id'),'')::uuid;
  if v_source is null and nullif(j->>'job_id','') is not null then select wr.id into v_source from public.warehouse_receipts wr where wr.job_id=nullif(j->>'job_id','')::uuid order by wr.created_at desc limit 1; end if;
  new.cargo_object_id:=new.id;
  insert into public.cargo_objects(id,organization_id,cargo_code,source_type,source_id,parent_cargo_id,package_type,quantity,uom,description,gross_weight,weight_unit,length,width,height,dimension_unit,volume_cbm,status,metadata,dimension_basis,gross_weight_basis,measurement_status,updated_at)
  values(new.id,v_org,coalesce(j->>'uin',j->>'cargo_code',j->>'handling_unit_code',j->>'handling_unit_id'),case when v_source is null then 'DIRECT' else 'WAREHOUSE_RECEIPT' end,v_source,case when v_parent is not null and exists(select 1 from public.cargo_objects where id=v_parent) then v_parent else null end,coalesce(j->>'package_type',j->>'type'),coalesce(nullif(j->>'quantity','')::numeric,1),coalesce(j->>'uom',j->>'unit'),coalesce(j->>'description',j->>'commodity'),nullif(coalesce(j->>'gross_weight',j->>'weight',j->>'weight_lb'),'')::numeric,coalesce(j->>'weight_unit','LB'),nullif(coalesce(j->>'length',j->>'length_in'),'')::numeric,nullif(coalesce(j->>'width',j->>'width_in'),'')::numeric,nullif(coalesce(j->>'height',j->>'height_in'),'')::numeric,coalesce(j->>'dimension_unit','IN'),nullif(j->>'volume_cbm','')::numeric,coalesce(j->>'status','AVAILABLE'),jsonb_build_object('legacy_cargo_unit_id',new.id,'warehouse_receipt_id',v_source)||case when j->'metadata' ? 'wr_details' then jsonb_build_object('wr_details',j->'metadata'->'wr_details','inventory_control_level',j->'metadata'->'inventory_control_level','sku',j->'sku','part_number',j->'part_number','lot_number',j->'lot_number','serial_number',j->'serial_number','units_per_parent',j->'units_per_parent') else '{}'::jsonb end,coalesce(j->>'dimension_basis','PER_UNIT'),coalesce(j->>'gross_weight_basis','LINE_TOTAL'),coalesce(j->>'measurement_status','UNVERIFIED'),now())
  on conflict(id) do update set cargo_code=excluded.cargo_code,source_type=excluded.source_type,source_id=excluded.source_id,parent_cargo_id=coalesce(excluded.parent_cargo_id,cargo_objects.parent_cargo_id),package_type=excluded.package_type,quantity=excluded.quantity,uom=excluded.uom,description=excluded.description,gross_weight=excluded.gross_weight,weight_unit=excluded.weight_unit,length=excluded.length,width=excluded.width,height=excluded.height,dimension_unit=excluded.dimension_unit,volume_cbm=excluded.volume_cbm,status=excluded.status,dimension_basis=excluded.dimension_basis,gross_weight_basis=excluded.gross_weight_basis,measurement_status=excluded.measurement_status,metadata=coalesce(cargo_objects.metadata,'{}'::jsonb)||excluded.metadata,updated_at=now();
  return new;
end $function$
;


