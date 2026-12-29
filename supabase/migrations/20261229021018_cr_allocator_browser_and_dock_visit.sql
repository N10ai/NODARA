-- Preserve inventory readiness and show unavailable positions instead of silently hiding them.
create or replace function public.nodara_cr_allocator_page(
 p_id uuid,p_customer uuid default null,p_query text default null,p_wr text default null,p_part text default null,
 p_view text default 'all',p_regime text default 'all',p_strategy text default 'FIFO',p_offset int default 0,p_limit int default 50
) returns jsonb language sql stable security invoker set search_path='' as $$
with r as materialized (
 select id,organization_id,customer_id from public.cargo_releases
 where id=p_id and auth.uid() is not null and public.is_org_member(organization_id)
), positions as materialized (
 select p.*,c.handling_unit_code leaf_handling,
  case when p.regulatory_state='FTZ_POSTED' and p.stock_state='REGULATORY' then greatest(0,least(p.quantity,coalesce(p.ftz_posted_quantity,0))-p.reserved)
       when p.regulatory_state='GENERAL' then p.available else 0 end allocatable,
  r.customer_id release_customer
 from r cross join lateral public.nodara_inventory_positions(r.organization_id,p_customer,null,null,null) p
 join public.cargo_units c on c.id=p.cargo_id and c.organization_id=r.organization_id
 where (coalesce(p_regime,'all')='all' or (p_regime='general' and p.regulatory_state='GENERAL') or (p_regime='regulated' and p.regulatory_state<>'GENERAL'))
 and (nullif(btrim(p_query),'') is null or strpos(lower(concat_ws(' ',p.owner_name,p.receipt_number,p.sku,p.part_number,p.description,p.lot_number,p.serial_number,p.uin,p.handling_unit,c.handling_unit_code,p.location_code,p.admission_reference,p.ftz_identity,p.inbond,p.bond_entry)),lower(left(btrim(p_query),200)))>0)
 and (nullif(btrim(p_wr),'') is null or strpos(lower(coalesce(p.receipt_number,'')),lower(left(btrim(p_wr),200)))>0)
 and (nullif(btrim(p_part),'') is null or strpos(lower(concat_ws(' ',p.part_number,p.sku)),lower(left(btrim(p_part),200)))>0)
), filtered as materialized (
 select * from positions where case coalesce(p_view,'all') when 'eligible' then allocatable>0 when 'review' then allocatable<=0 else true end
), page as (
 select * from filtered order by (allocatable>0) desc,case when upper(p_strategy)='FEFO' then expires_on end nulls last,received_at nulls last,cargo_id
 offset greatest(coalesce(p_offset,0),0) limit least(100,greatest(coalesce(p_limit,50),1))
)
select jsonb_build_object(
 'rows',coalesce((select jsonb_agg(to_jsonb(p) order by (p.allocatable>0) desc,case when upper(p_strategy)='FEFO' then p.expires_on end nulls last,p.received_at nulls last,p.cargo_id) from page p),'[]'::jsonb),
 'total',(select count(*) from filtered),'counts',jsonb_build_object('all',(select count(*) from positions),'eligible',(select count(*) from positions where allocatable>0),'review',(select count(*) from positions where allocatable<=0)),
 'customer_id',(select customer_id from r)
)
$$;

alter table public.cargo_releases
 add column if not exists pickup_reference text,
 add column if not exists pickup_notes text,
 add column if not exists pickup_identity_updated_at timestamptz,
 add column if not exists pickup_verified_by uuid,
 add column if not exists pickup_id_evidence_id uuid,
 add column if not exists departed_at timestamptz,
 add column if not exists departed_by uuid,
 add column if not exists departure_notes text;

