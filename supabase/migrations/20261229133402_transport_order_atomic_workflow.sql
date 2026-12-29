-- Repair the actual schema used by the Transport Order editor.
create table if not exists public.organization_facilities (
 id uuid primary key default gen_random_uuid(),organization_id uuid not null references public.organizations(id) on delete cascade,
 name text not null check(length(trim(name))>0),line1 text,line2 text,city text,state_region text,postal_code text,country_code text,
 latitude numeric,longitude numeric,is_active boolean not null default true,is_default_warehouse boolean not null default false,
 created_at timestamptz not null default now(),updated_at timestamptz not null default now()
);
alter table public.organization_facilities enable row level security;
create policy to_facility_read on public.organization_facilities for select to authenticated using (public.is_org_member(organization_id));
create policy to_facility_insert on public.organization_facilities for insert to authenticated with check (public.is_org_member(organization_id));
create policy to_facility_update on public.organization_facilities for update to authenticated using (public.is_org_member(organization_id)) with check (public.is_org_member(organization_id));
revoke all on public.organization_facilities from anon,public;
grant select,insert,update on public.organization_facilities to authenticated;
create index if not exists to_facility_org_idx on public.organization_facilities(organization_id,is_active);
alter table public.transport_orders add column if not exists delivery_facility_id uuid references public.organization_facilities(id);
alter table public.transport_orders add column if not exists pickup_facility_id uuid references public.organization_facilities(id);
alter table public.transport_orders add column if not exists delivery_to_warehouse boolean not null default false;
alter table public.transport_orders drop constraint transport_orders_order_type_check;
alter table public.transport_orders add constraint transport_orders_order_type_check check(order_type in('PICKUP','DELIVERY','TRANSFER','DRAYAGE','PICKUP_DELIVERY'));
-- Preserve existing receiving relationships, but stop treating every external delivery as an inbound order.

create or replace function public.nodara_to_guard_facility() returns trigger language plpgsql set search_path='' as $$
begin
 if new.pickup_facility_id is not null and not exists(select 1 from public.organization_facilities f where f.id=new.pickup_facility_id and f.organization_id=new.organization_id) then raise exception 'Pickup facility belongs to another workspace';end if;
 if new.delivery_facility_id is not null and not exists(select 1 from public.organization_facilities f where f.id=new.delivery_facility_id and f.organization_id=new.organization_id) then raise exception 'Delivery facility belongs to another workspace';end if;
 if new.delivery_facility_id is not null then new.delivery_to_warehouse=true;end if;
 return new;
end $$;
create trigger nodara_to_facility_guard before insert or update of pickup_facility_id,delivery_facility_id,delivery_to_warehouse on public.transport_orders for each row execute function public.nodara_to_guard_facility();
revoke all on function public.nodara_to_guard_facility() from public,anon;

create or replace function public.nodara_link_transport_order_sources(p_transport_order_id uuid) returns integer
language plpgsql security invoker set search_path='' as $$
declare o uuid;n integer;
begin
 select organization_id into o from public.transport_orders where id=p_transport_order_id;
 if auth.uid() is null or o is null or not public.is_org_member(o) then raise exception 'Transport order unavailable';end if;
 update public.operational_links l set active=false,updated_at=now()
 where l.organization_id=o and l.target_type='TRANSPORT_ORDER' and l.target_id=p_transport_order_id and l.relationship='TRANSPORTS' and l.metadata->>'derived_from'='transport_order_cargo' and l.active
 and not exists(select 1 from public.transport_order_cargo c where c.organization_id=o and c.transport_order_id=p_transport_order_id and c.source_id=l.source_id and upper(c.source_type) in ('CARGO_RELEASE','CR'));
 with src as (
 select c.source_id,sum(c.quantity) qty,case when count(distinct c.package_type)=1 then max(c.package_type) else 'MIXED' end uom
 from public.transport_order_cargo c join public.cargo_releases r on r.id=c.source_id and r.organization_id=o
 where c.organization_id=o and c.transport_order_id=p_transport_order_id and upper(c.source_type) in('CARGO_RELEASE','CR') group by c.source_id
 )
 insert into public.operational_links(organization_id,source_type,source_id,target_type,target_id,relationship,metadata,active,updated_at)
 select o,'CARGO_RELEASE',source_id,'TRANSPORT_ORDER',p_transport_order_id,'TRANSPORTS',jsonb_build_object('quantity',qty,'uom',uom,'derived_from','transport_order_cargo'),true,now() from src
 on conflict(organization_id,source_type,source_id,target_type,target_id,relationship) do update set active=true,metadata=excluded.metadata,updated_at=now()
 where not public.operational_links.active or public.operational_links.metadata is distinct from excluded.metadata;
 get diagnostics n=row_count;return n;
