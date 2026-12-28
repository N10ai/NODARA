-- CR custody workflow: authenticated, tenant scoped, traceable and atomic.
drop policy if exists cargo_releases_authenticated on public.cargo_releases;
drop policy if exists cargo_release_lines_authenticated on public.cargo_release_lines;
drop policy if exists cargo_release_evidence_authenticated on public.cargo_release_evidence;
create policy cr_evidence_read_members on public.cargo_release_evidence for select to authenticated using(public.nodara_is_org_member(organization_id));
revoke insert,update,delete on public.cargo_release_lines,public.cargo_release_pick_events,public.cargo_release_evidence from public,anon,authenticated;
revoke delete on public.cargo_releases from public,anon,authenticated;
alter table public.cargo_releases add column if not exists client_request_id uuid;
alter table public.cargo_releases add column if not exists cancelled_at timestamptz;
alter table public.cargo_releases add column if not exists cancelled_by uuid;
alter table public.cargo_releases add column if not exists cancellation_reason text;
create unique index if not exists cr_request_key on public.cargo_releases(organization_id,client_request_id) where client_request_id is not null;
create index if not exists cr_org_created on public.cargo_releases(organization_id,created_at desc,id);
create index if not exists cr_lines_release on public.cargo_release_lines(cargo_release_id,cargo_unit_id);
create index if not exists cr_pick_events_release on public.cargo_release_pick_events(cargo_release_id,picked_at desc);
create table public.cargo_release_activity (
 id uuid primary key default gen_random_uuid(), organization_id uuid not null references public.organizations(id), cargo_release_id uuid not null references public.cargo_releases(id) on delete cascade, event_type text not null, summary text not null, metadata jsonb not null default '{}', actor_id uuid, occurred_at timestamptz not null default now()
);
alter table public.cargo_release_activity enable row level security;
create policy cr_activity_read on public.cargo_release_activity for select to authenticated using(public.nodara_is_org_member(organization_id));
revoke all on public.cargo_release_activity from public,anon,authenticated;
grant select on public.cargo_release_activity to authenticated;
create index cr_activity_release_idx on public.cargo_release_activity(cargo_release_id,occurred_at desc);
create or replace function public.nodara_cr_event(p_id uuid,p_type text,p_summary text,p_data jsonb default '{}')
returns void language plpgsql security definer set search_path='' as $$
begin insert into public.cargo_release_activity(organization_id,cargo_release_id,event_type,summary,metadata,actor_id)
 select organization_id,id,p_type,p_summary,coalesce(p_data,'{}'),auth.uid() from public.cargo_releases where id=p_id;end $$;
revoke all on function public.nodara_cr_event(uuid,text,text,jsonb) from public,anon,authenticated;
create or replace function public.nodara_cr_lock_open(p_id uuid)
returns public.cargo_releases language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases%rowtype;
begin select * into r from public.cargo_releases where id=p_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Cargo release access denied';end if;
 if r.status in('RELEASED','CANCELLED') or r.confirmed_at is not null then raise exception 'Released or cancelled cargo cannot be changed';end if;
 return r;
end $$;
revoke all on function public.nodara_cr_lock_open(uuid) from public,anon,authenticated;
create or replace function public.nodara_cr_assert_preparation(p_id uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
 if exists(select 1 from public.cargo_releases where id=p_id and signed_at is not null) or exists(select 1 from public.cargo_release_lines where cargo_release_id=p_id and staged_at is not null) then raise exception 'Reopen preparation before changing staged or signed cargo';end if;
end $$;
revoke all on function public.nodara_cr_assert_preparation(uuid) from public,anon,authenticated;
-- Direct browser updates are limited to draft creation and non-lifecycle header fields.
create or replace function public.nodara_cr_header_guard()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
 if current_user in('authenticated','anon') then
  if tg_op='INSERT' then
   if new.status<>'DRAFT' or new.confirmed_at is not null or new.signed_at is not null or new.arrived_at is not null or new.pod_completed_at is not null or new.cancelled_at is not null or new.signature_evidence_id is not null or new.pod_status='COMPLETE' then raise exception 'Create an unposted draft first';end if;
  else
   if old.status in('RELEASED','CANCELLED') or old.signed_at is not null or exists(select 1 from public.cargo_release_lines where cargo_release_id=old.id and staged_at is not null) then raise exception 'This release is locked';end if;
   if old.arrived_at is not null and (old.driver_name is distinct from new.driver_name or old.driver_company is distinct from new.driver_company or old.vehicle_reference is distinct from new.vehicle_reference or old.license_plate is distinct from new.license_plate or old.trailer_reference is distinct from new.trailer_reference) then raise exception 'Use pickup verification to change checked-in driver details';end if;
   if old.customer_id is distinct from new.customer_id and exists(select 1 from public.cargo_release_lines where cargo_release_id=old.id) then raise exception 'Customer cannot change after allocation';end if;
   if (to_jsonb(new)-array['reference','requested_by','notes','instructions','customer_id','consignee_id','carrier_id','customer_address_id','customer_contact_id','consignee_address_id','consignee_contact_id','consignee_name','consignee_address','consignee_contact','scheduled_at','driver_name','driver_company','vehicle_reference','license_plate','trailer_reference','updated_at']) is distinct from (to_jsonb(old)-array['reference','requested_by','notes','instructions','customer_id','consignee_id','carrier_id','customer_address_id','customer_contact_id','consignee_address_id','consignee_contact_id','consignee_name','consignee_address','consignee_contact','scheduled_at','driver_name','driver_company','vehicle_reference','license_plate','trailer_reference','updated_at']) then raise exception 'Use the verified Cargo Release workflow';end if;
  end if;
 end if;
 if new.customer_id is not null and not exists(select 1 from public.entities where id=new.customer_id and organization_id=new.organization_id) then raise exception 'Customer is outside this workspace';end if;
 if new.consignee_id is not null and not exists(select 1 from public.entities where id=new.consignee_id and organization_id=new.organization_id) then raise exception 'Consignee is outside this workspace';end if;
 if new.carrier_id is not null and not exists(select 1 from public.entities where id=new.carrier_id and organization_id=new.organization_id) then raise exception 'Carrier is outside this workspace';end if;
 if new.customer_address_id is not null and not exists(select 1 from public.entity_addresses where id=new.customer_address_id and organization_id=new.organization_id and entity_id=new.customer_id) or new.customer_contact_id is not null and not exists(select 1 from public.entity_contacts where id=new.customer_contact_id and organization_id=new.organization_id and entity_id=new.customer_id) or new.consignee_address_id is not null and not exists(select 1 from public.entity_addresses where id=new.consignee_address_id and organization_id=new.organization_id and entity_id=new.consignee_id) or new.consignee_contact_id is not null and not exists(select 1 from public.entity_contacts where id=new.consignee_contact_id and organization_id=new.organization_id and entity_id=new.consignee_id) then raise exception 'Address or contact does not belong to its entity';end if;
 return new;
end $$;
create trigger cr_header_security before insert or update on public.cargo_releases for each row execute function public.nodara_cr_header_guard();
create or replace function public.nodara_cr_create_draft(p_org uuid,p_request uuid,p_customer uuid,p_reference text default null)
returns uuid language plpgsql security definer set search_path='' as $$
declare v uuid;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_org) or p_request is null or not exists(select 1 from public.entities where id=p_customer and organization_id=p_org) then raise exception 'Select a valid customer in this workspace';end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_org::text||':cr:'||p_request::text,0));
 select id into v from public.cargo_releases where organization_id=p_org and client_request_id=p_request;
 if found then if not exists(select 1 from public.cargo_releases where id=v and customer_id=p_customer) then raise exception 'Creation request was used for a different customer';end if;return v;end if;
 insert into public.cargo_releases(organization_id,client_request_id,release_number,customer_id,reference,status,created_by) values(p_org,p_request,'',p_customer,nullif(btrim(p_reference),''),'DRAFT',auth.uid()) returning id into v;
 perform public.nodara_cr_event(v,'CREATED','Draft cargo release created','{}');return v;