-- Separate arrival, ID verification and departure; keep existing signature / release guards.
create or replace function public.nodara_cr_checkin(
 p_id uuid,p_carrier uuid,p_company text,p_driver text,p_vehicle text,p_plate text,p_trailer text,
 p_reference text,p_notes text,p_scheduled_at timestamptz
) returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;changed boolean;carrier_name text;driver text:=nullif(btrim(p_driver),'');vehicle text:=nullif(btrim(p_vehicle),'');plate text:=nullif(btrim(p_plate),'');trailer text:=nullif(btrim(p_trailer),'');company text:=nullif(btrim(p_company),'');
begin
 r:=public.nodara_cr_lock_open(p_id);
 if r.signed_at is not null then raise exception 'Reopen preparation before changing signed pickup';end if;
 if p_carrier is not null then select name into carrier_name from public.entities where organization_id=r.organization_id and id=p_carrier;if not found then raise exception 'Carrier is outside this workspace';end if;company:=carrier_name;end if;
 if driver is null or company is null or (vehicle is null and plate is null) then raise exception 'Enter the driver, carrier/company, and vehicle or license plate';end if;
 if greatest(length(coalesce(p_notes,'')),length(coalesce(p_reference,'')))>10000 then raise exception 'Pickup notes or reference are too long';end if;
 changed:=r.carrier_id is distinct from p_carrier or r.driver_name is distinct from driver or r.driver_company is distinct from company or r.vehicle_reference is distinct from vehicle or r.license_plate is distinct from plate or r.trailer_reference is distinct from trailer;
 update public.cargo_releases set carrier_id=p_carrier,driver_name=driver,driver_company=company,vehicle_reference=vehicle,license_plate=plate,trailer_reference=trailer,pickup_reference=nullif(btrim(p_reference),''),pickup_notes=nullif(btrim(p_notes),''),scheduled_at=p_scheduled_at,
 arrived_at=coalesce(r.arrived_at,now()),pickup_identity_updated_at=case when changed or r.arrived_at is null then now() else coalesce(r.pickup_identity_updated_at,r.arrived_at) end,
 pickup_verified_at=case when changed then null else r.pickup_verified_at end,pickup_verified_by=case when changed then null else r.pickup_verified_by end,pickup_id_evidence_id=case when changed then null else r.pickup_id_evidence_id end,updated_at=now() where id=r.id;
 perform public.nodara_cr_event(r.id,case when r.arrived_at is null then 'CHECKED_IN' else 'PICKUP_UPDATED' end,case when r.arrived_at is null then 'Driver arrived at warehouse' else 'Check-in details updated' end,jsonb_build_object('identity_changed',changed));
 return jsonb_build_object('id',r.id,'arrived_at',coalesce(r.arrived_at,now()));
end $$;

