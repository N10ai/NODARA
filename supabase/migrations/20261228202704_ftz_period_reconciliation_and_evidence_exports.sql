-- Dated reconciliation by inventory identity, physical stock line, zone status and UOM.
-- Fiscal/zone period is explicit; timestamps use the operator-selected timezone.
create or replace function public.nodara_ftz_annual_reconciliation(p_organization_id uuid,p_start date,p_end date,p_timezone text default 'America/New_York',p_zone_site text default null,p_query text default null,p_offset int default 0,p_limit int default 100,p_cutoff timestamptz default null)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare t0 timestamptz;t1 timestamptz;cut timestamptz:=least(coalesce(p_cutoff,now()),now());result jsonb;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if p_start is null or p_end is null or p_end<p_start or p_end-p_start>3660 or not exists(select 1 from pg_timezone_names where name=p_timezone) then raise exception 'Choose a valid report period and timezone';end if;
 t0:=p_start::timestamp at time zone p_timezone;t1:=(p_end+1)::timestamp at time zone p_timezone;
 with le as materialized (
  select l.* from public.ftz_inventory_ledger l where l.organization_id=p_organization_id and l.occurred_at<t1 and l.created_at<=cut
 ),qty as (
  select admission_id,inventory_identity_id,cargo_object_id,upper(trim(uom)) uom,
   coalesce(sum(quantity_delta) filter(where occurred_at<t0),0) opening,
   coalesce(sum(quantity_delta) filter(where occurred_at>=t0 and event_type='ADMISSION_POST'),0) receipts,
   -coalesce(sum(quantity_delta) filter(where occurred_at>=t0 and event_type='WITHDRAWAL_POST'),0) removals,
   coalesce(sum(quantity_delta) filter(where occurred_at>=t0 and event_type like 'ADJUST%' and quantity_delta>0),0) adjustment_plus,
   -coalesce(sum(quantity_delta) filter(where occurred_at>=t0 and event_type like 'ADJUST%' and quantity_delta<0),0) adjustment_minus,
   coalesce(sum(quantity_delta) filter(where occurred_at>=t0 and event_type not in ('ADMISSION_POST','WITHDRAWAL_POST') and event_type not like 'ADJUST%'),0) other_delta,
   count(*) filter(where occurred_at>=t0 and event_type not in ('ADMISSION_POST','WITHDRAWAL_POST') and event_type not like 'ADJUST%') other_events,
   sum(quantity_delta) closing,count(*) filter(where occurred_at>=t0) period_events
  from le group by admission_id,inventory_identity_id,cargo_object_id,upper(trim(uom))
  having coalesce(sum(quantity_delta) filter(where occurred_at<t0),0)<>0 or count(*) filter(where occurred_at>=t0)>0
 ), enriched as materialized (
  select q.*,i.identity_number,i.identity_type,a.admission_number,
    coalesce(s.c->>'cbp_reference',a.cbp_admission_number) cbp_reference,
    coalesce(s.c->>'zone_status',a.requested_ftz_status) zone_status,coalesce(s.c->>'zone_site',a.metadata#>>'{authorization,zone_site}') zone_site,
    coalesce(s.c->>'description',c.description) description,coalesce(s.c->>'part_number',cu.part_number,cu.sku) part_number,
    coalesce(s.c->>'lot_number',cu.lot_number) lot_number,s.c->>'hts' hts,s.c->>'origin' origin,s.c->>'manufacturer_id' manufacturer_id,
    s.c->>'receipt_number' receipt_number,coalesce(s.c->>'customer_id',a.customer_entity_id::text) customer_id,e.name customer,
    s.c->>'currency' currency,s.c->>'value_reference' value_reference,
    case when coalesce(s.c->>'unit_value','')~'^[0-9]+(\.[0-9]+)?$' and coalesce(s.c->>'currency','')~'^[A-Z]{3}$' then (s.c->>'unit_value')::numeric else null end unit_value,
    s.c is not null snapshot_present,
    case when p_end=(now() at time zone p_timezone)::date and cut>=now()-interval '1 minute' then coalesce(cu.quantity,c.quantity) end current_physical,
    coalesce(wl.code,cu.warehouse_location_id::text) current_location
  from qty q join public.ftz_inventory_identities i on i.id=q.inventory_identity_id and i.organization_id=p_organization_id
  join public.ftz_admissions a on a.id=q.admission_id and a.organization_id=p_organization_id
  left join public.cargo_objects c on c.id=q.cargo_object_id and c.organization_id=p_organization_id
  left join lateral(select cu.* from public.cargo_units cu where cu.organization_id=p_organization_id and cu.cargo_object_id=q.cargo_object_id order by cu.id limit 1) cu on true
  left join public.entities e on e.id=coalesce(c.owner_entity_id,a.customer_entity_id) and e.organization_id=p_organization_id
  left join public.warehouse_locations wl on wl.id=coalesce(cu.warehouse_location_id,c.warehouse_location_id) and wl.organization_id=p_organization_id
  left join lateral(select l.metadata->'control' c from le l where l.admission_id=q.admission_id and l.inventory_identity_id=q.inventory_identity_id and l.cargo_object_id=q.cargo_object_id and l.event_type='ADMISSION_POST' order by l.occurred_at,l.id limit 1) s on true
 ),filtered as materialized (
  select e.*,case when current_physical is not null then current_physical-closing end physical_variance,
    case when not snapshot_present or zone_status is null or zone_site is null or (unit_value is null and nullif(value_reference,'') is null) or other_events>0 or closing<0 or (current_physical is not null and current_physical<>closing) then true else false end needs_review
  from enriched e where (p_zone_site is null or p_zone_site='' or e.zone_site=p_zone_site)
   and (nullif(btrim(p_query),'') is null or strpos(lower(concat_ws(' ',identity_number,admission_number,cbp_reference,part_number,description,lot_number,receipt_number,customer,zone_status,zone_site,hts)),lower(left(btrim(p_query),200)))>0)
 ),page as (select * from filtered order by zone_site nulls last,identity_number,cargo_object_id,uom offset greatest(0,coalesce(p_offset,0)) limit least(250,greatest(1,coalesce(p_limit,100)))),
 units as (select uom,sum(opening) opening,sum(receipts) receipts,sum(removals) removals,sum(adjustment_plus) adjustment_plus,sum(adjustment_minus) adjustment_minus,sum(other_delta) other_delta,sum(closing) closing from filtered group by uom),
 values_by_currency as (select currency,zone_status,sum(receipts*unit_value) receipt_value,sum(removals*unit_value) removal_value,sum(closing*unit_value) closing_value from filtered where unit_value is not null group by currency,zone_status)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(p) order by zone_site nulls last,identity_number,cargo_object_id,uom) from page p),'[]'),'total',(select count(*) from filtered),'review_count',(select count(*) from filtered where needs_review),'external_value_count',(select count(*) from filtered where unit_value is null and nullif(value_reference,'') is not null),'units',coalesce((select jsonb_agg(to_jsonb(u) order by uom) from units u),'[]'),'values',coalesce((select jsonb_agg(to_jsonb(v) order by currency,zone_status) from values_by_currency v),'[]'),'cutoff',cut,'period_start',p_start,'period_end',p_end,'timezone',p_timezone) into result;
 return result;