end $$;
revoke all on function public.nodara_link_transport_order_sources(uuid) from public,anon;grant execute on function public.nodara_link_transport_order_sources(uuid) to authenticated;

-- One atomic save; preserve existing line identifiers, and safely retry a new UUID.
create or replace function public.nodara_to_save(p_org uuid,p_id uuid,p_expected_updated_at timestamptz,p_header jsonb,p_cargo jsonb,p_references jsonb,p_override_reason text default null)
returns public.transport_orders language plpgsql security invoker set search_path='' as $$
declare t public.transport_orders;h public.transport_orders;x jsonb; l public.transport_order_cargo;oldline public.transport_order_cargo;ref public.transport_order_references;crl public.cargo_release_lines;cr public.cargo_releases; qualification jsonb; ids uuid[]:='{}';rids uuid[]:='{}'; seq integer:=0; total_qty numeric:=0;total_kg numeric:=0;known_weight boolean:=false; eid uuid; pair record;fresh boolean; same_source boolean; v_uom text;
begin
 if auth.uid() is null or not public.is_org_member(p_org) or p_id is null then raise exception 'Workspace access denied';end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('to:'||p_org::text||':'||p_id::text,0));
 select * into t from public.transport_orders where id=p_id and organization_id=p_org for update;
 fresh:=not found;
 if not fresh and p_expected_updated_at is null then return t;end if;
 if fresh and p_expected_updated_at is not null then raise exception 'Transport order no longer exists';end if;
 if not fresh and t.updated_at is distinct from p_expected_updated_at then raise exception 'This order changed. Reopen the record before saving.';end if;
 if not fresh and upper(t.status) in('CANCELLED','VOID','DELIVERED','COMPLETED','CLOSED') then raise exception 'This order is closed; retain its execution record';end if;
 if jsonb_typeof(p_header) is distinct from 'object' or jsonb_typeof(p_cargo) is distinct from 'array' or jsonb_typeof(p_references) is distinct from 'array' or jsonb_array_length(p_cargo)>1000 or jsonb_array_length(p_references)>200 then raise exception 'Invalid transport order data';end if;
 h:=jsonb_populate_record(case when fresh then null::public.transport_orders else t end,p_header);
 h.order_type:=upper(coalesce(h.order_type,'PICKUP'));
 if h.order_type not in('PICKUP','DELIVERY','TRANSFER','DRAYAGE','PICKUP_DELIVERY') then raise exception 'Choose a valid transport type';end if;
 h.currency:=upper(coalesce(nullif(trim(h.currency),''),'USD'));h.delivery_to_warehouse:=coalesce(h.delivery_to_warehouse,false) or h.delivery_facility_id is not null;
 if h.scheduled_start is not null and h.scheduled_end is not null and h.scheduled_end<h.scheduled_start then raise exception 'Delivery appointment must not precede pickup';end if;
 foreach eid in array array[h.customer_id,h.shipper_id,h.consignee_id,h.carrier_id,h.pickup_entity_id,h.delivery_entity_id] loop
  if eid is not null and not exists(select 1 from public.entities e where e.id=eid and e.organization_id=p_org) then raise exception 'Party belongs to another workspace';end if;
 end loop;
 for pair in select * from (values(h.pickup_entity_id,h.pickup_address_id,h.pickup_contact_id),(h.delivery_entity_id,h.delivery_address_id,h.delivery_contact_id)) q(entity_id,address_id,contact_id) loop
  if pair.address_id is not null and not exists(select 1 from public.entity_addresses a where a.id=pair.address_id and a.organization_id=p_org and a.entity_id=pair.entity_id) then raise exception 'Address no longer belongs to the selected party';end if;
  if pair.contact_id is not null and not exists(select 1 from public.entity_contacts c where c.id=pair.contact_id and c.organization_id=p_org and c.entity_id=pair.entity_id) then raise exception 'Contact no longer belongs to the selected party';end if;
 end loop;
 if h.carrier_id is not null then
  qualification:=public.nodara_vendor_qualification(p_org,h.carrier_id);
  if qualification->>'qualification'='BLOCKED' and (fresh or h.carrier_id is distinct from t.carrier_id or not exists(select 1 from public.vendor_qualification_overrides v where v.organization_id=p_org and v.vendor_id=h.carrier_id and v.context_type='TRANSPORT_ORDER' and v.context_id=p_id and v.revoked_at is null and (v.expires_at is null or v.expires_at>now())))
  and nullif(trim(p_override_reason),'') is null then raise exception 'Carrier requires a documented compliance override';end if;
 end if;
 if fresh then
  insert into public.transport_orders(id,organization_id,order_number,status,order_type,customer_id,customer_reference,customer_name,shipper_id,shipper_name,consignee_id,consignee_name,carrier_id,carrier_name,pickup_entity_id,pickup_address_id,pickup_contact_id,pickup_name,pickup_address,pickup_contact,pickup_latitude,pickup_longitude,pickup_appointment_reference,pickup_instructions,pickup_facility_id,delivery_entity_id,delivery_facility_id,delivery_address_id,delivery_contact_id,delivery_name,delivery_address,delivery_contact,delivery_latitude,delivery_longitude,delivery_appointment_reference,delivery_instructions,delivery_to_warehouse,scheduled_start,scheduled_end,equipment,driver_name,vehicle_reference,instructions,notes,sell_amount,buy_amount,currency,carrier_reference)
  values(p_id,p_org,'','DRAFT',h.order_type,h.customer_id,h.customer_reference,h.customer_name,h.shipper_id,h.shipper_name,h.consignee_id,h.consignee_name,h.carrier_id,h.carrier_name,h.pickup_entity_id,h.pickup_address_id,h.pickup_contact_id,h.pickup_name,h.pickup_address,h.pickup_contact,h.pickup_latitude,h.pickup_longitude,h.pickup_appointment_reference,h.pickup_instructions,h.pickup_facility_id,h.delivery_entity_id,h.delivery_facility_id,h.delivery_address_id,h.delivery_contact_id,h.delivery_name,h.delivery_address,h.delivery_contact,h.delivery_latitude,h.delivery_longitude,h.delivery_appointment_reference,h.delivery_instructions,h.delivery_to_warehouse,h.scheduled_start,h.scheduled_end,h.equipment,h.driver_name,h.vehicle_reference,h.instructions,h.notes,h.sell_amount,h.buy_amount,h.currency,h.carrier_reference) returning * into t;
 else
  update public.transport_orders set order_type=h.order_type,customer_id=h.customer_id,customer_reference=h.customer_reference,customer_name=h.customer_name,shipper_id=h.shipper_id,shipper_name=h.shipper_name,consignee_id=h.consignee_id,consignee_name=h.consignee_name,carrier_id=h.carrier_id,carrier_name=h.carrier_name,pickup_entity_id=h.pickup_entity_id,pickup_address_id=h.pickup_address_id,pickup_contact_id=h.pickup_contact_id,pickup_name=h.pickup_name,pickup_address=h.pickup_address,pickup_contact=h.pickup_contact,pickup_latitude=h.pickup_latitude,pickup_longitude=h.pickup_longitude,pickup_appointment_reference=h.pickup_appointment_reference,pickup_instructions=h.pickup_instructions,pickup_facility_id=h.pickup_facility_id,delivery_entity_id=h.delivery_entity_id,delivery_facility_id=h.delivery_facility_id,delivery_address_id=h.delivery_address_id,delivery_contact_id=h.delivery_contact_id,delivery_name=h.delivery_name,delivery_address=h.delivery_address,delivery_contact=h.delivery_contact,delivery_latitude=h.delivery_latitude,delivery_longitude=h.delivery_longitude,delivery_appointment_reference=h.delivery_appointment_reference,delivery_instructions=h.delivery_instructions,delivery_to_warehouse=h.delivery_to_warehouse,scheduled_start=h.scheduled_start,scheduled_end=h.scheduled_end,equipment=h.equipment,driver_name=h.driver_name,vehicle_reference=h.vehicle_reference,instructions=h.instructions,notes=h.notes,sell_amount=h.sell_amount,buy_amount=h.buy_amount,currency=h.currency,carrier_reference=h.carrier_reference,updated_at=now() where id=p_id and organization_id=p_org returning * into t;
 end if;
 if h.carrier_id is not null and qualification->>'qualification'='BLOCKED' and nullif(trim(p_override_reason),'') is not null then
  insert into public.vendor_qualification_overrides(organization_id,vendor_id,context_type,context_id,reason,qualification_snapshot,approved_by,metadata)
  values(p_org,h.carrier_id,'TRANSPORT_ORDER',p_id,trim(p_override_reason),qualification,auth.uid(),jsonb_build_object('order_number',t.order_number));
 end if;
 for x in select value from jsonb_array_elements(p_cargo) loop
  l:=jsonb_populate_record(null::public.transport_order_cargo,x);l.id:=coalesce(l.id,gen_random_uuid());seq:=seq+1;
  if l.id=any(ids) then raise exception 'Duplicate cargo line';end if;ids:=array_append(ids,l.id);
  select * into oldline from public.transport_order_cargo c where c.id=l.id and c.transport_order_id=p_id and c.organization_id=p_org;
  same_source:=found and oldline.source_type is not distinct from l.source_type and oldline.source_id is not distinct from l.source_id and oldline.source_line_id is not distinct from l.source_line_id and oldline.quantity is not distinct from l.quantity;
  if l.quantity is null or l.quantity<=0 or l.quantity::text in('NaN','Infinity','-Infinity') or coalesce(l.gross_weight,0)<0 or coalesce(l.length,0)<0 or coalesce(l.width,0)<0 or coalesce(l.height,0)<0 then raise exception 'Invalid cargo quantity or measurement';end if;
  l.package_type:=upper(coalesce(nullif(trim(l.package_type),''),'PCS'));l.dimension_unit:=upper(coalesce(l.dimension_unit,'IN'));l.weight_unit:=upper(coalesce(l.weight_unit,'KG'));
  if l.dimension_unit not in('IN','CM') or l.weight_unit not in('KG','LB') then raise exception 'Choose metric or imperial units';end if;
  if upper(coalesce(l.source_type,'')) in('CARGO_RELEASE','CR') and not same_source then
   select * into cr from public.cargo_releases where id=l.source_id and organization_id=p_org and status not in('CANCELLED','VOID');
   select * into crl from public.cargo_release_lines where id=l.source_line_id and cargo_release_id=cr.id and organization_id=p_org;
   if cr.id is null or crl.id is null or l.quantity>coalesce(crl.requested_quantity,0) then raise exception 'Linked release line is unavailable or quantity exceeds its authorization';end if;
   l.source_type:='CARGO_RELEASE';l.cargo_unit_id:=coalesce(crl.cargo_unit_id,crl.requested_cargo_unit_id);l.package_type:=coalesce(crl.uom,crl.requested_uom,l.package_type);
  elsif not same_source and l.source_type is not null then
   raise exception 'Choose cargo through the supported source selector';
  elsif l.source_type is null then l.cargo_unit_id:=null;l.source_id:=null;l.source_line_id:=null;
  end if;
  l.volume_cbm:=case when l.length>0 and l.width>0 and l.height>0 then l.length*l.width*l.height*l.quantity*case when l.dimension_unit='IN' then 0.000016387064 else 0.000001 end else null end;
  insert into public.transport_order_cargo(id,organization_id,transport_order_id,line_no,quantity,package_type,description,commodity,marks_numbers,length,width,height,dimension_unit,gross_weight,weight_unit,volume_cbm,hazmat,stackable,metadata,source_type,source_id,source_line_id,cargo_unit_id)
  values(l.id,p_org,p_id,seq,l.quantity,l.package_type,l.description,l.commodity,l.marks_numbers,l.length,l.width,l.height,l.dimension_unit,l.gross_weight,l.weight_unit,l.volume_cbm,coalesce(l.hazmat,false),l.stackable,coalesce(oldline.metadata,'{}')||coalesce(l.metadata,'{}'),l.source_type,l.source_id,l.source_line_id,l.cargo_unit_id)
  on conflict(id) do update set line_no=excluded.line_no,quantity=excluded.quantity,package_type=excluded.package_type,description=excluded.description,commodity=excluded.commodity,marks_numbers=excluded.marks_numbers,length=excluded.length,width=excluded.width,height=excluded.height,dimension_unit=excluded.dimension_unit,gross_weight=excluded.gross_weight,weight_unit=excluded.weight_unit,volume_cbm=excluded.volume_cbm,hazmat=excluded.hazmat,stackable=excluded.stackable,metadata=excluded.metadata,source_type=excluded.source_type,source_id=excluded.source_id,source_line_id=excluded.source_line_id,cargo_unit_id=excluded.cargo_unit_id,updated_at=now()
  where public.transport_order_cargo.organization_id=p_org and public.transport_order_cargo.transport_order_id=p_id;
  if not found then raise exception 'Cargo line belongs to another order';end if;
  total_qty:=total_qty+l.quantity;if l.gross_weight is not null then total_kg:=total_kg+l.gross_weight*case when l.weight_unit='LB' then 0.45359237 else 1 end;known_weight:=true;end if;
 end loop;
 delete from public.transport_order_cargo where organization_id=p_org and transport_order_id=p_id and not(id=any(ids));
 if exists(select 1 from public.transport_order_cargo c where c.organization_id=p_org and c.transport_order_id=p_id and upper(c.source_type) in('CR','CARGO_RELEASE') and c.source_line_id is not null group by c.source_line_id having count(*)>1) then raise exception 'A release line is already linked; edit its quantity instead';end if;
 for x in select value from jsonb_array_elements(p_references) loop
  ref:=jsonb_populate_record(null::public.transport_order_references,x);ref.id:=coalesce(ref.id,gen_random_uuid());if ref.id=any(rids) or nullif(trim(ref.reference_value),'') is null then raise exception 'Invalid or duplicate reference';end if;rids:=array_append(rids,ref.id);
  insert into public.transport_order_references(id,organization_id,transport_order_id,reference_type,reference_value,label,is_primary,metadata)
  values(ref.id,p_org,p_id,coalesce(nullif(trim(ref.reference_type),''),'OTHER'),trim(ref.reference_value),ref.label,coalesce(ref.is_primary,false),coalesce(ref.metadata,'{}'))
  on conflict(id) do update set reference_type=excluded.reference_type,reference_value=excluded.reference_value,label=excluded.label,is_primary=excluded.is_primary,metadata=excluded.metadata,updated_at=now() where public.transport_order_references.organization_id=p_org and public.transport_order_references.transport_order_id=p_id;
  if not found then raise exception 'Reference belongs to another order';end if;
 end loop;
 delete from public.transport_order_references where organization_id=p_org and transport_order_id=p_id and not(id=any(rids));
 -- Legacy header-only records retain declared quantities until detailed lines replace them.
 update public.transport_orders set pieces=case when seq>0 then total_qty else h.pieces end,weight=case when seq>0 then case when known_weight then total_kg end else h.weight end,weight_unit=case when seq>0 then 'KG' else coalesce(h.weight_unit,'KG') end,updated_at=now() where id=p_id and organization_id=p_org returning * into t;
 perform public.nodara_link_transport_order_sources(p_id);
 return t;
