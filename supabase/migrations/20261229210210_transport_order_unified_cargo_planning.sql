-- One transport planning catalog. This is read-only planning, not an inventory reservation.
create or replace function public.nodara_to_cargo_browse(p_org uuid,p_view text default 'receipt',p_query text default null,p_filters jsonb default '{}'::jsonb,p_group text default null,p_offset int default 0,p_limit int default 30)
returns jsonb language sql stable security invoker set search_path='' as $$
with recursive access as (select p_org org where auth.uid() is not null and public.is_org_member(p_org)),
tree as (
 select c.id,c.parent_id,c.id root_id,array[c.id] path,0 depth,coalesce(c.warehouse_location_id,c.current_location_id) loc_id
 from access a join public.cargo_units c on c.organization_id=a.org where c.parent_id is null
 union all
 select c.id,c.parent_id,t.root_id,t.path||c.id,t.depth+1,t.loc_id
 from tree t join public.cargo_units c on c.parent_id=t.id and c.organization_id=p_org where t.depth<31 and not c.id=any(t.path)
), wr_base as materialized (
 select w.id receipt_id,w.receipt_number,j.customer_id,e.name customer_name,
 coalesce((select p.display_name from public.warehouse_receipt_parties p where p.organization_id=p_org and p.warehouse_receipt_id=w.id and lower(p.role)='shipper' limit 1),'') shipper,
 coalesce((select p.display_name from public.warehouse_receipt_parties p where p.organization_id=p_org and p.warehouse_receipt_id=w.id and lower(p.role)='consignee' limit 1),'') consignee,
 concat_ws(' ',j.reference,(select string_agg(reference_value,' ') from public.shipment_references s where s.organization_id=p_org and s.warehouse_receipt_id=w.id)) refs,
 c.id cargo_id,c.parent_id,t.root_id,t.path,t.depth,c.handling_unit_code,c.quantity max_quantity,coalesce(c.uom,c.package_type,'EA') uom,c.package_type,c.description,c.sku,c.part_number,c.lot_number,c.serial_number,c.uin,
 c.weight_lb,c.length_in,c.width_in,c.height_in,c.gross_weight_basis,c.dimension_basis,c.metadata, loc.code location_code,
 (c.track_individually or nullif(c.serial_number,'') is not null) serialized,
 (coalesce(c.metadata->>'inventory_control_level','')<>'PACKAGING' and (c.inventory_item_id is not null or c.metadata->>'inventory_control_level'='INVENTORY' or not exists(select 1 from public.cargo_units k where k.organization_id=p_org and k.parent_id=c.id and k.quantity>0))) inventory,
 concat_ws(' · ',case when t.loc_id is null then 'Location not assigned' end,case when c.status::text='hold' or coalesce(c.metadata->>'inventory_hold','false')='true' then 'On hold' end,case when coalesce(c.metadata->'wr_details'->'regulatory'->>'regime','GENERAL')<>'GENERAL' then 'Regulated cargo' end) warning
 from tree t join public.cargo_units c on c.id=t.id and c.organization_id=p_org
 join public.jobs j on j.id=c.job_id and j.organization_id=p_org
 join lateral(select r.id,r.receipt_number,r.status from public.warehouse_receipts r where r.organization_id=p_org and r.job_id=c.job_id and r.status::text not in('cancelled','canceled') order by (r.id::text=coalesce(c.metadata->>'warehouse_receipt_id','')) desc,r.created_at desc,r.id limit 1) w on true
 left join public.entities e on e.id=j.customer_id and e.organization_id=p_org
 left join public.warehouse_locations loc on loc.id=t.loc_id and loc.organization_id=p_org
 where c.quantity>0 and c.status::text in('received','stored','allocated','picked','hold') and coalesce(c.processing_status,'processed')='processed' and coalesce(c.metadata->>'editor_draft','false')<>'true' and p_view<>'release'
), candidates as materialized (
 select 'WAREHOUSE_RECEIPT'::text source_type,b.receipt_id source_id,b.cargo_id source_line_id,b.receipt_number source_reference,b.receipt_number,b.customer_id,b.customer_name,b.shipper,b.consignee,b.refs,b.cargo_id,b.parent_id,b.root_id,b.path,b.depth,b.handling_unit_code,b.max_quantity,b.uom,b.package_type,b.description,b.sku,b.part_number,b.lot_number,b.serial_number,b.uin,b.weight_lb,b.length_in,b.width_in,b.height_in,b.gross_weight_basis,b.dimension_basis,b.location_code,b.serialized,b.inventory,b.warning,b.max_quantity measurement_quantity,
 case when p_view='inventory' then lower(coalesce(nullif(b.part_number,''),nullif(b.sku,''),b.cargo_id::text))||':'||upper(b.uom) when p_view='location' then coalesce(b.location_code,'Unassigned') else b.receipt_id::text end group_key,
 case when p_view='inventory' then coalesce(nullif(b.part_number,''),nullif(b.sku,''),nullif(b.description,''),b.handling_unit_code,'Cargo') when p_view='location' then coalesce(b.location_code,'Unassigned') else b.receipt_number end group_label
 from wr_base b where p_view in('receipt','inventory','location') and (p_view<>'inventory' or b.inventory)
 union all
 select 'CARGO_RELEASE',r.id,cl.id,r.release_number,wr.receipt_number,r.customer_id,e.name,
 coalesce((select p.display_name from public.warehouse_receipt_parties p where p.organization_id=p_org and p.warehouse_receipt_id=wr.id and lower(p.role)='shipper' limit 1),''),coalesce(ce.name,r.consignee_name,''),r.reference,coalesce(cl.cargo_unit_id,cl.requested_cargo_unit_id),c.parent_id,coalesce(t.root_id,c.id),coalesce(t.path,array[c.id]),coalesce(t.depth,0),c.handling_unit_code,cl.requested_quantity,coalesce(cl.uom,cl.requested_uom,c.uom,'EA'),c.package_type,coalesce(c.description,cl.part_number,cl.sku,'Release cargo'),coalesce(c.sku,cl.sku),coalesce(c.part_number,cl.part_number),coalesce(c.lot_number,cl.lot_number),coalesce(c.serial_number,cl.serial_number),c.uin,c.weight_lb,c.length_in,c.width_in,c.height_in,c.gross_weight_basis,c.dimension_basis,loc.code,coalesce(c.track_individually,false) or nullif(coalesce(c.serial_number,cl.serial_number),'') is not null,true,
 concat_ws(' · ',case when r.status='RELEASED' then 'Already released' else 'Release allocation' end,case when c.id is null then 'Source measurements not available' end),coalesce(nullif(c.quantity,0),cl.requested_quantity),r.id::text,r.release_number
 from access a join public.cargo_releases r on r.organization_id=a.org
 join public.cargo_release_lines cl on cl.cargo_release_id=r.id and cl.organization_id=r.organization_id
 left join public.cargo_units c on c.id=coalesce(cl.cargo_unit_id,cl.requested_cargo_unit_id) and c.organization_id=p_org
 left join tree t on t.id=c.id
 left join public.warehouse_locations loc on loc.id=coalesce(t.loc_id,cl.release_source_warehouse_location_id) and loc.organization_id=p_org
 left join lateral(select w.id,w.receipt_number from public.warehouse_receipts w where w.job_id=c.job_id and w.organization_id=p_org order by w.created_at desc limit 1) wr on true
 left join public.entities e on e.id=r.customer_id and e.organization_id=p_org
 left join public.entities ce on ce.id=r.consignee_id and ce.organization_id=p_org
 where p_view='release' and r.status not in('CANCELLED','VOID') and cl.requested_quantity>0
), filtered as materialized (
 select * from candidates x where
 (nullif(btrim(p_query),'') is null or strpos(lower(concat_ws(' ',x.source_reference,x.receipt_number,x.customer_name,x.shipper,x.consignee,x.part_number,x.sku,x.description,x.handling_unit_code,x.location_code,x.lot_number,x.serial_number,x.uin,x.refs)),lower(left(btrim(p_query),200)))>0)
 and not exists(select 1 from (values ('wr',coalesce(x.receipt_number,'')),('part',concat_ws(' ',x.part_number,x.sku)),('customer',coalesce(x.customer_name,'')),('shipper',coalesce(x.shipper,'')),('consignee',coalesce(x.consignee,'')),('location',coalesce(x.location_code,'')),('lot',concat_ws(' ',x.lot_number,x.serial_number,x.uin)),('reference',concat_ws(' ',x.refs,x.source_reference))) f(k,v) where nullif(btrim(p_filters->>f.k),'') is not null and strpos(lower(f.v),lower(left(btrim(p_filters->>f.k),200)))=0)
 and (p_group is null or x.group_key=p_group)
), summaries as (
 select group_key,min(group_label) group_label,min(customer_name) customer_name,min(receipt_number) receipt_number,count(*) line_count,count(distinct customer_id) customer_count,count(distinct location_code) location_count
 from filtered group by group_key
), gp as (select * from summaries order by group_label,group_key offset greatest(coalesce(p_offset,0),0) limit least(100,greatest(coalesce(p_limit,30),1))),
lp as (select * from filtered where p_group is not null order by path,source_line_id offset greatest(coalesce(p_offset,0),0) limit least(100,greatest(coalesce(p_limit,50),1)))
select jsonb_build_object('groups',case when p_group is null then coalesce((select jsonb_agg(to_jsonb(g) order by g.group_label,g.group_key) from gp g),'[]') else '[]'::jsonb end,'rows',coalesce((select jsonb_agg(to_jsonb(l) order by l.path,l.source_line_id) from lp l),'[]'),'total',case when p_group is null then (select count(*) from summaries) else (select count(*) from filtered) end)
$$;
revoke all on function public.nodara_to_cargo_browse(uuid,text,text,jsonb,text,int,int) from public,anon;
grant execute on function public.nodara_to_cargo_browse(uuid,text,text,jsonb,text,int,int) to authenticated;