end $$;
create or replace function public.nodara_cr_set_header(p_id uuid,p_changes jsonb)
returns void language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;v_customer uuid;v_consignee uuid;v_carrier uuid;ca uuid;cc uuid;da uuid;dc uuid;
begin r:=public.nodara_cr_lock_open(p_id);perform public.nodara_cr_assert_preparation(p_id);
 if jsonb_typeof(p_changes)<>'object' or length(p_changes::text)>30000 then raise exception 'Invalid release details';end if;
 v_customer:=case when p_changes?'customer_id' then nullif(p_changes->>'customer_id','')::uuid else r.customer_id end;
 v_consignee:=case when p_changes?'consignee_id' then nullif(p_changes->>'consignee_id','')::uuid else r.consignee_id end;
 v_carrier:=case when p_changes?'carrier_id' then nullif(p_changes->>'carrier_id','')::uuid else r.carrier_id end;
 if v_customer is null then raise exception 'Customer is required';end if;
 ca:=case when p_changes?'customer_address_id' then nullif(p_changes->>'customer_address_id','')::uuid when v_customer is distinct from r.customer_id then null else r.customer_address_id end;
 cc:=case when p_changes?'customer_contact_id' then nullif(p_changes->>'customer_contact_id','')::uuid when v_customer is distinct from r.customer_id then null else r.customer_contact_id end;
 da:=case when p_changes?'consignee_address_id' then nullif(p_changes->>'consignee_address_id','')::uuid when v_consignee is distinct from r.consignee_id then null else r.consignee_address_id end;
 dc:=case when p_changes?'consignee_contact_id' then nullif(p_changes->>'consignee_contact_id','')::uuid when v_consignee is distinct from r.consignee_id then null else r.consignee_contact_id end;
 if ca is not null and not exists(select 1 from public.entity_addresses where id=ca and organization_id=r.organization_id and entity_id=v_customer and active) or cc is not null and not exists(select 1 from public.entity_contacts where id=cc and organization_id=r.organization_id and entity_id=v_customer and active) or da is not null and not exists(select 1 from public.entity_addresses where id=da and organization_id=r.organization_id and entity_id=v_consignee and active) or dc is not null and not exists(select 1 from public.entity_contacts where id=dc and organization_id=r.organization_id and entity_id=v_consignee and active) then raise exception 'Choose an address or contact belonging to the selected entity';end if;
 if v_customer is distinct from r.customer_id and exists(select 1 from public.cargo_release_lines where cargo_release_id=p_id) then raise exception 'Remove allocations before changing the customer';end if;
 update public.cargo_releases set customer_id=v_customer,consignee_id=v_consignee,carrier_id=v_carrier,customer_address_id=ca,customer_contact_id=cc,consignee_address_id=da,consignee_contact_id=dc,
 reference=case when p_changes?'reference' then nullif(btrim(p_changes->>'reference'),'') else reference end,
 instructions=case when p_changes?'instructions' then nullif(btrim(p_changes->>'instructions'),'') else instructions end,
 notes=case when p_changes?'notes' then nullif(btrim(p_changes->>'notes'),'') else notes end,
 consignee_name=case when p_changes?'consignee_name' then nullif(btrim(p_changes->>'consignee_name'),'') else consignee_name end,
 consignee_address=case when p_changes?'consignee_address' then nullif(btrim(p_changes->>'consignee_address'),'') else consignee_address end,
 consignee_contact=case when p_changes?'consignee_contact' then nullif(btrim(p_changes->>'consignee_contact'),'') else consignee_contact end,updated_at=now() where id=p_id;
 perform public.nodara_cr_event(p_id,'DETAILS_UPDATED','Release details updated','{}');
end $$;
-- Source links are maintained from allocations, no need to write when opening a record.
create or replace function public.nodara_link_release_to_source_receipts(p_release_id uuid)
returns integer language plpgsql security definer set search_path='' as $$
declare o uuid; n int; st text;
begin select organization_id,status into o,st from public.cargo_releases where id=p_release_id;
 if not found or auth.uid() is null or not public.nodara_is_org_member(o) then raise exception 'Cargo release access denied';end if;
 update public.operational_links l set active=false,updated_at=now() where l.organization_id=o and l.target_type='CARGO_RELEASE' and l.target_id=p_release_id and l.source_type='WR' and l.relationship='RELEASED_TO' and l.active and l.metadata->>'derived_from'='cargo_release_lines' and not exists(select 1 from public.cargo_release_lines cl join public.cargo_units c on c.id=cl.cargo_unit_id join public.warehouse_receipts w on w.job_id=c.job_id and w.organization_id=o where cl.cargo_release_id=p_release_id and w.id=l.source_id);
 with src as (select w.id,case when count(distinct cl.uom)=1 then sum(cl.requested_quantity) end qty,case when count(distinct cl.uom)=1 then max(cl.uom) else 'MIXED' end uom from public.cargo_release_lines cl join public.cargo_units c on c.id=cl.cargo_unit_id and c.organization_id=o join public.warehouse_receipts w on w.job_id=c.job_id and w.organization_id=o where cl.cargo_release_id=p_release_id group by w.id)
 insert into public.operational_links(organization_id,source_type,source_id,target_type,target_id,relationship,metadata,active,updated_at)
 select o,'WR',id,'CARGO_RELEASE',p_release_id,'RELEASED_TO',jsonb_build_object('quantity',qty,'uom',uom,'derived_from','cargo_release_lines'),true,now() from src
 on conflict(organization_id,source_type,source_id,target_type,target_id,relationship) where active=true do update set metadata=excluded.metadata,updated_at=now();
 get diagnostics n=row_count;return n;