end $$;
revoke all on function public.nodara_to_save(uuid,uuid,timestamptz,jsonb,jsonb,jsonb,text) from public,anon;
grant execute on function public.nodara_to_save(uuid,uuid,timestamptz,jsonb,jsonb,jsonb,text) to authenticated;

CREATE OR REPLACE FUNCTION public.nodara_incoming_transport_orders(p_organization_id uuid)
 RETURNS TABLE(transport_order_id uuid, order_number text, customer_id uuid, customer_name text, status text, scheduled_arrival timestamp with time zone, actual_delivery_at timestamp with time zone, pieces numeric, weight numeric, weight_unit text, carrier_id uuid, carrier_name text, delivery_name text, delivery_address text, received_quantity numeric, receiving_state text)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
 select t.id,t.order_number,t.customer_id,coalesce(c.name,t.customer_name),t.status,t.scheduled_end,t.actual_delivery_at,t.pieces,t.weight,t.weight_unit,t.carrier_id,coalesce(car.name,t.carrier_name),t.delivery_name,t.delivery_address,
 coalesce((select sum(coalesce(l.received_quantity,0)) from transport_receiving_links l where l.transport_order_id=t.id and l.status<>'CANCELLED'),0),
 case when exists(select 1 from transport_receiving_links l where l.transport_order_id=t.id and l.status='RECEIVING') then 'RECEIVING'
      when exists(select 1 from transport_receiving_links l where l.transport_order_id=t.id and l.status='PARTIAL') then 'PARTIAL'
      when exists(select 1 from transport_receiving_links l where l.transport_order_id=t.id and l.status='RECEIVED') and coalesce(t.pieces,0)<=coalesce((select sum(coalesce(l.received_quantity,0)) from transport_receiving_links l where l.transport_order_id=t.id and l.status<>'CANCELLED'),0) then 'RECEIVED'
      when t.actual_delivery_at is not null or upper(coalesce(t.status,'')) in ('DELIVERED','COMPLETED') then 'AT_WAREHOUSE' else 'INCOMING' end
 from transport_orders t left join entities c on c.id=t.customer_id left join entities car on car.id=t.carrier_id
 where t.organization_id=p_organization_id and auth.uid() is not null and public.is_org_member(p_organization_id) and upper(coalesce(t.status,'')) not in ('CANCELLED','VOID')
 and (t.delivery_to_warehouse or t.delivery_facility_id is not null or exists(select 1 from public.transport_receiving_links l where l.organization_id=t.organization_id and l.transport_order_id=t.id and l.status<>'CANCELLED'))
 and not (exists(select 1 from transport_receiving_links l where l.transport_order_id=t.id and l.status='RECEIVED') and coalesce(t.pieces,0)<=coalesce((select sum(coalesce(l2.received_quantity,0)) from transport_receiving_links l2 where l2.transport_order_id=t.id and l2.status<>'CANCELLED'),0))
 order by case when t.actual_delivery_at is not null then 0 else 1 end,t.scheduled_end nulls last,t.created_at;