-- Derive linked measurements on the server. Planned quantities never alter warehouse quantities.
create or replace function public.nodara_to_source_line(p_org uuid,p_type text,p_source uuid,p_line uuid,p_qty numeric)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare c public.cargo_units; w public.warehouse_receipts; r public.cargo_releases; cl public.cargo_release_lines; typ text; ref text; qty numeric; base_qty numeric; unit text; description text; by_unit boolean; dims_factor numeric; weight_factor numeric;
begin
 if auth.uid() is null or not public.is_org_member(p_org) or p_qty is null or p_qty<=0 or p_qty::text in ('NaN','Infinity','-Infinity') then raise exception 'Invalid source or quantity';end if;
 typ:=upper(p_type);
 if typ in ('CR','CARGO_RELEASE') then
  select * into r from public.cargo_releases where id=p_source and organization_id=p_org and status not in('CANCELLED','VOID');
  select * into cl from public.cargo_release_lines where id=p_line and organization_id=p_org and cargo_release_id=r.id;
  if cl.id is null then raise exception 'Release line unavailable';end if;
  select * into c from public.cargo_units where id=coalesce(cl.cargo_unit_id,cl.requested_cargo_unit_id) and organization_id=p_org;
  typ:='CARGO_RELEASE';ref:=r.release_number;qty:=cl.requested_quantity;unit:=coalesce(cl.uom,cl.requested_uom,c.uom,'EA');description:=coalesce(c.description,cl.part_number,cl.sku,'Release cargo');
 elsif typ in('WR','WAREHOUSE_RECEIPT') then
  select * into w from public.warehouse_receipts where id=p_source and organization_id=p_org and status::text not in('cancelled','canceled');
  select * into c from public.cargo_units where id=p_line and organization_id=p_org and job_id=w.job_id and quantity>0 and status::text in('received','stored','allocated','picked','hold') and coalesce(processing_status,'processed')='processed' and coalesce(metadata->>'editor_draft','false')<>'true';
  if c.id is null then raise exception 'Warehouse cargo line unavailable';end if;
  typ:='WAREHOUSE_RECEIPT';ref:=w.receipt_number;qty:=c.quantity;unit:=coalesce(c.uom,c.package_type,'EA');description:=coalesce(c.description,c.part_number,c.sku,c.handling_unit_code,c.package_type,'Cargo');
 else raise exception 'Choose an existing cargo source';end if;
 if p_qty>qty or qty is null then raise exception 'Planned quantity exceeds source quantity (%)',qty;end if;
 if p_qty<>qty and (coalesce(c.track_individually,false) or nullif(coalesce(c.serial_number,cl.serial_number),'') is not null) then raise exception 'Use the complete serialized cargo line';end if;
 base_qty:=coalesce(nullif(c.quantity,0),qty);
 weight_factor:=case when c.gross_weight_basis='PER_UNIT' or c.metadata->>'weight_basis'='EACH' then p_qty else p_qty/base_qty end;
 dims_factor:=case when coalesce(c.dimension_basis,'PER_UNIT')='PER_UNIT' then p_qty else p_qty/base_qty end;
 return jsonb_build_object('source_type',typ,'source_id',p_source,'source_line_id',p_line,'cargo_unit_id',coalesce(c.id,cl.cargo_unit_id,cl.requested_cargo_unit_id),'quantity',p_qty,'package_type',unit,'description',description,'commodity',c.description,'marks_numbers',coalesce(c.handling_unit_code,c.uin),'length',c.length_in,'width',c.width_in,'height',c.height_in,'dimension_unit','IN','gross_weight',c.weight_lb*weight_factor,'weight_unit','LB','volume_cbm',case when c.length_in>0 and c.width_in>0 and c.height_in>0 then c.length_in*c.width_in*c.height_in*0.000016387064*dims_factor end,'metadata',jsonb_strip_nulls(jsonb_build_object('source_reference',ref,'source_quantity',qty,'measurement_quantity',base_qty,'gross_weight_basis',c.gross_weight_basis,'dimension_basis',c.dimension_basis,'sku',coalesce(c.sku,cl.sku),'part_number',coalesce(c.part_number,cl.part_number),'lot',coalesce(c.lot_number,cl.lot_number),'serial',coalesce(c.serial_number,cl.serial_number),'source_package_type',c.package_type,'source_weight_lb',c.weight_lb,'source_length_in',c.length_in,'source_width_in',c.width_in,'source_height_in',c.height_in)));