create or replace function public.nodara_cr_verify_pickup(p_id uuid,p_evidence uuid default null,p_confirmed boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;
begin
 r:=public.nodara_cr_lock_open(p_id);
 if r.signed_at is not null or r.arrived_at is null then raise exception 'Check in the driver before verification; signed pickup is locked';end if;
 if p_confirmed is distinct from true or nullif(btrim(r.driver_name),'') is null or (nullif(btrim(r.vehicle_reference),'') is null and nullif(btrim(r.license_plate),'') is null) then raise exception 'Confirm the driver identity and vehicle';end if;
 if p_evidence is not null and not exists(select 1 from public.cargo_release_evidence e where e.id=p_evidence and e.organization_id=r.organization_id and e.cargo_release_id=r.id and e.evidence_type='RELEASE_SCAN' and e.metadata->>'purpose'='DRIVER_ID' and e.created_at>=coalesce(r.pickup_identity_updated_at,r.arrived_at) and public.nodara_cr_evidence_exists(r.id,e.file_path)) then raise exception 'Capture an ID for the current driver check-in';end if;
 if r.pickup_verified_at is not null and r.pickup_id_evidence_id is not distinct from p_evidence then return jsonb_build_object('id',r.id,'verified_at',r.pickup_verified_at,'existing',true);end if;
 update public.cargo_releases set pickup_verified_at=now(),pickup_verified_by=auth.uid(),pickup_id_evidence_id=p_evidence,updated_at=now() where id=r.id;
 perform public.nodara_cr_event(r.id,'PICKUP_VERIFIED','Driver identity and vehicle verified',jsonb_build_object('evidence_id',p_evidence,'method',case when p_evidence is null then 'VISUAL' else 'CAPTURED_ID' end));
 return jsonb_build_object('id',r.id,'verified_at',now());
end $$;

create or replace function public.nodara_cr_checkout(p_id uuid,p_notes text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;
begin
 select * into r from public.cargo_releases where id=p_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Cargo release access denied';end if;
 if r.departed_at is not null then return jsonb_build_object('id',r.id,'departed_at',r.departed_at,'existing',true);end if;
 if r.status<>'RELEASED' or r.confirmed_at is null or r.arrived_at is null or r.pickup_verified_at is null or r.signed_at is null or r.signature_evidence_id is null then raise exception 'Verify, sign and confirm physical release before checking out';end if;
 if length(coalesce(p_notes,''))>10000 then raise exception 'Departure notes are too long';end if;
 update public.cargo_releases set departed_at=now(),departed_by=auth.uid(),departure_notes=nullif(btrim(p_notes),''),updated_at=now() where id=r.id;
 perform public.nodara_cr_event(r.id,'CHECKED_OUT','Driver departed warehouse','{}');
 return jsonb_build_object('id',r.id,'departed_at',now());
end $$;

-- The existing header trigger protects updates. Its draft-insert guard predates these columns.
create or replace function public.nodara_cr_visit_insert_guard() returns trigger language plpgsql set search_path='' as $$
begin
 if current_user in ('authenticated','anon') and (new.pickup_verified_at is not null or new.pickup_identity_updated_at is not null or new.pickup_verified_by is not null or new.pickup_id_evidence_id is not null or new.departed_at is not null or new.departed_by is not null or new.departure_notes is not null) then raise exception 'Use the verified Cargo Release dock workflow';end if;
 return new;
end $$;
drop trigger if exists trg_cr_visit_insert_guard on public.cargo_releases;
create trigger trg_cr_visit_insert_guard before insert on public.cargo_releases for each row execute function public.nodara_cr_visit_insert_guard();

revoke all on function public.nodara_cr_allocator_page(uuid,uuid,text,text,text,text,text,text,int,int),public.nodara_cr_checkin(uuid,uuid,text,text,text,text,text,text,text,timestamptz),public.nodara_cr_verify_pickup(uuid,uuid,boolean),public.nodara_cr_checkout(uuid,text),public.nodara_cr_visit_insert_guard() from public,anon;
grant execute on function public.nodara_cr_allocator_page(uuid,uuid,text,text,text,text,text,text,int,int),public.nodara_cr_checkin(uuid,uuid,text,text,text,text,text,text,text,timestamptz),public.nodara_cr_verify_pickup(uuid,uuid,boolean),public.nodara_cr_checkout(uuid,text) to authenticated;

CREATE OR REPLACE FUNCTION public.nodara_update_cargo_release_pickup(p_release_id uuid, p_scheduled_at timestamp with time zone, p_driver_name text, p_driver_company text, p_vehicle_reference text, p_license_plate text, p_trailer_reference text, p_arrived boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r public.cargo_releases;changed boolean;
begin r:=public.nodara_cr_lock_open(p_release_id);
 if r.signed_at is not null then raise exception 'Reopen preparation before changing signed pickup';end if;
 if p_arrived and (nullif(btrim(p_driver_name),'') is null or (nullif(btrim(p_vehicle_reference),'') is null and nullif(btrim(p_license_plate),'') is null)) then raise exception 'Verify driver and vehicle or plate before check-in';end if;
 changed:=r.driver_name is distinct from nullif(btrim(p_driver_name),'') or r.driver_company is distinct from nullif(btrim(p_driver_company),'') or r.vehicle_reference is distinct from nullif(btrim(p_vehicle_reference),'') or r.license_plate is distinct from nullif(btrim(p_license_plate),'') or r.trailer_reference is distinct from nullif(btrim(p_trailer_reference),'');
 update public.cargo_releases set scheduled_at=p_scheduled_at,driver_name=nullif(btrim(p_driver_name),''),driver_company=nullif(btrim(p_driver_company),''),vehicle_reference=nullif(btrim(p_vehicle_reference),''),license_plate=nullif(btrim(p_license_plate),''),trailer_reference=nullif(btrim(p_trailer_reference),''),arrived_at=case when p_arrived then coalesce(arrived_at,now()) when changed then null else arrived_at end,pickup_verified_at=case when p_arrived then coalesce(case when not changed then pickup_verified_at end,now()) when changed then null else pickup_verified_at end,pickup_identity_updated_at=case when changed or (p_arrived and r.arrived_at is null) then now() else pickup_identity_updated_at end,pickup_verified_by=case when p_arrived then auth.uid() when changed then null else pickup_verified_by end,pickup_id_evidence_id=case when changed then null else pickup_id_evidence_id end,updated_at=now() where id=r.id;
 if p_arrived then perform public.nodara_cr_event(r.id,'CHECKED_IN','Driver and vehicle verified at check-in',jsonb_build_object('driver',p_driver_name,'vehicle',p_vehicle_reference,'plate',p_license_plate));else perform public.nodara_cr_event(r.id,'PICKUP_UPDATED','Pickup details updated','{}');end if;
 return jsonb_build_object('id',r.id);
end $function$;