end $$;
create or replace function public.nodara_cr_sync_state(p_id uuid)
returns void language plpgsql security definer set search_path='' as $$
begin update public.cargo_releases r set status=case when not exists(select 1 from public.cargo_release_lines l where l.cargo_release_id=p_id) then 'DRAFT' when not exists(select 1 from public.cargo_release_lines l where l.cargo_release_id=p_id and (coalesce(l.picked_quantity,0)<>l.requested_quantity or l.pick_exception is not null)) then 'READY' when exists(select 1 from public.cargo_release_lines l where l.cargo_release_id=p_id and (coalesce(l.picked_quantity,0)>0 or l.pick_exception is not null)) then 'PICKING' else 'ALLOCATED' end,updated_at=now() where r.id=p_id and r.status not in('RELEASED','CANCELLED');end $$;
revoke all on function public.nodara_cr_sync_state(uuid) from public,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_cargo_release_line_allocation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_org uuid; v_status text; c cargo_units%rowtype; v_allocated numeric:=0; v_customer uuid; v_position record;
begin
 if new.cargo_release_id is null or new.cargo_unit_id is null then raise exception 'Cargo Release line requires a release and cargo unit'; end if;
 if new.requested_quantity is null or new.requested_quantity<=0 then raise exception 'Requested quantity must be greater than zero'; end if;
 select organization_id,status,customer_id into v_org,v_status,v_customer from cargo_releases where id=new.cargo_release_id FOR UPDATE;
 if v_org is null then raise exception 'Cargo Release not found'; end if;
 if not exists(select 1 from organization_members where organization_id=v_org and user_id=auth.uid()) then raise exception 'Not authorized for this Cargo Release'; end if;
 if upper(coalesce(v_status,'')) not in ('DRAFT','ALLOCATED','PICKING','READY') then raise exception 'Cargo Release status does not allow allocation changes'; end if;
 select * into c from cargo_units where id=new.cargo_unit_id and organization_id=v_org for update;
 if not found then raise exception 'Cargo unit not found in this workspace'; end if;
 if v_customer is null then raise exception 'Select a saved customer before allocating stock';end if;
 if exists(select 1 from public.cargo_release_lines l where l.cargo_release_id=new.cargo_release_id and l.staged_at is not null) or exists(select 1 from public.cargo_releases r where r.id=new.cargo_release_id and r.signed_at is not null) then raise exception 'Reopen preparation before changing staged allocation';end if;
 if tg_op='UPDATE' and (new.cargo_unit_id is distinct from old.cargo_unit_id or new.cargo_release_id is distinct from old.cargo_release_id or new.requested_quantity<coalesce(old.picked_quantity,0)) then raise exception 'Allocation source and completed picks cannot be overwritten';end if;
 if new.requested_quantity::text in ('NaN','Infinity','-Infinity') then raise exception 'Requested quantity must be finite';end if;
 select * into v_position from public.nodara_inventory_positions(v_org,null,null,null,c.id);
 if not found then raise exception 'Select an inventory-bearing cargo level, not packaging';end if;
 if v_customer is not null and v_position.owner_id is distinct from v_customer then raise exception 'Cargo belongs to another customer';end if;
 if new.uom is not null and upper(trim(new.uom))<>upper(trim(c.uom)) then raise exception 'Release unit must match the stock unit';end if;
 if v_position.regulatory_state='FTZ_POSTED' then
   if v_position.stock_state<>'REGULATORY' then raise exception 'FTZ cargo requires review before allocation: %',v_position.review_reason;end if;
 else
   if v_position.regulatory_state<>'GENERAL' then raise exception 'Regulatory review required before allocation: %',v_position.regulatory_state;end if;
   if v_position.stock_state not in ('AVAILABLE','PARTIAL','ALLOCATED') then raise exception 'Cargo requires review before allocation: %',v_position.review_reason;end if;
 end if;
 -- Warehouse cargo itself is releasable inventory. inventory_item_id is optional master-data enrichment,
 -- not a prerequisite for allocation. A parent HU with child cargo is a shell only when its quantity
 -- is not independently maintained.
 if exists(select 1 from cargo_units ch where ch.parent_id=c.id and ch.organization_id=v_org)
    and c.inventory_item_id is null and coalesce(c.quantity,0)<=0 then
   raise exception 'Select the inventory-bearing cargo inside this handling unit';
 end if;
 if coalesce((c.metadata->>'inventory_hold')::boolean,false)=true then raise exception 'Cargo is on hold and cannot be allocated'; end if;
 if upper(coalesce(c.status::text,'')) in ('RELEASED','SHIPPED','DELETED','VOID','CANCELLED') or coalesce(c.quantity,0)<=0 then raise exception 'Cargo unit is not available'; end if;
 select coalesce(sum(l.requested_quantity),0) into v_allocated from cargo_release_lines l join cargo_releases r on r.id=l.cargo_release_id
 where l.cargo_unit_id=new.cargo_unit_id and r.organization_id=v_org and upper(r.status) not in ('CANCELLED','CANCELED','VOID','RELEASED','COMPLETED','CLOSED','DELETED') and (tg_op='INSERT' or l.id<>old.id);
 if v_allocated+new.requested_quantity>coalesce(c.quantity,0) then raise exception 'Requested quantity exceeds available inventory. On hand: %, already allocated: %, requested: %',c.quantity,v_allocated,new.requested_quantity; end if;
 new.organization_id:=v_org; new.part_number:=coalesce(new.part_number,c.part_number); new.sku:=coalesce(new.sku,c.sku); new.lot_number:=coalesce(new.lot_number,c.lot_number); new.serial_number:=coalesce(new.serial_number,c.serial_number); new.uom:=coalesce(new.uom,c.uom);
 return new;
end $function$;

CREATE OR REPLACE FUNCTION public.create_cargo_release_with_lines(p_customer_id uuid DEFAULT NULL::uuid, p_reference text DEFAULT NULL::text, p_scheduled_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_driver_name text DEFAULT NULL::text, p_vehicle_reference text DEFAULT NULL::text, p_instructions text DEFAULT NULL::text, p_notes text DEFAULT NULL::text, p_lines jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_org uuid;
  v_release_id uuid;
  v_number text;
  l jsonb;
  v_count int:=0;
begin
  if auth.uid() is null or p_customer_id is null then raise exception 'Select a saved customer';end if;
  if jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines)=0 or jsonb_array_length(p_lines)>500 then
    raise exception 'Select at least one cargo line';
  end if;
  select c.organization_id into v_org from public.cargo_units c where c.id=nullif(p_lines->0->>'cargo_unit_id','')::uuid and public.is_org_member(c.organization_id);
  if v_org is null then raise exception 'Select cargo from your active workspace';end if;
  if p_customer_id is not null and not exists(select 1 from entities where id=p_customer_id and organization_id=v_org) then
    raise exception 'Customer is not valid for this workspace';
  end if;

  v_number:=next_cargo_release_number(v_org);
  insert into cargo_releases(
    organization_id,release_number,customer_id,reference,status,scheduled_at,
    driver_name,vehicle_reference,instructions,notes,created_by
  ) values(
    v_org,v_number,p_customer_id,nullif(trim(p_reference),''),'ALLOCATED',p_scheduled_at,
    nullif(trim(p_driver_name),''),nullif(trim(p_vehicle_reference),''),nullif(trim(p_instructions),''),nullif(trim(p_notes),''),auth.uid()
  ) returning id into v_release_id;

  if exists(select 1 from jsonb_array_elements(p_lines) j(item) group by j.item->>'cargo_unit_id' having count(*)>1) then raise exception 'Duplicate cargo lines: enter one allocation per stock position';end if;
  for l in select value from jsonb_array_elements(p_lines) order by value->>'cargo_unit_id' loop
    insert into cargo_release_lines(cargo_release_id,cargo_unit_id,requested_quantity,uom)
    values(
      v_release_id,
      nullif(l->>'cargo_unit_id','')::uuid,
      nullif(l->>'requested_quantity','')::numeric,
      nullif(trim(l->>'uom'),'')
    );
    v_count:=v_count+1;
  end loop;

  perform public.nodara_cr_event(v_release_id,'CREATED','Release created and cargo allocated','{}');
  return jsonb_build_object('id',v_release_id,'release_number',v_number,'status','ALLOCATED','line_count',v_count);
end;$function$;

create or replace function public.nodara_cr_allocate_batch(p_id uuid,p_lines jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;x jsonb;c uuid;q numeric;l public.cargo_release_lines%rowtype;n int:=0;
begin r:=public.nodara_cr_lock_open(p_id);perform public.nodara_cr_assert_preparation(p_id);
 if jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 500 then raise exception 'Select 1 to 500 cargo lines';end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j(item) group by j.item->>'cargo_unit_id' having count(*)>1) then raise exception 'Duplicate cargo positions';end if;
 for x in select value from jsonb_array_elements(p_lines) order by value->>'cargo_unit_id' loop
  c:=(x->>'cargo_unit_id')::uuid;q:=(x->>'quantity')::numeric;
  if q is null or q<=0 or q::text in('NaN','Infinity','-Infinity') then raise exception 'Enter a positive finite quantity';end if;
  select * into l from public.cargo_release_lines where cargo_release_id=p_id and cargo_unit_id=c for update;
  if found then update public.cargo_release_lines set requested_quantity=case when coalesce(x->>'mode','add')='set' then q else requested_quantity+q end where id=l.id;
  else insert into public.cargo_release_lines(cargo_release_id,cargo_unit_id,requested_quantity,uom) values(p_id,c,q,nullif(x->>'uom',''));end if;
  n:=n+1;
 end loop;
 perform public.nodara_cr_sync_state(p_id);perform public.nodara_cr_event(p_id,'ALLOCATION','Cargo allocation updated',jsonb_build_object('lines',n));
 return jsonb_build_object('count',n);