end $$;
revoke all on function public.nodara_to_source_line(uuid,text,uuid,uuid,numeric) from public,anon;
grant execute on function public.nodara_to_source_line(uuid,text,uuid,uuid,numeric) to authenticated;

create or replace function public.nodara_link_transport_order_sources(p_transport_order_id uuid) returns integer
language plpgsql security invoker set search_path='' as $$
declare o uuid;n integer;
begin
 select organization_id into o from public.transport_orders where id=p_transport_order_id;
 if auth.uid() is null or o is null or not public.is_org_member(o) then raise exception 'Transport order unavailable';end if;
 update public.operational_links l set active=false,updated_at=now()
 where l.organization_id=o and l.target_type='TRANSPORT_ORDER' and l.target_id=p_transport_order_id and l.relationship='TRANSPORTS' and l.metadata->>'derived_from'='transport_order_cargo' and l.active
 and not exists(select 1 from public.transport_order_cargo c where c.organization_id=o and c.transport_order_id=p_transport_order_id and c.source_id=l.source_id and case when upper(c.source_type) in('CR','CARGO_RELEASE') then 'CARGO_RELEASE' when upper(c.source_type) in('WR','WAREHOUSE_RECEIPT') then 'WR' end=l.source_type);
 with src as (
 select case when upper(c.source_type) in('CR','CARGO_RELEASE') then 'CARGO_RELEASE' else 'WR' end source_type,c.source_id,
 sum(c.quantity) qty,case when count(distinct c.package_type)=1 then max(c.package_type) else 'MIXED' end uom
 from public.transport_order_cargo c where c.organization_id=o and c.transport_order_id=p_transport_order_id
 and ((upper(c.source_type) in('CR','CARGO_RELEASE') and exists(select 1 from public.cargo_releases r where r.id=c.source_id and r.organization_id=o))
 or (upper(c.source_type) in('WR','WAREHOUSE_RECEIPT') and exists(select 1 from public.warehouse_receipts w where w.id=c.source_id and w.organization_id=o)))
 group by 1,c.source_id
 )
 insert into public.operational_links(organization_id,source_type,source_id,target_type,target_id,relationship,metadata,active,updated_at)
 select o,source_type,source_id,'TRANSPORT_ORDER',p_transport_order_id,'TRANSPORTS',jsonb_build_object('quantity',case when uom='MIXED' then null else qty end,'uom',uom,'derived_from','transport_order_cargo'),true,now() from src
 on conflict(organization_id,source_type,source_id,target_type,target_id,relationship) do update set active=true,metadata=excluded.metadata,updated_at=now()
 where not public.operational_links.active or public.operational_links.metadata is distinct from excluded.metadata;
 get diagnostics n=row_count;return n;