$function$
;

create or replace function public.nodara_to_transition(p_org uuid,p_id uuid,p_action text,p_confirmed boolean,p_note text default null)
returns public.transport_orders language plpgsql security invoker set search_path='' as $$
declare t public.transport_orders; a text:=upper(trim(p_action));s text; next_state text; qualification jsonb;
begin
 if auth.uid() is null or not public.is_org_member(p_org) or p_confirmed is distinct from true then raise exception 'Confirmation and workspace access required';end if;
 select * into t from public.transport_orders where organization_id=p_org and id=p_id for update;
 if not found then raise exception 'Transport order unavailable';end if;
 s:=upper(t.status);
 if a='IN_TRANSIT' then a:='PICKED_UP';end if;
 if a='DELIVERED' and t.actual_delivery_at is not null or a='PICKED_UP' and t.actual_pickup_at is not null or a='DISPATCHED' and s='DISPATCHED' or a='CANCELLED' and s='CANCELLED' then return t;end if;
 if s in ('CANCELLED','VOID','DELIVERED','COMPLETED','CLOSED') then raise exception 'This order is closed';end if;
 if a='DISPATCHED' then
  if s in ('IN_TRANSIT','PICKED_UP') or t.actual_pickup_at is not null then raise exception 'Already picked up';end if;
  if t.carrier_id is not null then qualification:=public.nodara_vendor_qualification(p_org,t.carrier_id);
   if qualification->>'qualification'='BLOCKED' and not exists(select 1 from public.vendor_qualification_overrides v where v.organization_id=p_org and v.vendor_id=t.carrier_id and v.context_type='TRANSPORT_ORDER' and v.context_id=p_id and v.revoked_at is null and (v.expires_at is null or v.expires_at>now())) then raise exception 'Carrier compliance override required';end if;
  end if;
  next_state:='DISPATCHED';
 elsif a='PICKED_UP' then next_state:='IN_TRANSIT';
 elsif a='DELIVERED' then next_state:='DELIVERED';
 elsif a='CANCELLED' then
  if t.actual_pickup_at is not null or t.actual_delivery_at is not null or exists(select 1 from public.transport_receiving_links l where l.organization_id=p_org and l.transport_order_id=p_id and l.status<>'CANCELLED') then raise exception 'Cargo movement or receiving already recorded. Retain this order.';end if;
  next_state:='CANCELLED';
 else raise exception 'Unsupported transport action';end if;
 update public.transport_orders set status=next_state,actual_pickup_at=case when a='PICKED_UP' then coalesce(actual_pickup_at,now()) else actual_pickup_at end,actual_delivery_at=case when a='DELIVERED' then coalesce(actual_delivery_at,now()) else actual_delivery_at end,
 metadata=coalesce(metadata,'{}')||jsonb_build_object('execution_history',coalesce(metadata->'execution_history','[]')||jsonb_build_array(jsonb_build_object('action',a,'at',now(),'by',auth.uid(),'note',p_note))),updated_at=now() where organization_id=p_org and id=p_id returning * into t;
 return t;