end $$;
create or replace function public.add_cargo_release_line(p_release_id uuid,p_cargo_unit_id uuid,p_requested_quantity numeric,p_uom text default null)
returns uuid language plpgsql security definer set search_path='' as $$
declare v uuid;begin perform public.nodara_cr_allocate_batch(p_release_id,jsonb_build_array(jsonb_build_object('cargo_unit_id',p_cargo_unit_id,'quantity',p_requested_quantity,'uom',p_uom)));select id into v from public.cargo_release_lines where cargo_release_id=p_release_id and cargo_unit_id=p_cargo_unit_id;return v;end $$;
create or replace function public.update_cargo_release_line_allocation(p_line_id uuid,p_requested_quantity numeric)
returns void language plpgsql security definer set search_path='' as $$
declare l public.cargo_release_lines;begin select * into l from public.cargo_release_lines where id=p_line_id;if not found then raise exception 'Line unavailable';end if;perform public.nodara_cr_allocate_batch(l.cargo_release_id,jsonb_build_array(jsonb_build_object('cargo_unit_id',l.cargo_unit_id,'quantity',p_requested_quantity,'mode','set')));end $$;
create or replace function public.remove_cargo_release_line_allocation(p_line_id uuid)
returns void language plpgsql security definer set search_path='' as $$
declare l public.cargo_release_lines;r public.cargo_releases;
begin select * into l from public.cargo_release_lines where id=p_line_id;if not found then raise exception 'Line unavailable';end if;r:=public.nodara_cr_lock_open(l.cargo_release_id);perform public.nodara_cr_assert_preparation(r.id);
 select * into l from public.cargo_release_lines where id=p_line_id and cargo_release_id=r.id for update;if not found or coalesce(l.picked_quantity,0)>0 or exists(select 1 from public.cargo_release_pick_events where cargo_release_line_id=p_line_id) then raise exception 'Line has pick history; reverse picks and cancel or retain the audit record';end if;
 delete from public.cargo_release_lines where id=p_line_id;
 update public.cargo_assignments a set status='CANCELLED',updated_at=now() from public.cargo_units c where c.id=l.cargo_unit_id and a.cargo_object_id=c.cargo_object_id and a.transaction_id=r.id and a.transaction_type='CARGO_RELEASE';
 perform public.nodara_cr_sync_state(r.id);perform public.nodara_cr_event(r.id,'ALLOCATION_REMOVED','Unpicked allocation removed',jsonb_build_object('cargo_id',l.cargo_unit_id,'quantity',l.requested_quantity));
end $$;
-- Event-backed picking; serialised by release then stock row. Legacy overwrite APIs disabled.
create or replace function public.nodara_cr_pick(p_line_id uuid,p_qty numeric,p_method text,p_scan text,p_label uuid default null)
returns uuid language plpgsql security definer set search_path='' as $$
declare l public.cargo_release_lines;r public.cargo_releases;c public.cargo_units;e uuid;t numeric;
begin select * into l from public.cargo_release_lines where id=p_line_id;if not found then raise exception 'Line unavailable';end if;r:=public.nodara_cr_lock_open(l.cargo_release_id);perform public.nodara_cr_assert_preparation(r.id);
 select * into l from public.cargo_release_lines where id=p_line_id and cargo_release_id=r.id for update;if not found then raise exception 'Line unavailable';end if;
 select * into c from public.cargo_units where id=l.cargo_unit_id and organization_id=r.organization_id for update;if not found then raise exception 'Cargo not found';end if;
 if p_qty is null or p_qty<=0 or p_qty::text in('NaN','Infinity','-Infinity') or p_method not in('SCAN','MANUAL') then raise exception 'Invalid pick quantity or method';end if;
 if coalesce(c.track_individually,false) and p_label is null then raise exception 'Scan the individual serialized unit label';end if;
 if p_label is not null then
  if p_qty<>1 or not exists(select 1 from public.cargo_unit_labels where id=p_label and cargo_unit_id=c.id) then raise exception 'Label does not match this cargo';end if;
  if exists(select 1 from public.cargo_release_pick_events where cargo_unit_label_id=p_label and reversed_at is null) then raise exception 'Label was already picked';end if;
 end if;
 if l.pick_exception is not null then raise exception 'Resolve the pick exception first';end if;
 t:=coalesce(l.picked_quantity,0)+p_qty;
 if t>l.requested_quantity or t>c.quantity then raise exception 'Pick exceeds remaining allocation';end if;
 insert into public.cargo_release_pick_events(organization_id,cargo_release_id,cargo_release_line_id,cargo_unit_id,cargo_unit_label_id,quantity,method,scanned_value,location_id,picked_by) values(r.organization_id,r.id,l.id,c.id,p_label,p_qty,p_method,p_scan,c.warehouse_location_id,auth.uid()) returning id into e;
 update public.cargo_release_lines set picked_quantity=t,pick_status=case when t=requested_quantity then 'PICKED' else 'PARTIAL' end,picked_at=now(),picked_by=auth.uid() where id=l.id;
 perform public.nodara_cr_sync_state(r.id);return e;
end $$;
revoke all on function public.nodara_cr_pick(uuid,numeric,text,text,uuid) from public,anon,authenticated;
create or replace function public.record_cargo_release_pick(p_line_id uuid,p_quantity numeric,p_method text,p_scanned_value text default null)
returns uuid language sql security definer set search_path='' as $$select public.nodara_cr_pick(p_line_id,p_quantity,upper(p_method),p_scanned_value,null)$$;
create or replace function public.record_cargo_release_label_pick(p_line_id uuid,p_tracking_code text)
returns uuid language plpgsql security definer set search_path='' as $$
declare lab uuid;begin select b.id into lab from public.cargo_unit_labels b join public.cargo_release_lines l on l.cargo_unit_id=b.cargo_unit_id join public.cargo_releases r on r.id=l.cargo_release_id where l.id=p_line_id and lower(b.tracking_code)=lower(btrim(p_tracking_code)) and public.nodara_is_org_member(r.organization_id);if not found then raise exception 'Label is not allocated to this release';end if;return public.nodara_cr_pick(p_line_id,1,'SCAN',p_tracking_code,lab);end $$;
create or replace function public.reverse_cargo_release_pick(p_event_id uuid,p_reason text)
returns void language plpgsql security definer set search_path='' as $$
declare e public.cargo_release_pick_events;r public.cargo_releases;l public.cargo_release_lines;v numeric;
begin if nullif(btrim(p_reason),'') is null then raise exception 'Enter a reversal reason';end if;select * into e from public.cargo_release_pick_events where id=p_event_id;if not found then raise exception 'Pick event unavailable';end if;r:=public.nodara_cr_lock_open(e.cargo_release_id);perform public.nodara_cr_assert_preparation(r.id);
 select * into e from public.cargo_release_pick_events where id=p_event_id and reversed_at is null for update;if not found then raise exception 'Pick was already reversed';end if;
 select * into l from public.cargo_release_lines where id=e.cargo_release_line_id for update;v:=coalesce(l.picked_quantity,0)-e.quantity;if v<0 then raise exception 'Pick history inconsistent';end if;
 update public.cargo_release_pick_events set reversed_at=now(),reversed_by=auth.uid(),reversal_reason=btrim(p_reason) where id=e.id;
 update public.cargo_release_lines set picked_quantity=v,pick_status=case when v=0 then 'PENDING' else 'PARTIAL' end where id=l.id;
 perform public.nodara_cr_sync_state(r.id);perform public.nodara_cr_event(r.id,'PICK_REVERSED','Pick reversed',jsonb_build_object('event_id',e.id,'reason',p_reason));end $$;