end $$;
revoke all on function public.nodara_ftz_annual_reconciliation(uuid,date,date,text,text,text,int,int,timestamptz) from public,anon;
grant execute on function public.nodara_ftz_annual_reconciliation(uuid,date,date,text,text,text,int,int,timestamptz) to authenticated;

-- Supporting transaction export: includes source reference, effective and recording timestamps.
create or replace function public.nodara_ftz_ledger_page(p_organization_id uuid,p_start date default null,p_end date default null,p_timezone text default 'America/New_York',p_admission_id uuid default null,p_zone_site text default null,p_offset int default 0,p_limit int default 100,p_cutoff timestamptz default null)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare result jsonb;cut timestamptz:=least(coalesce(p_cutoff,now()),now());
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if not exists(select 1 from pg_timezone_names where name=p_timezone) or (p_start is not null and p_end is not null and p_end<p_start) then raise exception 'Invalid report timezone or dates';end if;
 with filtered as materialized (
 select l.id,l.admission_id,a.admission_number,l.inventory_identity_id,i.identity_number,l.cargo_object_id,l.event_type,l.quantity_delta,upper(trim(l.uom)) uom,l.reference_type,l.reference_number,l.reference_id,l.reason,l.occurred_at,l.created_at,l.created_by,
 coalesce(l.metadata#>>'{control,zone_status}',a.requested_ftz_status) zone_status,coalesce(l.metadata#>>'{control,zone_site}',a.metadata#>>'{authorization,zone_site}') zone_site,
 coalesce(l.metadata#>>'{control,description}',c.description) description,l.metadata#>>'{control,part_number}' part_number,l.metadata#>>'{control,lot_number}' lot_number,l.metadata#>>'{control,receipt_number}' receipt_number,l.metadata#>>'{control,hts}' hts,l.metadata#>>'{control,origin}' origin,l.metadata#>>'{control,manufacturer_id}' manufacturer_id,l.metadata#>>'{control,unit_value}' unit_value,l.metadata#>>'{control,currency}' currency,l.metadata#>>'{control,value_reference}' value_reference,l.metadata#>>'{control,cbp_reference}' cbp_reference,
 l.metadata->>'regulatory_reference' withdrawal_reference,l.metadata->>'disposition_type' disposition_type,l.metadata->>'destination' destination,l.metadata#>'{control,source_lines}' source_lines
 from public.ftz_inventory_ledger l join public.ftz_admissions a on a.id=l.admission_id and a.organization_id=p_organization_id join public.ftz_inventory_identities i on i.id=l.inventory_identity_id and i.organization_id=p_organization_id left join public.cargo_objects c on c.id=l.cargo_object_id and c.organization_id=p_organization_id
 where l.organization_id=p_organization_id and l.created_at<=cut and (p_admission_id is null or l.admission_id=p_admission_id)
 and (p_start is null or l.occurred_at>=p_start::timestamp at time zone p_timezone)
 and (p_end is null or l.occurred_at<(p_end+1)::timestamp at time zone p_timezone)
 and (nullif(p_zone_site,'') is null or coalesce(l.metadata#>>'{control,zone_site}',a.metadata#>>'{authorization,zone_site}')=p_zone_site)
 ),page as(select * from filtered order by occurred_at,id offset greatest(0,coalesce(p_offset,0)) limit least(250,greatest(1,coalesce(p_limit,100))))
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(p) order by occurred_at,id) from page p),'[]'),'total',(select count(*) from filtered),'cutoff',cut) into result;
 return result;
end $$;
revoke all on function public.nodara_ftz_ledger_page(uuid,date,date,text,uuid,text,int,int,timestamptz) from public,anon;
grant execute on function public.nodara_ftz_ledger_page(uuid,date,date,text,uuid,text,int,int,timestamptz) to authenticated;

