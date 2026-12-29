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
 select concat_ws(' ',j.reference,(select string_agg(tr.reference_value,' ') from public.transaction_references tr where tr.organization_id=r.organization_id and tr.transaction_id in (p.receipt_id,c.job_id))) reference_text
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
revoke all on function public.nodara_cr_cargo_browser(uuid,uuid,text,text,text,text,text,text,text,text,integer,integer,text,text,text,text,text,text) from public,anon;
grant execute on function public.nodara_cr_cargo_browser(uuid,uuid,text,text,text,text,text,text,text,text,integer,integer,text,text,text,text,text,text) to authenticated;

-- Unload whole or partial quantities atomically. Keep the original inventory owner and current physical location.
create or replace function public.nodara_cr_unload_quantities(p_id uuid,p_lines jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases; l public.cargo_release_lines; x jsonb; q numeric; n integer:=0; approved boolean;
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 r:=public.nodara_cr_lock_open(p_id);
 perform public.nodara_cr_assert_preparation(p_id);
 if jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 500 then raise exception 'Select 1 to 500 allocations'; end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j(item) group by j.item->>'line_id' having count(*)>1) then raise exception 'Duplicate allocations'; end if;
 for x in select value from jsonb_array_elements(p_lines) order by value->>'line_id' loop
  select * into l from public.cargo_release_lines where id=(x->>'line_id')::uuid and cargo_release_id=r.id and organization_id=r.organization_id for update;
  if not found then raise exception 'Line not found in this release'; end if;
  if coalesce(l.picked_quantity,0)<>0 or l.staged_at is not null then raise exception 'Picked or staged cargo must be reversed before unloading'; end if;
  q:=(x->>'quantity')::numeric;
  if q is null or q<=0 or q>l.requested_quantity or q::text in('NaN','Infinity','-Infinity') then raise exception 'Unload quantity must be positive and no greater than allocated'; end if;
  if q=l.requested_quantity then perform public.remove_cargo_release_line_allocation(l.id);
  else
   if exists(select 1 from public.cargo_units u where u.id=l.cargo_unit_id and (u.track_individually or nullif(u.serial_number,'') is not null)) then raise exception 'Unload serialized cargo as a whole line'; end if;
   select exists(select 1 from public.cr_customer_overrides ov where ov.cargo_release_id=r.id and ov.cargo_unit_id=l.cargo_unit_id and ov.release_customer_id=r.customer_id) into approved;
   perform public.nodara_cr_allocate_batch(r.id,jsonb_build_array(jsonb_build_object('cargo_unit_id',l.cargo_unit_id,'quantity',l.requested_quantity-q,'mode','set','acknowledge_customer_mismatch',approved)));
  end if;
  n:=n+1;
 end loop;
 perform public.nodara_cr_event(r.id,'ALLOCATION','Cargo unloaded before physical release',jsonb_build_object('lines',p_lines));
 return jsonb_build_object('unloaded',n);
end $$;
revoke all on function public.nodara_cr_unload_quantities(uuid,jsonb) from public,anon;
grant execute on function public.nodara_cr_unload_quantities(uuid,jsonb) to authenticated;