create or replace function public.nodara_cr_set_exception(p_line_id uuid,p_note text)
returns void language plpgsql security definer set search_path='' as $$
declare l public.cargo_release_lines;r public.cargo_releases;
begin select * into l from public.cargo_release_lines where id=p_line_id;if not found then raise exception 'Line unavailable';end if;r:=public.nodara_cr_lock_open(l.cargo_release_id);perform public.nodara_cr_assert_preparation(r.id);
 update public.cargo_release_lines set pick_exception=nullif(btrim(p_note),''),pick_status=case when nullif(btrim(p_note),'') is not null then 'EXCEPTION' when coalesce(picked_quantity,0)=requested_quantity then 'PICKED' when coalesce(picked_quantity,0)>0 then 'PARTIAL' else 'PENDING' end where id=p_line_id;
 perform public.nodara_cr_sync_state(r.id);perform public.nodara_cr_event(r.id,case when nullif(btrim(p_note),'') is null then 'EXCEPTION_RESOLVED' else 'PICK_EXCEPTION' end,'Pick exception updated',jsonb_build_object('line_id',p_line_id,'note',p_note));end $$;
revoke execute on function public.cr_pick_scan(uuid,text,numeric),public.cr_pick_exception(uuid,text),public.nodara_pick_cargo_release_line(uuid,numeric,text) from public,anon,authenticated;
create or replace function public.nodara_cr_assert_picked(p_id uuid)
returns void language plpgsql security definer set search_path='' as $$
begin if not exists(select 1 from public.cargo_release_lines where cargo_release_id=p_id) then raise exception 'Allocate cargo first';end if;
 if exists(select 1 from public.cargo_release_lines l where l.cargo_release_id=p_id and (coalesce(l.picked_quantity,0)<>l.requested_quantity or nullif(btrim(l.pick_exception),'') is not null or coalesce((select sum(e.quantity) from public.cargo_release_pick_events e where e.cargo_release_line_id=l.id and e.reversed_at is null),0)<>l.requested_quantity)) then raise exception 'Complete event-backed picking and resolve all exceptions';end if;