end $$;
revoke all on function public.nodara_to_transition(uuid,uuid,text,boolean,text) from public,anon;
grant execute on function public.nodara_to_transition(uuid,uuid,text,boolean,text) to authenticated;
create or replace function public.nodara_set_transport_milestone(p_transport_order_id uuid,p_milestone text) returns public.transport_orders
language plpgsql security invoker set search_path='' as $$
declare o uuid;begin select organization_id into o from public.transport_orders where id=p_transport_order_id;
return public.nodara_to_transition(o,p_transport_order_id,p_milestone,true,null);end $$;
revoke all on function public.nodara_set_transport_milestone(uuid,text) from public,anon;
grant execute on function public.nodara_set_transport_milestone(uuid,text) to authenticated;

create or replace function public.nodara_to_link_shipment(p_org uuid,p_id uuid,p_shipment_id uuid)
returns void language plpgsql security invoker set search_path='' as $$
begin
 if auth.uid() is null or not public.is_org_member(p_org) then raise exception 'Workspace access denied';end if;
 if not exists(select 1 from public.transport_orders where organization_id=p_org and id=p_id and upper(status) not in ('CANCELLED','VOID')) or not exists(select 1 from public.shipments where organization_id=p_org and id=p_shipment_id) then raise exception 'Record unavailable';end if;
 insert into public.operational_links(organization_id,source_type,source_id,target_type,target_id,relationship,metadata,active) values(p_org,'SHIPMENT',p_shipment_id,'TRANSPORT_ORDER',p_id,'TRANSPORTS',jsonb_build_object('manual',true),true)
 on conflict(organization_id,source_type,source_id,target_type,target_id,relationship) do update set active=true,updated_at=now();