end $$;
revoke all on function public.nodara_link_transport_order_sources(uuid) from public,anon;grant execute on function public.nodara_link_transport_order_sources(uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.nodara_to_save(p_org uuid, p_id uuid, p_expected_updated_at timestamp with time zone, p_header jsonb, p_cargo jsonb, p_references jsonb, p_override_reason text DEFAULT NULL::text)
 RETURNS transport_orders
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare t public.transport_orders;h public.transport_orders;x jsonb; l public.transport_order_cargo;oldline public.transport_order_cargo;ref public.transport_order_references;crl public.cargo_release_lines;cr public.cargo_releases; qualification jsonb; ids uuid[]:='{}';rids uuid[]:='{}'; seq integer:=0; total_qty numeric:=0;total_kg numeric:=0;known_weight boolean:=false; eid uuid; pair record;fresh boolean; same_source boolean; v_uom text; src jsonb;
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
  if l.source_type is not null then
   if same_source then
    l.cargo_unit_id:=oldline.cargo_unit_id;l.package_type:=oldline.package_type;l.description:=oldline.description;l.commodity:=oldline.commodity;l.marks_numbers:=oldline.marks_numbers;
    l.length:=oldline.length;l.width:=oldline.width;l.height:=oldline.height;l.dimension_unit:=oldline.dimension_unit;l.gross_weight:=oldline.gross_weight;l.weight_unit:=oldline.weight_unit;l.volume_cbm:=oldline.volume_cbm;l.metadata:=coalesce(oldline.metadata,'{}');
   else
    src:=public.nodara_to_source_line(p_org,l.source_type,l.source_id,l.source_line_id,l.quantity);
    l:=jsonb_populate_record(l,src);l.metadata:=coalesce(l.metadata,'{}')||coalesce(src->'metadata','{}');
   end if;
  else
   l.cargo_unit_id:=null;l.source_id:=null;l.source_line_id:=null;
   l.volume_cbm:=case when l.length>0 and l.width>0 and l.height>0 then l.length*l.width*l.height*l.quantity*case when l.dimension_unit='IN' then 0.000016387064 else 0.000001 end else null end;
  end if;
  insert into public.transport_order_cargo(id,organization_id,transport_order_id,line_no,quantity,package_type,description,commodity,marks_numbers,length,width,height,dimension_unit,gross_weight,weight_unit,volume_cbm,hazmat,stackable,metadata,source_type,source_id,source_line_id,cargo_unit_id)
  values(l.id,p_org,p_id,seq,l.quantity,l.package_type,l.description,l.commodity,l.marks_numbers,l.length,l.width,l.height,l.dimension_unit,l.gross_weight,l.weight_unit,l.volume_cbm,coalesce(l.hazmat,false),l.stackable,coalesce(oldline.metadata,'{}')||coalesce(l.metadata,'{}'),l.source_type,l.source_id,l.source_line_id,l.cargo_unit_id)
  on conflict(id) do update set line_no=excluded.line_no,quantity=excluded.quantity,package_type=excluded.package_type,description=excluded.description,commodity=excluded.commodity,marks_numbers=excluded.marks_numbers,length=excluded.length,width=excluded.width,height=excluded.height,dimension_unit=excluded.dimension_unit,gross_weight=excluded.gross_weight,weight_unit=excluded.weight_unit,volume_cbm=excluded.volume_cbm,hazmat=excluded.hazmat,stackable=excluded.stackable,metadata=excluded.metadata,source_type=excluded.source_type,source_id=excluded.source_id,source_line_id=excluded.source_line_id,cargo_unit_id=excluded.cargo_unit_id,updated_at=now()
  where public.transport_order_cargo.organization_id=p_org and public.transport_order_cargo.transport_order_id=p_id;
  if not found then raise exception 'Cargo line belongs to another order';end if;
  total_qty:=total_qty+l.quantity;if l.gross_weight is not null then total_kg:=total_kg+l.gross_weight*case when l.weight_unit='LB' then 0.45359237 else 1 end;known_weight:=true;end if;
 end loop;
 delete from public.transport_order_cargo where organization_id=p_org and transport_order_id=p_id and not(id=any(ids));
 if exists(select 1 from public.transport_order_cargo c where c.organization_id=p_org and c.transport_order_id=p_id and upper(c.source_type) in('CR','CARGO_RELEASE') and c.source_line_id is not null group by c.source_line_id having count(*)>1) then raise exception 'A release line is already linked; edit its quantity instead';end if;
 if exists(select 1 from public.transport_order_cargo c where c.organization_id=p_org and c.transport_order_id=p_id and c.source_type is not null group by c.source_type,c.source_id,c.source_line_id having count(*)>1) then raise exception 'A cargo source line is already in the plan. Edit its quantity instead.';end if;
 if exists(select 1 from public.transport_order_cargo a join public.transport_order_cargo b on a.transport_order_id=b.transport_order_id and a.organization_id=b.organization_id and a.id<>b.id and a.cargo_unit_id=b.cargo_unit_id where a.organization_id=p_org and a.transport_order_id=p_id and upper(a.source_type) in ('WR','WAREHOUSE_RECEIPT') and b.source_type is not null) then raise exception 'The same physical cargo is planned through more than one source. Keep either its receipt or release line.';end if;
 if exists(with recursive ancestors as (
  select c.id plan_id,u.parent_id node,array[u.id] path from public.transport_order_cargo c join public.cargo_units u on u.id=c.cargo_unit_id and u.organization_id=p_org where c.organization_id=p_org and c.transport_order_id=p_id and c.source_type is not null and u.parent_id is not null
  union all select a.plan_id,u.parent_id,a.path||u.id from ancestors a join public.cargo_units u on u.id=a.node and u.organization_id=p_org where u.parent_id is not null and not u.id=any(a.path) and cardinality(a.path)<32
 ) select 1 from ancestors a join public.transport_order_cargo p on p.organization_id=p_org and p.transport_order_id=p_id and p.cargo_unit_id=a.node and p.source_type is not null and p.id<>a.plan_id) then raise exception 'A handling unit and its contents are both planned. Remove one level to avoid double counting.';end if;
 for x in select value from jsonb_array_elements(p_references) loop
  ref:=jsonb_populate_record(null::public.transport_order_references,x);ref.id:=coalesce(ref.id,gen_random_uuid());if ref.id=any(rids) or nullif(trim(ref.reference_value),'') is null then raise exception 'Invalid or duplicate reference';end if;rids:=array_append(rids,ref.id);
  insert into public.transport_order_references(id,organization_id,transport_order_id,reference_type,reference_value,label,is_primary,metadata)
  values(ref.id,p_org,p_id,coalesce(nullif(trim(ref.reference_type),''),'OTHER'),trim(ref.reference_value),ref.label,coalesce(ref.is_primary,false),coalesce(ref.metadata,'{}'))
  on conflict(id) do update set reference_type=excluded.reference_type,reference_value=excluded.reference_value,label=excluded.label,is_primary=excluded.is_primary,metadata=excluded.metadata,updated_at=now() where public.transport_order_references.organization_id=p_org and public.transport_order_references.transport_order_id=p_id;
  if not found then raise exception 'Reference belongs to another order';end if;
 end loop;
 delete from public.transport_order_references where organization_id=p_org and transport_order_id=p_id and not(id=any(rids));
 -- Legacy header-only records retain declared quantities until detailed lines replace them.
 update public.transport_orders set pieces=case when seq>0 then total_qty when not fresh and exists(select 1 from public.transport_order_cargo where organization_id=p_org and transport_order_id=p_id) then null else h.pieces end,weight=case when seq>0 then case when known_weight then total_kg end else h.weight end,weight_unit=case when seq>0 then 'KG' else coalesce(h.weight_unit,'KG') end,updated_at=now() where id=p_id and organization_id=p_org returning * into t;
 perform public.nodara_link_transport_order_sources(p_id);
 return t;
end $function$
;
revoke all on function public.nodara_to_save(uuid,uuid,timestamptz,jsonb,jsonb,jsonb,text) from public,anon;
grant execute on function public.nodara_to_save(uuid,uuid,timestamptz,jsonb,jsonb,jsonb,text) to authenticated;