end $$;
revoke all on function public.nodara_cr_assert_picked(uuid) from public,anon,authenticated;
create or replace function public.nodara_stage_cargo_release(p_release_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;
begin r:=public.nodara_cr_lock_open(p_release_id);perform public.nodara_cr_assert_picked(r.id);
 if exists(select 1 from public.cargo_release_lines where cargo_release_id=r.id and staged_at is null) then
 update public.cargo_release_lines set pick_status='STAGED',staged_at=coalesce(staged_at,now()),staged_by=coalesce(staged_by,auth.uid()) where cargo_release_id=r.id;
 update public.cargo_releases set status='READY',release_stage='VERIFY',updated_at=now() where id=r.id;
 perform public.nodara_cr_event(r.id,'STAGED','Picked cargo staged for handoff','{}');end if;
 return jsonb_build_object('id',r.id,'status','STAGED');
end $$;
create or replace function public.nodara_cr_reopen_preparation(p_id uuid,p_reason text)
returns void language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;
begin r:=public.nodara_cr_lock_open(p_id);if nullif(btrim(p_reason),'') is null then raise exception 'A reason is required';end if;
 update public.cargo_release_lines set staged_at=null,staged_by=null,pick_status=case when pick_exception is not null then 'EXCEPTION' when coalesce(picked_quantity,0)=requested_quantity then 'PICKED' when coalesce(picked_quantity,0)>0 then 'PARTIAL' else 'PENDING' end where cargo_release_id=p_id;
 update public.cargo_releases set signed_at=null,signed_by_name=null,signed_by_company=null,signature_evidence_id=null,release_stage='PICK',updated_at=now() where id=p_id;
 update public.ftz_dispositions set status='CANCELLED',updated_at=now() where cargo_release_id=p_id and status='AUTHORIZED';
 perform public.nodara_cr_sync_state(p_id);
 perform public.nodara_cr_event(p_id,'PREPARATION_REOPENED','Preparation reopened; previous signature and authorization invalidated',jsonb_build_object('reason',p_reason,'previous_signature',r.signature_evidence_id));end $$;
create or replace function public.nodara_update_cargo_release_pickup(p_release_id uuid,p_scheduled_at timestamptz,p_driver_name text,p_driver_company text,p_vehicle_reference text,p_license_plate text,p_trailer_reference text,p_arrived boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;changed boolean;
begin r:=public.nodara_cr_lock_open(p_release_id);
 if r.signed_at is not null then raise exception 'Reopen preparation before changing signed pickup';end if;
 if p_arrived and (nullif(btrim(p_driver_name),'') is null or (nullif(btrim(p_vehicle_reference),'') is null and nullif(btrim(p_license_plate),'') is null)) then raise exception 'Verify driver and vehicle or plate before check-in';end if;
 changed:=r.driver_name is distinct from nullif(btrim(p_driver_name),'') or r.driver_company is distinct from nullif(btrim(p_driver_company),'') or r.vehicle_reference is distinct from nullif(btrim(p_vehicle_reference),'') or r.license_plate is distinct from nullif(btrim(p_license_plate),'') or r.trailer_reference is distinct from nullif(btrim(p_trailer_reference),'');
 update public.cargo_releases set scheduled_at=p_scheduled_at,driver_name=nullif(btrim(p_driver_name),''),driver_company=nullif(btrim(p_driver_company),''),vehicle_reference=nullif(btrim(p_vehicle_reference),''),license_plate=nullif(btrim(p_license_plate),''),trailer_reference=nullif(btrim(p_trailer_reference),''),arrived_at=case when p_arrived then now() when changed then null else arrived_at end,pickup_verified_at=case when p_arrived then now() when changed then null else pickup_verified_at end,updated_at=now() where id=r.id;
 if p_arrived then perform public.nodara_cr_event(r.id,'CHECKED_IN','Driver and vehicle verified at check-in',jsonb_build_object('driver',p_driver_name,'vehicle',p_vehicle_reference,'plate',p_license_plate));else perform public.nodara_cr_event(r.id,'PICKUP_UPDATED','Pickup details updated','{}');end if;
 return jsonb_build_object('id',r.id);
end $$;
-- Evidence paths are scoped to a record and backed by an uploaded object.
create or replace function public.nodara_cr_evidence_exists(p_id uuid,p_path text)
returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from public.cargo_releases r join storage.objects o on o.bucket_id='nodara-evidence' and o.name=p_path where r.id=p_id and public.nodara_is_org_member(r.organization_id) and split_part(p_path,'/',1)=r.organization_id::text and split_part(p_path,'/',2)='cargo-releases' and split_part(p_path,'/',3)=r.id::text and length(split_part(p_path,'/',4))>0)
$$;
revoke all on function public.nodara_cr_evidence_exists(uuid,text) from public,anon,authenticated;
create or replace function public.nodara_capture_cargo_release_signature(p_release_id uuid,p_signer_name text,p_signer_company text,p_file_path text,p_file_name text,p_mime_type text default 'image/png')
returns uuid language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;e uuid;
begin r:=public.nodara_cr_lock_open(p_release_id);perform public.nodara_cr_assert_picked(r.id);
 if r.arrived_at is null or r.pickup_verified_at is null or exists(select 1 from public.cargo_release_lines where cargo_release_id=r.id and staged_at is null) then raise exception 'Stage cargo and check in the verified pickup first';end if;
 if nullif(btrim(p_signer_name),'') is null or coalesce(p_mime_type,'')<>'image/png' or not public.nodara_cr_evidence_exists(r.id,p_file_path) then raise exception 'A named signer and uploaded signature file are required';end if;
 if r.signature_evidence_id is not null then raise exception 'Reopen preparation to replace an existing signature';end if;
 insert into public.cargo_release_evidence(organization_id,cargo_release_id,evidence_type,file_path,file_name,mime_type,metadata,created_by) values(r.organization_id,r.id,'RELEASE_SIGNATURE',p_file_path,p_file_name,p_mime_type,jsonb_build_object('signer_name',btrim(p_signer_name),'signer_company',p_signer_company),auth.uid()) returning id into e;
 update public.cargo_releases set signed_at=now(),signed_by_name=btrim(p_signer_name),signed_by_company=nullif(btrim(p_signer_company),''),signature_evidence_id=e,release_stage='VERIFY',updated_at=now() where id=r.id;
 perform public.nodara_cr_event(r.id,'SIGNATURE_CAPTURED','Recipient signature captured',jsonb_build_object('evidence_id',e,'signer',btrim(p_signer_name)));return e;
end $$;
create or replace function public.nodara_register_cargo_release_evidence(p_release_id uuid,p_evidence_type text,p_file_path text,p_file_name text,p_mime_type text,p_metadata jsonb default '{}')
returns uuid language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;e uuid;t text:=upper(p_evidence_type);
begin select * into r from public.cargo_releases where id=p_release_id for update;if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Access denied';end if;
 if r.status='CANCELLED' or t not in('POD_PHOTO','POD_DOCUMENT','RELEASE_SCAN','RELEASE_DOCUMENT') or (t in('POD_PHOTO','POD_DOCUMENT') and r.status<>'RELEASED') then raise exception 'Evidence type is not valid for this release stage';end if;
 if not public.nodara_cr_evidence_exists(r.id,p_file_path) or nullif(btrim(p_file_name),'') is null then raise exception 'Upload an evidence file to this release first';end if;
 select id into e from public.cargo_release_evidence where cargo_release_id=r.id and file_path=p_file_path;if found then return e;end if;
 insert into public.cargo_release_evidence(organization_id,cargo_release_id,evidence_type,file_path,file_name,mime_type,metadata,created_by) values(r.organization_id,r.id,t,p_file_path,p_file_name,p_mime_type,coalesce(p_metadata,'{}'),auth.uid()) returning id into e;
 perform public.nodara_cr_event(r.id,'EVIDENCE_ADDED','Release evidence uploaded',jsonb_build_object('evidence_id',e,'type',t));return e;
end $$;
create or replace function public.nodara_cr_assert_ready(p_id uuid)
returns void language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;
begin r:=public.nodara_cr_lock_open(p_id);perform public.nodara_cr_assert_picked(r.id);
 if r.customer_id is null or r.arrived_at is null or r.pickup_verified_at is null or r.signed_at is null or r.signature_evidence_id is null or nullif(btrim(r.driver_name),'') is null or (nullif(btrim(r.vehicle_reference),'') is null and nullif(btrim(r.license_plate),'') is null) then raise exception 'Customer, verified pickup and recipient signature are required';end if;
 if exists(select 1 from public.cargo_release_lines where cargo_release_id=r.id and (staged_at is null or pick_status<>'STAGED')) then raise exception 'Stage all picked cargo first';end if;
 if not exists(select 1 from public.cargo_release_evidence e where e.id=r.signature_evidence_id and e.organization_id=r.organization_id and e.cargo_release_id=r.id and e.evidence_type='RELEASE_SIGNATURE' and public.nodara_cr_evidence_exists(r.id,e.file_path)) then raise exception 'The verified signature evidence is missing';end if;
end $$;
revoke all on function public.nodara_cr_assert_ready(uuid) from public,anon,authenticated;
CREATE OR REPLACE FUNCTION public.confirm_cargo_release(p_release_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$ declare v_org uuid;l record;c cargo_units%rowtype;remaining numeric;v_ftz boolean;v_post jsonb; v_position record;v_release_customer uuid; begin select r.organization_id,r.customer_id into v_org,v_release_customer from cargo_releases r join organization_members om on om.organization_id=r.organization_id where r.id=p_release_id and om.user_id=auth.uid() limit 1; if v_org is null then raise exception 'Cargo release not found'; end if; perform 1 from cargo_releases where id=p_release_id and organization_id=v_org for update; if exists(select 1 from cargo_releases where id=p_release_id and status='RELEASED') then return jsonb_build_object('id',p_release_id,'status','RELEASED','existing',true); end if; perform public.nodara_cr_assert_ready(p_release_id); select exists(select 1 from cargo_release_lines rl join cargo_units cu on cu.id=rl.cargo_unit_id join ftz_inventory_identity_cargo ic on ic.cargo_object_id=cu.cargo_object_id where rl.cargo_release_id=p_release_id) into v_ftz; if v_ftz and not exists(select 1 from ftz_dispositions d where d.cargo_release_id=p_release_id and d.status='AUTHORIZED') then raise exception 'FTZ authorization is required before physical release'; end if; if not exists(select 1 from cargo_release_lines where cargo_release_id=p_release_id) then raise exception 'Cargo release has no lines'; end if; for l in select * from cargo_release_lines where cargo_release_id=p_release_id order by cargo_unit_id,id loop if l.cargo_unit_id is null or l.requested_quantity is null or l.requested_quantity<=0 then raise exception 'Cargo release line is invalid'; end if; select * into c from cargo_units where id=l.cargo_unit_id and organization_id=v_org for update; if not found then raise exception 'Cargo unit not found'; end if; select * into v_position from nodara_inventory_positions(v_org,null,null,null,c.id);
 if not found then raise exception 'Select inventory-bearing cargo';end if;
 if v_release_customer is not null and v_position.owner_id is distinct from v_release_customer then raise exception 'Cargo belongs to another customer';end if;
 if upper(trim(coalesce(l.uom,c.uom)))<>upper(trim(c.uom)) then raise exception 'Release unit must match cargo stock unit';end if;
 if v_position.regulatory_state='FTZ_POSTED' then if not v_ftz or v_position.stock_state<>'REGULATORY' then raise exception 'FTZ stock needs authorization and review';end if;
 elsif v_position.regulatory_state<>'GENERAL' or v_position.stock_state not in ('AVAILABLE','PARTIAL','ALLOCATED') then raise exception 'Cargo requires review before release: %',v_position.review_reason;end if; if coalesce((c.metadata->>'inventory_hold')::boolean,false)=true then raise exception 'Cargo is on hold and cannot be released'; end if; if upper(coalesce(c.status::text,'')) in ('RELEASED','SHIPPED','DELETED','VOID','CANCELLED') then raise exception 'Cargo unit is not available'; end if; if l.requested_quantity>coalesce(c.quantity,0) then raise exception 'Requested quantity exceeds available cargo'; end if; update cargo_release_lines set release_source_warehouse_location_id=c.warehouse_location_id,release_inventory_item_id=c.inventory_item_id,release_lot_number=c.lot_number where id=l.id; remaining:=coalesce(c.quantity,0)-l.requested_quantity; if c.inventory_item_id is not null then update inventory_balances set quantity_base=quantity_base-l.requested_quantity,updated_at=now() where organization_id=v_org and inventory_item_id=c.inventory_item_id and warehouse_location_id is not distinct from c.warehouse_location_id and lot_number is not distinct from c.lot_number and quantity_base>=l.requested_quantity; if not found then raise exception 'Inventory balance is missing or insufficient for this release'; end if; delete from inventory_balances where organization_id=v_org and inventory_item_id=c.inventory_item_id and warehouse_location_id is not distinct from c.warehouse_location_id and lot_number is not distinct from c.lot_number and quantity_base<=0 and quantity_reserved<=0; end if; if remaining=0 then update cargo_units set quantity=0,status='released'::cargo_status,warehouse_location_id=null,updated_at=now() where id=c.id; else update cargo_units set quantity=remaining,updated_at=now() where id=c.id; end if;
 insert into cargo_events(organization_id,cargo_object_id,event_type,transaction_type,transaction_id,quantity,performed_by,metadata)
 values(v_org,c.id,'INVENTORY_RELEASED','CARGO_RELEASE',p_release_id,l.requested_quantity,auth.uid(),jsonb_build_object('uom',c.uom,'quantity_before',c.quantity,'quantity_after',remaining,'from_location_id',c.warehouse_location_id));
 end loop; update cargo_releases set status='RELEASED',confirmed_at=now(),released_by=auth.uid(),release_stage='POD',release_checked_at=now(),updated_at=now() where id=p_release_id and organization_id=v_org; if v_ftz then v_post:=nodara_post_ftz_cargo_release(p_release_id); end if; update public.cargo_assignments set status='COMPLETED',updated_at=now() where organization_id=v_org and transaction_type='CARGO_RELEASE' and transaction_id=p_release_id; perform public.nodara_cr_event(p_release_id,'RELEASED','Physical custody released',jsonb_build_object('ftz_posted',v_ftz)); return jsonb_build_object('id',p_release_id,'status','RELEASED','ftz_posted',v_ftz); end $function$;

create or replace function public.nodara_complete_cargo_release_pod(p_release_id uuid,p_recipient_name text default null,p_recipient_company text default null,p_notes text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;
begin select * into r from public.cargo_releases where id=p_release_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Cargo release access denied';end if;
 if r.status<>'RELEASED' or r.confirmed_at is null then raise exception 'Confirm physical release first';end if;
 if r.pod_status='COMPLETE' then return jsonb_build_object('id',r.id,'pod_status','COMPLETE','existing',true);end if;
 if not exists(select 1 from public.cargo_release_evidence e where e.cargo_release_id=r.id and (e.id=r.signature_evidence_id or e.evidence_type in('POD_DOCUMENT','POD_PHOTO')) and public.nodara_cr_evidence_exists(r.id,e.file_path)) then raise exception 'Valid handoff or delivery evidence is required';end if;
 update public.cargo_releases set pod_recipient_name=coalesce(nullif(btrim(p_recipient_name),''),r.signed_by_name),pod_recipient_company=coalesce(nullif(btrim(p_recipient_company),''),r.signed_by_company),pod_notes=nullif(btrim(p_notes),''),pod_status='COMPLETE',pod_completed_at=now(),pod_completed_by=auth.uid(),release_stage='POD',updated_at=now() where id=r.id;
 perform public.nodara_cr_event(r.id,'POD_COMPLETE','Proof of handoff/delivery completed','{}');return jsonb_build_object('id',r.id,'pod_status','COMPLETE');
end $$;
create or replace function public.nodara_complete_cargo_release_pod(p_release_id uuid)
returns jsonb language sql security definer set search_path='' as $$select public.nodara_complete_cargo_release_pod(p_release_id,null::text,null::text,null::text)$$;
create or replace function public.nodara_cr_cancel(p_id uuid,p_reason text,p_return_confirmed boolean default false)
returns void language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;
begin r:=public.nodara_cr_lock_open(p_id);if nullif(btrim(p_reason),'') is null then raise exception 'Cancellation reason is required';end if;
 if (r.signed_at is not null or exists(select 1 from public.cargo_release_lines where cargo_release_id=r.id and (coalesce(picked_quantity,0)>0 or staged_at is not null))) and not coalesce(p_return_confirmed,false) then raise exception 'Confirm that all picked/staged cargo was returned to its warehouse location before cancelling';end if;
 update public.cargo_release_pick_events set reversed_at=now(),reversed_by=auth.uid(),reversal_reason='Cancellation: '||btrim(p_reason) where cargo_release_id=r.id and reversed_at is null;
 update public.cargo_release_lines set picked_quantity=0,pick_status='PENDING',staged_at=null,staged_by=null where cargo_release_id=r.id;
 update public.ftz_dispositions set status='CANCELLED',updated_at=now() where cargo_release_id=r.id and status='AUTHORIZED';
 update public.cargo_assignments set status='CANCELLED',updated_at=now() where organization_id=r.organization_id and transaction_type='CARGO_RELEASE' and transaction_id=r.id;
 update public.cargo_releases set status='CANCELLED',cancelled_at=now(),cancelled_by=auth.uid(),cancellation_reason=btrim(p_reason),updated_at=now() where id=r.id;
 perform public.nodara_cr_event(r.id,'CANCELLED','Cargo release cancelled; reservations cleared',jsonb_build_object('reason',p_reason,'return_confirmed',p_return_confirmed));end $$;
create or replace function public.reset_delete_cargo_releases(p_release_ids uuid[])
returns jsonb language plpgsql security definer set search_path='' as $$
declare v uuid;r public.cargo_releases;n int:=0;
begin if coalesce(cardinality(p_release_ids),0) not between 1 and 100 then raise exception 'Select up to 100 empty drafts';end if;
 foreach v in array p_release_ids loop
 r:=public.nodara_cr_lock_open(v);
 if r.status<>'DRAFT' or r.arrived_at is not null or r.signed_at is not null or exists(select 1 from public.cargo_release_lines where cargo_release_id=v) or exists(select 1 from public.cargo_release_evidence where cargo_release_id=v) or exists(select 1 from public.ftz_dispositions where cargo_release_id=v) then raise exception 'Only empty, unexecuted drafts can be deleted. Cancel an allocated release; never delete posted history';end if;
 delete from public.cargo_releases where id=v and organization_id=r.organization_id;n:=n+1;
 end loop;return jsonb_build_object('deleted',n);
end $$;
-- Restrictive policies preserve other existing bucket workflows while protecting CR paths and uploaded registered evidence.
create policy cr_evidence_storage_tenant on storage.objects as restrictive for all to authenticated
 using(bucket_id<>'nodara-evidence' or split_part(name,'/',2)<>'cargo-releases' or exists(select 1 from public.cargo_releases r where r.organization_id::text=split_part(name,'/',1) and r.id::text=split_part(name,'/',3) and public.nodara_is_org_member(r.organization_id)))
 with check(bucket_id<>'nodara-evidence' or split_part(name,'/',2)<>'cargo-releases' or exists(select 1 from public.cargo_releases r where r.organization_id::text=split_part(name,'/',1) and r.id::text=split_part(name,'/',3) and r.status<>'CANCELLED' and public.nodara_is_org_member(r.organization_id)));
create policy cr_evidence_storage_no_delete on storage.objects as restrictive for delete to authenticated using(bucket_id<>'nodara-evidence' or split_part(name,'/',2)<>'cargo-releases' or not exists(select 1 from public.cargo_release_evidence e where e.file_path=name));
create policy cr_evidence_storage_no_replace on storage.objects as restrictive for update to authenticated using(bucket_id<>'nodara-evidence' or split_part(name,'/',2)<>'cargo-releases' or not exists(select 1 from public.cargo_release_evidence e where e.file_path=name)) with check(bucket_id<>'nodara-evidence' or split_part(name,'/',2)<>'cargo-releases' or not exists(select 1 from public.cargo_release_evidence e where e.file_path=name));
-- Prevent anonymous calls and keep direct table changes isolated to authorised RPCs.
revoke execute on function public.create_cargo_release_with_lines(uuid,text,timestamptz,text,text,text,text,jsonb),public.confirm_cargo_release(uuid),public.nodara_stage_cargo_release(uuid),public.nodara_update_cargo_release_pickup(uuid,timestamptz,text,text,text,text,text,boolean),public.nodara_capture_cargo_release_signature(uuid,text,text,text,text,text),public.nodara_register_cargo_release_evidence(uuid,text,text,text,text,jsonb),public.nodara_complete_cargo_release_pod(uuid),public.nodara_complete_cargo_release_pod(uuid,text,text,text),public.reset_delete_cargo_releases(uuid[]),public.add_cargo_release_line(uuid,uuid,numeric,text),public.update_cargo_release_line_allocation(uuid,numeric),public.remove_cargo_release_line_allocation(uuid),public.record_cargo_release_pick(uuid,numeric,text,text),public.record_cargo_release_label_pick(uuid,text),public.reverse_cargo_release_pick(uuid,text),public.nodara_link_release_to_source_receipts(uuid),public.nodara_cr_create_draft(uuid,uuid,uuid,text),public.nodara_cr_set_header(uuid,jsonb),public.nodara_cr_allocate_batch(uuid,jsonb),public.nodara_cr_set_exception(uuid,text),public.nodara_cr_reopen_preparation(uuid,text),public.nodara_cr_cancel(uuid,text,boolean) from public,anon;
grant execute on function public.create_cargo_release_with_lines(uuid,text,timestamptz,text,text,text,text,jsonb),public.confirm_cargo_release(uuid),public.nodara_stage_cargo_release(uuid),public.nodara_update_cargo_release_pickup(uuid,timestamptz,text,text,text,text,text,boolean),public.nodara_capture_cargo_release_signature(uuid,text,text,text,text,text),public.nodara_register_cargo_release_evidence(uuid,text,text,text,text,jsonb),public.nodara_complete_cargo_release_pod(uuid),public.nodara_complete_cargo_release_pod(uuid,text,text,text),public.reset_delete_cargo_releases(uuid[]),public.add_cargo_release_line(uuid,uuid,numeric,text),public.update_cargo_release_line_allocation(uuid,numeric),public.remove_cargo_release_line_allocation(uuid),public.record_cargo_release_pick(uuid,numeric,text,text),public.record_cargo_release_label_pick(uuid,text),public.reverse_cargo_release_pick(uuid,text),public.nodara_link_release_to_source_receipts(uuid),public.nodara_cr_create_draft(uuid,uuid,uuid,text),public.nodara_cr_set_header(uuid,jsonb),public.nodara_cr_allocate_batch(uuid,jsonb),public.nodara_cr_set_exception(uuid,text),public.nodara_cr_reopen_preparation(uuid,text),public.nodara_cr_cancel(uuid,text,boolean) to authenticated;
revoke execute on function public.guard_cargo_release_line_allocation(),public.nodara_sync_cr_journey_trigger(),public.set_cargo_release_line_organization(),public.nodara_number_cargo_release() from public,anon,authenticated;

-- Fast register page aggregates quantities separately by UOM (no incompatible summing).
create or replace function public.nodara_cr_page(p_org uuid,p_query text default null,p_status text default null,p_offset int default 0,p_limit int default 50)
returns jsonb language sql stable security invoker set search_path='' as $$
 with base as materialized(select r.id,r.release_number,r.status,r.reference,r.scheduled_at,r.created_at,r.pod_status,r.arrived_at,r.signed_at,r.customer_id,e.name customer from public.cargo_releases r left join public.entities e on e.id=r.customer_id and e.organization_id=r.organization_id where r.organization_id=p_org and public.nodara_is_org_member(p_org) and auth.uid() is not null and (nullif(btrim(p_query),'') is null or strpos(lower(concat_ws(' ',r.release_number,r.reference,e.name)),lower(btrim(p_query)))>0)), f as materialized(select * from base where nullif(p_status,'') is null or status=p_status), page as materialized(select * from f order by created_at desc,id offset greatest(0,p_offset) limit least(100,greatest(1,p_limit))), u as (select l.cargo_release_id,upper(trim(coalesce(l.uom,'EA'))) uom,sum(l.requested_quantity) allocated,sum(coalesce(l.picked_quantity,0)) picked,count(*) lines from public.cargo_release_lines l join page p on p.id=l.cargo_release_id and l.organization_id=p_org group by l.cargo_release_id,upper(trim(coalesce(l.uom,'EA')))), agg as (select cargo_release_id,jsonb_agg(to_jsonb(u)-'cargo_release_id' order by uom) units,sum(lines) line_count from u group by cargo_release_id), data as (select p.*,coalesce(a.units,'[]') units,coalesce(a.line_count,0) line_count from page p left join agg a on a.cargo_release_id=p.id)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(d) order by created_at desc,id) from data d),'[]'),'total',(select count(*) from f),'counts',coalesce((select jsonb_object_agg(status,n) from(select status,count(*) n from base group by status)x),'{}'));
