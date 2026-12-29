CREATE OR REPLACE FUNCTION public.nodara_cr_cargo_browser(p_id uuid, p_customer uuid DEFAULT NULL::uuid, p_query text DEFAULT NULL::text, p_wr text DEFAULT NULL::text, p_part text DEFAULT NULL::text, p_view text DEFAULT 'all'::text, p_regime text DEFAULT 'all'::text, p_strategy text DEFAULT 'FIFO'::text, p_group text DEFAULT NULL::text, p_product text DEFAULT NULL::text, p_offset integer DEFAULT 0, p_limit integer DEFAULT 25, p_group_by text DEFAULT 'receipt', p_shipper text DEFAULT NULL, p_consignee text DEFAULT NULL, p_location text DEFAULT NULL, p_lot text DEFAULT NULL, p_reference text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
with r as materialized (
 select id,organization_id,customer_id from public.cargo_releases where id=p_id and auth.uid() is not null and public.is_org_member(organization_id)
), base as materialized (
 select p.*,c.handling_unit_code leaf_handling,c.parent_id,c.weight_lb,c.length_in,c.width_in,c.height_in,c.gross_weight_basis,c.dimension_basis,c.metadata,
 case coalesce(p_group_by,'receipt') when 'inventory' then 'product:'||coalesce(p.inventory_item_id::text,case when nullif(trim(coalesce(p.part_number,p.sku,'')),'') is not null then lower(trim(coalesce(p.part_number,p.sku))) else p.cargo_id::text end)||':'||upper(p.uom) when 'location' then 'location:'||coalesce(p.location_id::text,'unassigned') else coalesce(p.receipt_id::text,'unlinked:'||p.root_id::text) end group_key,
 party.shipper,party.consignee,refs.reference_text,
 coalesce(p.inventory_item_id::text,case when nullif(trim(coalesce(p.part_number,p.sku,'')),'') is not null then lower(trim(coalesce(p.part_number,p.sku))) else p.cargo_id::text end)||':'||upper(p.uom) product_key,
 case when p.regulatory_state='FTZ_POSTED' and p.stock_state='REGULATORY' then greatest(0,least(p.quantity,coalesce(p.ftz_posted_quantity,0))-p.reserved)
 when p.regulatory_state='GENERAL' then p.available else 0 end posted_available,
 case when p.regulatory_state='GENERAL' and p.receipt_status='receiving' and p.location_id is not null and p.stock_state in ('RECEIVING','REVIEW') then public.nodara_located_stock_ready(r.organization_id,p.cargo_id) else false end located_ready
 from r cross join lateral public.nodara_inventory_positions(r.organization_id,p_customer,null,null,null) p
 join public.cargo_units c on c.id=p.cargo_id and c.organization_id=r.organization_id
 left join lateral (
 select string_agg(distinct coalesce(nullif(e.name,''),nullif(wp.display_name,'')),', ') filter (where lower(wp.role)='shipper') shipper,
 string_agg(distinct coalesce(nullif(e.name,''),nullif(wp.display_name,'')),', ') filter (where lower(wp.role)='consignee') consignee
 from public.warehouse_receipt_parties wp left join public.entities e on e.id=wp.entity_id and e.organization_id=wp.organization_id
 where wp.warehouse_receipt_id=p.receipt_id and wp.organization_id=r.organization_id
 ) party on true
 left join lateral (
 select concat_ws(' ',j.reference,c.metadata#>>'{wr_details,commercial,po}',c.metadata#>>'{wr_details,commercial,so}',c.metadata#>>'{wr_details,commercial,invoice}',(select concat_ws(' ',w.compliance_details#>>'{commercial,po}',w.compliance_details#>>'{commercial,so}',w.compliance_details#>>'{commercial,invoice}') from public.warehouse_receipts w where w.id=p.receipt_id and w.organization_id=r.organization_id),(select string_agg(tr.reference_value,' ') from public.transaction_references tr where tr.organization_id=r.organization_id and tr.transaction_id in (p.receipt_id,c.job_id))) reference_text
 from public.jobs j where j.id=c.job_id and j.organization_id=r.organization_id
 ) refs on true
 where (coalesce(p_regime,'all')='all' or (p_regime='general' and p.regulatory_state='GENERAL') or (p_regime='regulated' and p.regulatory_state<>'GENERAL'))
 and (nullif(btrim(p_query),'') is null or strpos(lower(concat_ws(' ',p.owner_name,p.receipt_number,p.sku,p.part_number,p.description,p.lot_number,p.serial_number,p.uin,p.handling_unit,c.handling_unit_code,p.location_code,p.admission_reference,p.ftz_identity,p.inbond,p.bond_entry,party.shipper,party.consignee,refs.reference_text)),lower(left(btrim(p_query),200)))>0)
 and (nullif(btrim(p_wr),'') is null or strpos(lower(coalesce(p.receipt_number,'')),lower(left(btrim(p_wr),200)))>0)
 and (nullif(btrim(p_part),'') is null or strpos(lower(concat_ws(' ',p.part_number,p.sku)),lower(left(btrim(p_part),200)))>0)
 and (nullif(btrim(p_shipper),'') is null or strpos(lower(coalesce(party.shipper,'')),lower(left(btrim(p_shipper),200)))>0)
 and (nullif(btrim(p_consignee),'') is null or strpos(lower(coalesce(party.consignee,'')),lower(left(btrim(p_consignee),200)))>0)
 and (nullif(btrim(p_location),'') is null or strpos(lower(concat_ws(' ',p.location_code,p.facility)),lower(left(btrim(p_location),200)))>0)
 and (nullif(btrim(p_lot),'') is null or strpos(lower(concat_ws(' ',p.lot_number,p.serial_number,p.uin)),lower(left(btrim(p_lot),200)))>0)
 and (nullif(btrim(p_reference),'') is null or strpos(lower(coalesce(refs.reference_text,'')),lower(left(btrim(p_reference),200)))>0)
 and (p_group is null or (case coalesce(p_group_by,'receipt') when 'inventory' then 'product:'||coalesce(p.inventory_item_id::text,case when nullif(trim(coalesce(p.part_number,p.sku,'')),'') is not null then lower(trim(coalesce(p.part_number,p.sku))) else p.cargo_id::text end)||':'||upper(p.uom) when 'location' then 'location:'||coalesce(p.location_id::text,'unassigned') else coalesce(p.receipt_id::text,'unlinked:'||p.root_id::text) end)=p_group)
), positions as materialized (
 select b.*,case when located_ready then greatest(0,quantity-reserved) else posted_available end allocatable from base b
), filtered as materialized (
 select * from positions where (p_product is null or product_key=p_product) and case coalesce(p_view,'all') when 'eligible' then allocatable>0 when 'review' then allocatable<=0 else true end
), unit_groups as (
 select group_key,uom,sum(quantity) qty,sum(allocatable) available from filtered group by group_key,uom
), unit_roll as (
 select group_key,jsonb_agg(jsonb_build_object('uom',uom,'quantity',qty,'available',available) order by uom) units from unit_groups group by group_key
), summaries as (
 select f.group_key,
 case when count(distinct f.receipt_id)=1 then (array_agg(distinct f.receipt_id) filter(where f.receipt_id is not null))[1] end receipt_id,
 case when count(distinct f.receipt_id)=1 then min(f.receipt_number) end receipt_number,
 case when count(distinct f.owner_id)=1 and count(f.owner_id)=count(*) then (array_agg(distinct f.owner_id))[1] end owner_id,
 case when count(distinct f.owner_id)>1 then 'Multiple customers' else min(f.owner_name) end owner_name,
 case when p_group_by='inventory' then coalesce(min(nullif(f.part_number,'')),min(nullif(f.sku,'')),min(nullif(f.description,'')),'Unidentified cargo')
 when p_group_by='location' then coalesce(min(f.location_code),'Unassigned location') else coalesce(min(f.receipt_number),'Unlinked cargo') end group_title,
 min(f.description) description,count(distinct f.receipt_id) receipt_count,
 min(f.received_at) received_at,min(f.expires_on) expires_on,count(*) line_count,
 count(*) filter(where f.allocatable>0) eligible_count,count(*) filter(where f.allocatable<=0) review_count,count(distinct f.root_id) handling_units,
 count(*) filter(where f.located_ready) located_count, min(f.location_code) first_location,count(distinct f.location_id) locations,ur.units
 from filtered f join unit_roll ur on ur.group_key=f.group_key
 group by f.group_key,ur.units
), group_page as (
 select * from summaries order by (eligible_count>0) desc,case when upper(p_strategy)='FEFO' then expires_on end nulls last,received_at nulls last,group_key
 offset greatest(coalesce(p_offset,0),0) limit least(100,greatest(coalesce(p_limit,25),1))
), line_page as (
 select * from filtered where p_group is not null
 order by (allocatable>0) desc,case when upper(p_strategy)='FEFO' then expires_on end nulls last,received_at nulls last,cargo_id
 offset greatest(coalesce(p_offset,0),0) limit least(100,greatest(coalesce(p_limit,25),1))
)
select jsonb_build_object(
 'groups',case when p_group is null then coalesce((select jsonb_agg(to_jsonb(g) order by (g.eligible_count>0) desc,case when upper(p_strategy)='FEFO' then g.expires_on end nulls last,g.received_at nulls last,g.group_key) from group_page g),'[]') else '[]'::jsonb end,
 'rows',coalesce((select jsonb_agg(to_jsonb(f) order by (f.allocatable>0) desc,case when upper(p_strategy)='FEFO' then f.expires_on end nulls last,f.received_at nulls last,f.cargo_id) from line_page f),'[]'),
 'total',case when p_group is null then (select count(*) from summaries) else (select count(*) from filtered) end,
 'counts',jsonb_build_object('all',(select count(*) from positions),'eligible',(select count(*) from positions where allocatable>0),'review',(select count(*) from positions where allocatable<=0),'located',(select count(*) from positions where located_ready)),
 'customer_id',(select customer_id from r)
)
$function$;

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
 left join lateral(select concat_ws(' ',j.reference,u.metadata#>>'{wr_details,commercial,po}',u.metadata#>>'{wr_details,commercial,so}',u.metadata#>>'{wr_details,commercial,invoice}',c.metadata#>>'{wr_details,commercial,po}',c.metadata#>>'{wr_details,commercial,so}',c.metadata#>>'{wr_details,commercial,invoice}',w.compliance_details#>>'{commercial,po}',w.compliance_details#>>'{commercial,so}',w.compliance_details#>>'{commercial,invoice}',(select string_agg(tr.reference_value,' ') from public.transaction_references tr where tr.organization_id=c.organization_id and tr.transaction_id in (w.id,j.id))) reference_text) refs on true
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
