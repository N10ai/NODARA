create or replace function public.nodara_linkable_cargo_browser(
 p_type text,p_id uuid,p_group_by text default 'receipt',p_group text default null,p_query text default null,p_customer text default null,
 p_wr text default null,p_part text default null,p_shipper text default null,p_consignee text default null,p_location text default null,p_lot text default null,p_reference text default null,
 p_offset integer default 0,p_limit integer default 25
) returns jsonb language sql stable security invoker set search_path='' as $$
with authorized as materialized (
 select s.organization_id org from public.shipments s where auth.uid() is not null and upper(p_type)='SHIPMENT' and s.id=p_id
 union all select t.organization_id from public.transport_orders t where auth.uid() is not null and upper(p_type)='TRANSPORT_ORDER' and t.id=p_id
 union all select c.organization_id from public.consolidations c where auth.uid() is not null and upper(p_type)='CONSOLIDATION' and c.id=p_id
 union all select c.organization_id from public.consolidation_containers c where auth.uid() is not null and upper(p_type)='CONTAINER' and c.id=p_id
), org as (
 select org from authorized where public.is_org_member(org)
), base as materialized (
 select c.id cargo_id,c.parent_cargo_id,c.cargo_code,c.description,c.package_type,c.quantity,c.uom,c.status,c.source_type,c.source_id,
 coalesce(nullif(u.part_number,''),nullif(c.metadata->>'part_number','')) part_number,
 coalesce(nullif(u.sku,''),nullif(c.metadata->>'sku','')) sku,
 coalesce(u.lot_number,c.metadata->>'lot_number') lot_number,coalesce(u.serial_number,c.metadata->>'serial_number') serial_number,
 coalesce(u.uin,c.metadata->>'uin') uin,u.handling_unit_code leaf_handling,
 w.id receipt_id,w.receipt_number,coalesce(e.name,'') owner_name,coalesce(c.owner_entity_id,j.customer_id) owner_id,
 l.id location_id,l.code location_code,l.facility,
 party.shipper,party.consignee,refs.reference_text,
 exists(select 1 from public.cargo_objects ch where ch.organization_id=c.organization_id and ch.parent_cargo_id=c.id and upper(ch.status) not in ('DELETED','CANCELLED','VOID')) has_children,
 exists(select 1 from public.cargo_assignments a where a.organization_id=c.organization_id and a.transaction_type=upper(p_type) and a.transaction_id=p_id and a.cargo_object_id=c.id and a.status not in ('REMOVED','CANCELLED')) already_loaded,
 c.created_at
 from org join public.cargo_objects c on c.organization_id=org.org
 left join public.cargo_units u on u.cargo_object_id=c.id and u.organization_id=c.organization_id
 left join public.warehouse_receipts w on w.id=c.source_id and c.source_type='WAREHOUSE_RECEIPT' and w.organization_id=c.organization_id
 left join public.jobs j on j.id=w.job_id and j.organization_id=c.organization_id
 left join public.entities e on e.id=coalesce(c.owner_entity_id,j.customer_id) and e.organization_id=c.organization_id
 left join public.cargo_objects par on par.id=c.parent_cargo_id and par.organization_id=c.organization_id
 left join public.warehouse_locations l on l.id=coalesce(u.warehouse_location_id,u.current_location_id,c.warehouse_location_id,par.warehouse_location_id) and l.organization_id=c.organization_id
 left join lateral(select string_agg(distinct coalesce(ep.name,wp.display_name),', ') filter(where lower(wp.role)='shipper') shipper,string_agg(distinct coalesce(ep.name,wp.display_name),', ') filter(where lower(wp.role)='consignee') consignee from public.warehouse_receipt_parties wp left join public.entities ep on ep.id=wp.entity_id and ep.organization_id=wp.organization_id where wp.organization_id=c.organization_id and wp.warehouse_receipt_id=w.id) party on true
 left join lateral(select concat_ws(' ',j.reference,(select string_agg(tr.reference_value,' ') from public.transaction_references tr where tr.organization_id=c.organization_id and tr.transaction_id in (w.id,j.id))) reference_text) refs on true
 where c.source_type<>'TRANSACTION' and upper(c.status) not in ('RELEASED','SHIPPED','DELETED','CANCELLED','VOID') and c.quantity>0
), keyed as (
 select b.*,case p_group_by when 'inventory' then 'product:'||coalesce(nullif(lower(trim(coalesce(part_number,sku,''))),''),cargo_id::text)||':'||upper(coalesce(uom,'EA')) when 'location' then 'location:'||coalesce(location_id::text,'unassigned') else coalesce(receipt_id::text,'other:'||source_type) end group_key,
 case p_group_by when 'inventory' then coalesce(part_number,sku,description,cargo_code,'Cargo') when 'location' then coalesce(location_code,'Unassigned location') else coalesce(receipt_number,'Other cargo') end group_title
 from base b
 where not already_loaded and (case when p_group_by='inventory' then not has_children else parent_cargo_id is null end)
 and (nullif(trim(p_query),'') is null or strpos(lower(concat_ws(' ',cargo_code,description,part_number,sku,owner_name,receipt_number,location_code,shipper,consignee,lot_number,serial_number,reference_text)),lower(left(trim(p_query),200)))>0)
 and (nullif(trim(p_customer),'') is null or strpos(lower(owner_name),lower(left(trim(p_customer),200)))>0)
 and (nullif(trim(p_wr),'') is null or strpos(lower(coalesce(receipt_number,'')),lower(left(trim(p_wr),200)))>0)
 and (nullif(trim(p_part),'') is null or strpos(lower(concat_ws(' ',part_number,sku)),lower(left(trim(p_part),200)))>0)
 and (nullif(trim(p_shipper),'') is null or strpos(lower(coalesce(shipper,'')),lower(left(trim(p_shipper),200)))>0)
 and (nullif(trim(p_consignee),'') is null or strpos(lower(coalesce(consignee,'')),lower(left(trim(p_consignee),200)))>0)
 and (nullif(trim(p_location),'') is null or strpos(lower(concat_ws(' ',location_code,facility)),lower(left(trim(p_location),200)))>0)
 and (nullif(trim(p_lot),'') is null or strpos(lower(concat_ws(' ',lot_number,serial_number,uin)),lower(left(trim(p_lot),200)))>0)
 and (nullif(trim(p_reference),'') is null or strpos(lower(coalesce(reference_text,'')),lower(left(trim(p_reference),200)))>0)
), f as materialized(select * from keyed where p_group is null or group_key=p_group),
 groups as (select group_key,min(group_title) group_title,count(*) line_count,count(distinct receipt_id) receipt_count,case when count(distinct owner_id)>1 then 'Multiple customers' else min(owner_name) end owner_name from f group by group_key),
 gp as (select * from groups order by group_title,group_key offset greatest(0,coalesce(p_offset,0)) limit least(100,greatest(1,coalesce(p_limit,25)))),
 lp as (select * from f where p_group is not null order by created_at,cargo_id offset greatest(0,coalesce(p_offset,0)) limit least(100,greatest(1,coalesce(p_limit,25))))
 select jsonb_build_object('groups',case when p_group is null then coalesce((select jsonb_agg(to_jsonb(gp) order by group_title,group_key) from gp),'[]') else '[]' end,'rows',coalesce((select jsonb_agg(to_jsonb(lp) order by created_at,cargo_id) from lp),'[]'),'total',case when p_group is null then (select count(*) from groups) else (select count(*) from f) end)