$$;
revoke all on function public.nodara_cr_page(uuid,text,text,int,int) from public,anon;
grant execute on function public.nodara_cr_page(uuid,text,text,int,int) to authenticated;

-- Contextual work items use the existing shared Inbox/task system (not a second task database).
create or replace function public.nodara_cr_create_task(p_release_id uuid,p_request_id uuid,p_title text,p_next_action text,p_due_at timestamptz default null,p_owner_name text default null,p_assignee uuid default null)
returns uuid language plpgsql security invoker set search_path='' as $$
declare r public.cargo_releases;t public.operations_requests;customer text;
begin select * into r from public.cargo_releases where id=p_release_id;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) or p_request_id is null then raise exception 'Release access denied';end if;
 if nullif(btrim(p_title),'') is null or length(p_title)>250 or length(coalesce(p_next_action,''))>2000 then raise exception 'Enter a valid task title and next action';end if;
 select name into customer from public.entities where id=r.customer_id and organization_id=r.organization_id;
 t:=public.nodara_create_operations_request(r.organization_id,jsonb_build_object('request_type','WAREHOUSE_RELEASE','task_only',true,'title',btrim(p_title),'description','Cargo Release '||r.release_number,'customer_id',r.customer_id,'customer_name',customer,'next_action',coalesce(p_next_action,''),'owner_name',coalesce(p_owner_name,''),'due_at',p_due_at,'linked_record_id',r.id,'linked_record_kind','cargo_releases','billing_requirement','UNDECIDED'),p_request_id,null);
 if not exists(select 1 from public.operations_request_transactions where organization_id=r.organization_id and request_id=t.id and cargo_release_id=r.id) then raise exception 'Task request belongs to another record';end if;
 if p_assignee is not null then if not exists(select 1 from public.organization_members where organization_id=r.organization_id and user_id=p_assignee) then raise exception 'Choose a workspace team member';end if;update public.operations_requests set assignee_user_id=p_assignee where id=t.id and organization_id=r.organization_id;end if;return t.id;
end $$;
revoke all on function public.nodara_cr_create_task(uuid,uuid,text,text,timestamptz,text,uuid) from public,anon;
grant execute on function public.nodara_cr_create_task(uuid,uuid,text,text,timestamptz,text,uuid) to authenticated;