end $$;
revoke all on function public.nodara_to_link_shipment(uuid,uuid,uuid) from public,anon;
grant execute on function public.nodara_to_link_shipment(uuid,uuid,uuid) to authenticated;

do $gate$
declare o uuid;u uuid;tid uuid:=gen_random_uuid();tid2 uuid:=gen_random_uuid();lid uuid:=gen_random_uuid();lid2 uuid:=gen_random_uuid();fid uuid;rid uuid:=gen_random_uuid();t public.transport_orders;h jsonb;lc jsonb;rf jsonb;wr jsonb;failed boolean;
begin
 select organization_id,user_id into o,u from public.organization_members where role::text in ('owner','admin') limit 1;
 if o is null then select organization_id,user_id into o,u from public.organization_members limit 1;end if;
 if o is null then raise exception 'No test workspace';end if;
 begin
 perform set_config('request.jwt.claim.sub',u::text,true);
 execute 'set local role authenticated';
 insert into public.organization_facilities(organization_id,name,line1) values(o,'Rollback test facility','Test street') returning id into fid;
 h:=jsonb_build_object('order_type','PICKUP_DELIVERY','pickup_name','Test pickup','delivery_facility_id',fid,'delivery_name','Test destination','delivery_to_warehouse',true);
 lc:=jsonb_build_array(jsonb_build_object('id',lid,'quantity',2,'package_type','BOX','description','Test','gross_weight',100,'weight_unit','LB','dimension_unit','CM','length',100,'width',100,'height',100),jsonb_build_object('id',lid2,'quantity',1,'gross_weight',10,'weight_unit','KG'));
 rf:=jsonb_build_array(jsonb_build_object('id',rid,'reference_type','PO','reference_value','TEST'));
 t:=public.nodara_to_save(o,tid,null,h,lc,rf);
 if nullif(t.order_number,'') is null or t.pieces<>3 or abs(t.weight-55.359237)>0.001 or not t.delivery_to_warehouse then raise exception 'Create or unit totals failed';end if;
 if (public.nodara_to_save(o,tid,null,h,lc,rf)).id<>tid then raise exception 'Retry failed';end if;
 if (select volume_cbm from public.transport_order_cargo where id=lid)<>2 then raise exception 'Volume failed';end if;
 t:=public.nodara_to_save(o,tid,t.updated_at,h,lc,rf);
 if not exists(select 1 from public.transport_order_references where id=rid) or not exists(select 1 from public.transport_order_cargo where id=lid) then raise exception 'Stable IDs failed';end if;
 failed:=false;begin perform public.nodara_to_save(o,tid,t.updated_at,h,jsonb_build_array(jsonb_build_object('quantity',-1)),rf);exception when others then failed:=true;end;
 if not failed or (select count(*) from public.transport_order_cargo where transport_order_id=tid)<>2 then raise exception 'Atomic rollback failed';end if;
 perform public.nodara_to_save(o,tid2,null,jsonb_build_object('order_type','DELIVERY','delivery_name','External'), '[]','[]');
 if not exists(select 1 from public.nodara_incoming_transport_orders(o) where transport_order_id=tid) or exists(select 1 from public.nodara_incoming_transport_orders(o) where transport_order_id=tid2) then raise exception 'Incoming filter failed';end if;
 t:=public.nodara_to_transition(o,tid,'DISPATCHED',true);
 if t.status<>'DISPATCHED' then raise exception 'Dispatch failed';end if;
 t:=public.nodara_to_transition(o,tid,'PICKED_UP',true);
 if t.actual_pickup_at is null then raise exception 'Pickup failed';end if;
 t:=public.nodara_to_transition(o,tid,'DELIVERED',true);
 if t.actual_delivery_at is null then raise exception 'Delivery failed';end if;
 t:=public.nodara_to_transition(o,tid2,'DELIVERED',true);
 if t.actual_pickup_at is not null then raise exception 'Fabricated pickup';end if;
 wr:=public.nodara_start_receiving(o,gen_random_uuid(),'TRANSPORT_ORDER','TEST',tid,null,'{}');
 if not exists(select 1 from public.transport_receiving_links where transport_order_id=tid and warehouse_receipt_id=(wr->>'warehouse_receipt_id')::uuid) then raise exception 'Receiving link failed';end if;
 raise exception using errcode='PZ001', message='Fixture passed; rollback';
 exception when sqlstate 'PZ001' then null;end;
end $gate$;