$$;
revoke all on function public.nodara_linkable_cargo_browser(text,uuid,text,text,text,text,text,text,text,text,text,text,text,integer,integer) from public,anon;
grant execute on function public.nodara_linkable_cargo_browser(text,uuid,text,text,text,text,text,text,text,text,text,text,text,integer,integer) to authenticated;

-- Prevent parent + contents from being selected simultaneously on a draft linked transaction.
create or replace function public.nodara_assign_linkable_cargo(p_type text,p_id uuid,p_ids uuid[]) returns integer
language plpgsql security definer set search_path='' as $$
declare o uuid;t text:=upper(p_type);bad boolean;
begin
 if auth.uid() is null or t not in ('SHIPMENT','TRANSPORT_ORDER','CONSOLIDATION','CONTAINER') then raise exception 'Unsupported cargo transaction'; end if;
 o:=public.nodara_transaction_org(t,p_id);if not public.is_org_member(o) then raise exception 'Workspace access denied';end if;
 if coalesce(cardinality(p_ids),0) not between 1 and 500 then raise exception 'Select 1–500 cargo objects';end if;
 perform pg_advisory_xact_lock(hashtextextended(t||':'||p_id::text,0));
 if exists(select 1 from unnest(p_ids) x left join public.cargo_objects c on c.id=x and c.organization_id=o where c.id is null or c.source_type='TRANSACTION' or upper(c.status) in ('RELEASED','SHIPPED','DELETED','CANCELLED','VOID') or c.quantity<=0) then raise exception 'One or more cargo objects are no longer linkable';end if;
 with recursive chosen as (select distinct unnest(p_ids) id union select cargo_object_id from public.cargo_assignments where organization_id=o and transaction_type=t and transaction_id=p_id and status not in ('REMOVED','CANCELLED')),
 chain as (select c.id as child,c.parent_cargo_id as ancestor,array[c.id] path from chosen j join public.cargo_objects c on c.id=j.id and c.organization_id=o where c.parent_cargo_id is not null union all select a.child,c.parent_cargo_id,a.path||c.id from chain a join public.cargo_objects c on c.id=a.ancestor and c.organization_id=o where c.parent_cargo_id is not null and not c.id=any(a.path) and cardinality(a.path)<32)
 select exists(select 1 from chain a join chosen j on j.id=a.ancestor where a.child=any(p_ids) or a.ancestor=any(p_ids)) into bad;
 if bad then raise exception 'A selected handling unit already contains selected or loaded cargo. Choose the parent or its contents, not both.';end if;
 return public.assign_cargo_atomic(t,p_id,p_ids);
end $$;
revoke all on function public.nodara_assign_linkable_cargo(text,uuid,uuid[]) from public,anon;
grant execute on function public.nodara_assign_linkable_cargo(text,uuid,uuid[]) to authenticated;

create or replace function public.nodara_unassign_linkable_cargo(p_type text,p_id uuid,p_ids uuid[]) returns integer
language plpgsql security definer set search_path='' as $$
declare o uuid;t text:=upper(p_type);a uuid;n integer:=0;
begin
 if auth.uid() is null or t not in ('SHIPMENT','TRANSPORT_ORDER','CONSOLIDATION','CONTAINER') then raise exception 'Unsupported cargo transaction';end if;
 o:=public.nodara_transaction_org(t,p_id);if not public.is_org_member(o) then raise exception 'Workspace access denied';end if;
 if coalesce(cardinality(p_ids),0) not between 1 and 500 then raise exception 'Select 1–500 cargo objects';end if;
 perform pg_advisory_xact_lock(hashtextextended(t||':'||p_id::text,0));
 for a in select distinct unnest(p_ids) order by 1 loop
  if not exists(select 1 from public.cargo_assignments where id=a and organization_id=o and transaction_type=t and transaction_id=p_id and status not in ('REMOVED','CANCELLED')) then raise exception 'Cargo assignment no longer belongs to this transaction';end if;
  perform public.remove_cargo_assignment_atomic(a);n:=n+1;
 end loop;return n;
end $$;
revoke all on function public.nodara_unassign_linkable_cargo(text,uuid,uuid[]) from public,anon;
grant execute on function public.nodara_unassign_linkable_cargo(text,uuid,uuid[]) to authenticated;
