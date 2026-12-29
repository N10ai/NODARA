
-- Domain-specific acknowledgement, separate from the actual inventory owner.
create table public.cr_customer_overrides (
 id uuid primary key default gen_random_uuid(), organization_id uuid not null references public.organizations(id),
 cargo_release_id uuid not null references public.cargo_releases(id) on delete cascade,
 cargo_unit_id uuid not null references public.cargo_units(id) on delete cascade,
 release_customer_id uuid not null, stock_owner_id uuid not null, approved_by uuid not null, approved_at timestamptz not null default now(),
 unique(cargo_release_id,cargo_unit_id,release_customer_id,stock_owner_id)
);
alter table public.cr_customer_overrides enable row level security;
revoke all on public.cr_customer_overrides from public,anon,authenticated;
grant select on public.cr_customer_overrides to authenticated;
create policy cr_customer_overrides_read on public.cr_customer_overrides for select to authenticated using(auth.uid() is not null and public.nodara_is_org_member(organization_id));
create index cr_customer_overrides_cargo_idx on public.cr_customer_overrides(cargo_unit_id);
create or replace function public.nodara_cr_owner_override_ok(p_release uuid,p_cargo uuid,p_customer uuid,p_owner uuid)
returns boolean language sql stable security invoker set search_path='' as $$
 select exists(select 1 from public.cr_customer_overrides a join public.cargo_releases r on r.id=a.cargo_release_id and r.organization_id=a.organization_id
 where a.cargo_release_id=p_release and a.cargo_unit_id=p_cargo and a.release_customer_id=p_customer and a.stock_owner_id=p_owner and r.customer_id=p_customer)
$$;
revoke all on function public.nodara_cr_owner_override_ok(uuid,uuid,uuid,uuid) from public,anon,authenticated;
CREATE OR REPLACE FUNCTION public.nodara_cr_create_draft(p_org uuid, p_request uuid, p_customer uuid, p_reference text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v uuid;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_org) or p_request is null or (p_customer is not null and not exists(select 1 from public.entities where id=p_customer and organization_id=p_org)) then raise exception 'Select a valid customer in this workspace';end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_org::text||':cr:'||p_request::text,0));
 select id into v from public.cargo_releases where organization_id=p_org and client_request_id=p_request;
 if found then if not exists(select 1 from public.cargo_releases where id=v and (p_customer is null or customer_id is not distinct from p_customer)) then raise exception 'Creation request was used for a different customer';end if;return v;end if;
 insert into public.cargo_releases(organization_id,client_request_id,release_number,customer_id,reference,status,created_by) values(p_org,p_request,'',p_customer,nullif(btrim(p_reference),''),'DRAFT',auth.uid()) returning id into v;
 perform public.nodara_cr_event(v,'CREATED','Draft cargo release created','{}');return v;
end $function$;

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
 -- A previously located, processed general item can be received at the moment of its first reservation.
 if tg_op='INSERT' then
  perform public.nodara_post_located_stock(v_org,c.id,new.cargo_release_id);
  select * into c from cargo_units where id=c.id;
 end if;
 select * into v_position from public.nodara_inventory_positions(v_org,null,null,null,c.id);
 if not found then raise exception 'Select an inventory-bearing cargo level, not packaging';end if;
 if v_customer is not null and v_position.owner_id is distinct from v_customer and (v_position.regulatory_state<>'GENERAL' or not public.nodara_cr_owner_override_ok(new.cargo_release_id,c.id,v_customer,v_position.owner_id)) then raise exception 'Cargo belongs to another customer. Confirm the customer mismatch in Load cargo.';end if;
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

CREATE OR REPLACE FUNCTION public.nodara_post_located_stock(p_org uuid, p_cargo uuid, p_release uuid DEFAULT NULL::uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c public.cargo_units; w public.warehouse_receipts; own uuid; anc uuid[]; loc uuid;root uuid;posted uuid;
begin
 if auth.uid() is null or not public.is_org_member(p_org) then raise exception 'Workspace access required';end if;
 if not public.nodara_located_stock_ready(p_org,p_cargo) then return false;end if;
 select * into c from public.cargo_units where id=p_cargo and organization_id=p_org for update;
 if not found then return false;end if;
 select * into w from public.warehouse_receipts where organization_id=p_org and job_id=c.job_id order by (id::text=coalesce(c.metadata->>'warehouse_receipt_id','')) desc,created_at desc,id limit 1 for update;
 if not found then return false;end if;
 select customer_id into own from public.jobs where id=c.job_id and organization_id=p_org;
 if p_release is not null and not exists(select 1 from public.cargo_releases r where r.id=p_release and r.organization_id=p_org and (r.customer_id=own or public.nodara_cr_owner_override_ok(r.id,c.id,r.customer_id,own))) then return false;end if;
 if not public.nodara_located_stock_ready(p_org,c.id) then return false;end if;
 root:=public.nodara_cargo_root(c.id);
 select coalesce(warehouse_location_id,current_location_id) into loc from public.cargo_units where id=root;
 with recursive a(id,parent_id,path) as (select id,parent_id,array[id] from public.cargo_units where id=c.id union all select p.id,p.parent_id,a.path||p.id from a join public.cargo_units p on p.id=a.parent_id and p.organization_id=p_org where cardinality(a.path)<32 and not p.id=any(a.path))
 select array_agg(id) into anc from a;
 update public.cargo_units set warehouse_location_id=loc,current_location_id=null,metadata=coalesce(metadata,'{}')||jsonb_build_object('inventory_control_level','INVENTORY','editor_draft',false),updated_at=now() where id=c.id;
 insert into public.cr_express_receipts(cargo_unit_id,organization_id,warehouse_receipt_id,customer_id,release_id,quantity,uom,ancestor_ids,verified_by)
 values(c.id,p_org,w.id,own,p_release,c.quantity,c.uom,anc,auth.uid());
 insert into public.cargo_events(organization_id,cargo_object_id,event_type,transaction_type,transaction_id,quantity,performed_by,notes,metadata)
 values(p_org,c.id,'INVENTORY_RECEIVED','WAREHOUSE_RECEIPT',w.id,c.quantity,auth.uid(),w.receipt_number,jsonb_build_object('uom',c.uom,'quantity_before',0,'quantity_after',c.quantity,'location_id',loc,'receipt_mode','PUTAWAY','release_id',p_release))
 on conflict (organization_id,cargo_object_id,transaction_id) where event_type='INVENTORY_RECEIVED' do nothing returning id into posted;
 if posted is null then raise exception 'Stock was already posted; refresh and retry';end if;
 if c.inventory_item_id is not null then
  insert into public.inventory_balances(organization_id,inventory_item_id,warehouse_location_id,lot_number,quantity_base,quantity_reserved)
  values(p_org,c.inventory_item_id,loc,c.lot_number,c.quantity,0)
  on conflict(organization_id,inventory_item_id,warehouse_location_id,lot_number) do update set quantity_base=public.inventory_balances.quantity_base+excluded.quantity_base,updated_at=now();
 end if;
 update public.warehouse_receipts set received_at=coalesce(received_at,now()) where id=w.id;
 insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id)
 values(p_org,w.job_id,w.id,'EXPRESS_STOCK_VERIFIED',jsonb_build_object('source','PUTAWAY','release_id',p_release,'lines',jsonb_build_array(jsonb_build_object('cargo_unit_id',c.id,'quantity',c.quantity,'uom',c.uom))),auth.uid());
 return true;
end $function$;

CREATE OR REPLACE FUNCTION public.nodara_cr_allocate_batch(p_id uuid, p_lines jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r public.cargo_releases;x jsonb;c uuid;q numeric;l public.cargo_release_lines%rowtype;n int:=0; pos record; first_owner uuid; owner_count integer;
begin r:=public.nodara_cr_lock_open(p_id);perform public.nodara_cr_assert_preparation(p_id);
 if jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 500 then raise exception 'Select 1 to 500 cargo lines';end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j(item) group by j.item->>'cargo_unit_id' having count(*)>1) then raise exception 'Duplicate cargo positions';end if;
 -- Assign the release customer from the first loaded receipt if no customer was entered.
 if r.customer_id is null then
  select j.customer_id into first_owner from jsonb_array_elements(p_lines) with ordinality sel(item, ord)
   join public.cargo_units u on u.id=(sel.item->>'cargo_unit_id')::uuid and u.organization_id=r.organization_id join public.jobs j on j.id=u.job_id and j.organization_id=r.organization_id where j.customer_id is not null order by sel.ord limit 1;
  if first_owner is null then raise exception 'Choose a customer or load cargo from a receipt with a customer';end if;
  perform public.nodara_cr_set_header(p_id,jsonb_build_object('customer_id',first_owner));
  select * into r from public.cargo_releases where id=p_id;
 end if;
 for x in select value from jsonb_array_elements(p_lines) order by value->>'cargo_unit_id' loop
  c:=(x->>'cargo_unit_id')::uuid;q:=(x->>'quantity')::numeric;
  if q is null or q<=0 or q::text in('NaN','Infinity','-Infinity') then raise exception 'Enter a positive finite quantity';end if;
  select * into pos from public.nodara_inventory_positions(r.organization_id,null,null,null,c);
  if not found then raise exception 'Cargo is not an inventory position in this workspace';end if;
  if pos.owner_id is distinct from r.customer_id then
   if pos.regulatory_state<>'GENERAL' or pos.owner_id is null then raise exception 'Regulated or unidentified stock must be assigned to its actual owner';end if;
   if coalesce((x->>'acknowledge_customer_mismatch')::boolean,false) is distinct from true then raise exception 'This cargo belongs to a different customer. Confirm the mismatch to load it.';end if;
   insert into public.cr_customer_overrides(organization_id,cargo_release_id,cargo_unit_id,release_customer_id,stock_owner_id,approved_by)
   values(r.organization_id,r.id,c,r.customer_id,pos.owner_id,auth.uid())
   on conflict(cargo_release_id,cargo_unit_id,release_customer_id,stock_owner_id) do nothing;
   perform public.nodara_cr_event(p_id,'CUSTOMER_MISMATCH_OVERRIDE','Operator approved loading cargo belonging to another customer',jsonb_build_object('cargo_unit_id',c,'stock_owner_id',pos.owner_id,'release_customer_id',r.customer_id,'quantity',q));
  end if;
  select * into l from public.cargo_release_lines where cargo_release_id=p_id and cargo_unit_id=c for update;
  if found then update public.cargo_release_lines set requested_quantity=case when coalesce(x->>'mode','add')='set' then q else requested_quantity+q end where id=l.id;
  else insert into public.cargo_release_lines(cargo_release_id,cargo_unit_id,requested_quantity,uom) values(p_id,c,q,nullif(x->>'uom',''));end if;
  n:=n+1;
 end loop;
 perform public.nodara_cr_sync_state(p_id);perform public.nodara_cr_event(p_id,'ALLOCATION','Cargo allocation updated',jsonb_build_object('lines',n));
 return jsonb_build_object('count',n);
end $function$;

CREATE OR REPLACE FUNCTION public.nodara_cr_post_release_internal(p_release_id uuid,p_quick boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$ declare v_org uuid;l record;c cargo_units%rowtype;remaining numeric;v_ftz boolean;v_post jsonb; v_position record;v_release_customer uuid; begin select r.organization_id,r.customer_id into v_org,v_release_customer from cargo_releases r join organization_members om on om.organization_id=r.organization_id where r.id=p_release_id and om.user_id=auth.uid() limit 1; if v_org is null then raise exception 'Cargo release not found'; end if; perform 1 from cargo_releases where id=p_release_id and organization_id=v_org for update; if exists(select 1 from cargo_releases where id=p_release_id and status='RELEASED') then return jsonb_build_object('id',p_release_id,'status','RELEASED','existing',true); end if; if p_quick then perform public.nodara_cr_assert_picked(p_release_id); else perform public.nodara_cr_assert_ready(p_release_id);end if; select exists(select 1 from cargo_release_lines rl join cargo_units cu on cu.id=rl.cargo_unit_id join ftz_inventory_identity_cargo ic on ic.cargo_object_id=cu.cargo_object_id where rl.cargo_release_id=p_release_id) into v_ftz; if v_ftz and not exists(select 1 from ftz_dispositions d where d.cargo_release_id=p_release_id and d.status='AUTHORIZED') then raise exception 'FTZ authorization is required before physical release'; end if; if not exists(select 1 from cargo_release_lines where cargo_release_id=p_release_id) then raise exception 'Cargo release has no lines'; end if; for l in select * from cargo_release_lines where cargo_release_id=p_release_id order by cargo_unit_id,id loop if l.cargo_unit_id is null or l.requested_quantity is null or l.requested_quantity<=0 then raise exception 'Cargo release line is invalid'; end if; select * into c from cargo_units where id=l.cargo_unit_id and organization_id=v_org for update; if not found then raise exception 'Cargo unit not found'; end if; select * into v_position from nodara_inventory_positions(v_org,null,null,null,c.id);
 if not found then raise exception 'Select inventory-bearing cargo';end if;
 if v_release_customer is not null and v_position.owner_id is distinct from v_release_customer and (v_position.regulatory_state<>'GENERAL' or not public.nodara_cr_owner_override_ok(p_release_id,c.id,v_release_customer,v_position.owner_id)) then raise exception 'Customer mismatch is not approved';end if; if p_quick and v_position.regulatory_state<>'GENERAL' then raise exception 'Regulated cargo requires the full release workflow';end if;
 if upper(trim(coalesce(l.uom,c.uom)))<>upper(trim(c.uom)) then raise exception 'Release unit must match cargo stock unit';end if;
 if v_position.regulatory_state='FTZ_POSTED' then if not v_ftz or v_position.stock_state<>'REGULATORY' then raise exception 'FTZ stock needs authorization and review';end if;
 elsif v_position.regulatory_state<>'GENERAL' or v_position.stock_state not in ('AVAILABLE','PARTIAL','ALLOCATED') then raise exception 'Cargo requires review before release: %',v_position.review_reason;end if; if coalesce((c.metadata->>'inventory_hold')::boolean,false)=true then raise exception 'Cargo is on hold and cannot be released'; end if; if upper(coalesce(c.status::text,'')) in ('RELEASED','SHIPPED','DELETED','VOID','CANCELLED') then raise exception 'Cargo unit is not available'; end if; if l.requested_quantity>coalesce(c.quantity,0) then raise exception 'Requested quantity exceeds available cargo'; end if; update cargo_release_lines set release_source_warehouse_location_id=c.warehouse_location_id,release_inventory_item_id=c.inventory_item_id,release_lot_number=c.lot_number where id=l.id; remaining:=coalesce(c.quantity,0)-l.requested_quantity; if c.inventory_item_id is not null then update inventory_balances set quantity_base=quantity_base-l.requested_quantity,updated_at=now() where organization_id=v_org and inventory_item_id=c.inventory_item_id and warehouse_location_id is not distinct from c.warehouse_location_id and lot_number is not distinct from c.lot_number and quantity_base>=l.requested_quantity; if not found then raise exception 'Inventory balance is missing or insufficient for this release'; end if; delete from inventory_balances where organization_id=v_org and inventory_item_id=c.inventory_item_id and warehouse_location_id is not distinct from c.warehouse_location_id and lot_number is not distinct from c.lot_number and quantity_base<=0 and quantity_reserved<=0; end if; if remaining=0 then update cargo_units set quantity=0,status='released'::cargo_status,warehouse_location_id=null,updated_at=now() where id=c.id; else update cargo_units set quantity=remaining,updated_at=now() where id=c.id; end if;
 insert into cargo_events(organization_id,cargo_object_id,event_type,transaction_type,transaction_id,quantity,performed_by,metadata)
 values(v_org,c.id,'INVENTORY_RELEASED','CARGO_RELEASE',p_release_id,l.requested_quantity,auth.uid(),jsonb_build_object('uom',c.uom,'quantity_before',c.quantity,'quantity_after',remaining,'from_location_id',c.warehouse_location_id,'release_customer_id',v_release_customer,'stock_owner_id',v_position.owner_id,'quick_release',p_quick));
 end loop; update cargo_releases set status='RELEASED',confirmed_at=now(),released_by=auth.uid(),release_stage='POD',release_checked_at=now(),updated_at=now() where id=p_release_id and organization_id=v_org; if v_ftz then v_post:=nodara_post_ftz_cargo_release(p_release_id); end if; update public.cargo_assignments set status='COMPLETED',updated_at=now() where organization_id=v_org and transaction_type='CARGO_RELEASE' and transaction_id=p_release_id; perform public.nodara_cr_event(p_release_id,'RELEASED','Physical custody released',jsonb_build_object('ftz_posted',v_ftz,'quick_release',p_quick)); return jsonb_build_object('id',p_release_id,'status','RELEASED','ftz_posted',v_ftz); end $function$;

revoke all on function public.nodara_cr_post_release_internal(uuid,boolean) from public,anon,authenticated;
create or replace function public.confirm_cargo_release(p_release_id uuid)
returns jsonb language sql security definer set search_path='' as $$
 select public.nodara_cr_post_release_internal(p_release_id,false)
$$;
revoke all on function public.confirm_cargo_release(uuid) from public,anon;
grant execute on function public.confirm_cargo_release(uuid) to authenticated;

create or replace function public.nodara_cr_quick_release(p_id uuid,p_confirmed boolean,p_note text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases; l record; p record; remaining numeric;
begin
 select * into r from public.cargo_releases where id=p_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Release access denied';end if;
 if r.status='RELEASED' and r.confirmed_at is not null then return jsonb_build_object('id',p_id,'status','RELEASED','existing',true);end if;
 if coalesce(p_confirmed,false) is false then raise exception 'Confirm the cargo was physically handed over';end if;
 r:=public.nodara_cr_lock_open(p_id);
 if r.customer_id is null then raise exception 'Load cargo or choose a customer first';end if;
 if not exists(select 1 from public.cargo_release_lines where cargo_release_id=p_id) then raise exception 'Load cargo first';end if;
 if exists(select 1 from public.ftz_dispositions where cargo_release_id=p_id) or exists(select 1 from public.nodara_ftz_release_control(p_id) x where x.is_ftz) then raise exception 'FTZ cargo requires the full release workflow';end if;
 for l in select rl.*,c.track_individually,c.serial_number as cargo_serial from public.cargo_release_lines rl join public.cargo_units c on c.id=rl.cargo_unit_id and c.organization_id=r.organization_id where rl.cargo_release_id=p_id order by rl.cargo_unit_id for update of rl,c loop
  select * into p from public.nodara_inventory_positions(r.organization_id,null,null,null,l.cargo_unit_id);
  if not found or p.regulatory_state<>'GENERAL' or p.stock_state not in ('AVAILABLE','PARTIAL','ALLOCATED') then raise exception 'This cargo requires inventory or compliance review before release';end if;
  if l.track_individually or nullif(l.cargo_serial,'') is not null or l.pick_exception is not null then raise exception 'Serialized cargo or pick exceptions require the detailed picking workflow';end if;
  remaining:=l.requested_quantity-coalesce(l.picked_quantity,0);
  if remaining<0 then raise exception 'Pick quantity exceeds allocation';end if;
  if remaining>0 then perform public.nodara_cr_pick(l.id,remaining,'MANUAL',null,null);end if;
 end loop;
 perform public.nodara_cr_event(p_id,'QUICK_RELEASE_CONFIRMED','Operator confirmed physical handoff without mandatory dock or signature workflow',jsonb_build_object('note',nullif(btrim(p_note),''),'signature_on_file',r.signed_at is not null,'checkin_on_file',r.arrived_at is not null));
 return public.nodara_cr_post_release_internal(p_id,true);
end $$;
revoke all on function public.nodara_cr_quick_release(uuid,boolean,text) from public,anon;
grant execute on function public.nodara_cr_quick_release(uuid,boolean,text) to authenticated;

create or replace function public.nodara_cr_unload_cargo(p_id uuid,p_lines uuid[])
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases; idx uuid;n integer:=0;
begin
 r:=public.nodara_cr_lock_open(p_id);perform public.nodara_cr_assert_preparation(p_id);
 if coalesce(cardinality(p_lines),0) not between 1 and 500 then raise exception 'Choose 1 to 500 allocations';end if;
 for idx in select distinct unnest(p_lines) order by 1 loop
  if not exists(select 1 from public.cargo_release_lines where id=idx and cargo_release_id=r.id and organization_id=r.organization_id and coalesce(picked_quantity,0)=0 and staged_at is null) then raise exception 'Picked or staged cargo requires the physical return workflow';end if;
  perform public.remove_cargo_release_line_allocation(idx);n:=n+1;
 end loop;
 return jsonb_build_object('unloaded',n);
end $$;
revoke all on function public.nodara_cr_unload_cargo(uuid,uuid[]) from public,anon;
grant execute on function public.nodara_cr_unload_cargo(uuid,uuid[]) to authenticated;


create or replace function public.nodara_wr_requires_regulated_workflow(p_wr_id uuid)
returns boolean language sql stable security invoker set search_path='' as $$
 select exists(select 1 from public.warehouse_receipts w where w.id=p_wr_id and auth.uid() is not null and public.nodara_is_org_member(w.organization_id) and (
 exists(select 1 from public.ftz_admission_receipts f where f.warehouse_receipt_id=w.id and f.organization_id=w.organization_id)
 or upper(coalesce(nullif(w.compliance_details#>>'{regulatory,regime}',''),'UNSPECIFIED')) not in ('DOMESTIC','UNSPECIFIED')
 or nullif(w.compliance_details#>>'{customs,admission}','') is not null or nullif(w.compliance_details#>>'{customs,inbond}','') is not null or nullif(w.compliance_details#>>'{regulatory,bond_entry}','') is not null
 or exists(select 1 from public.cargo_units c left join public.warehouse_locations l on l.id=coalesce(c.warehouse_location_id,c.current_location_id) where c.organization_id=w.organization_id and c.job_id=w.job_id and (coalesce(l.ftz,false) or coalesce(l.bonded,false) or coalesce(l.restricted,false) or upper(coalesce(nullif(c.metadata#>>'{wr_details,regulatory,regime}',''),'UNSPECIFIED')) not in ('DOMESTIC','UNSPECIFIED') or nullif(c.metadata#>>'{wr_details,customs,admission}','') is not null or nullif(c.metadata#>>'{wr_details,customs,inbond}','') is not null or nullif(c.metadata#>>'{wr_details,regulatory,bond_entry}','') is not null))
 or exists(select 1 from public.cargo_units c join public.ftz_inventory_identity_cargo ic on ic.cargo_object_id=coalesce(c.cargo_object_id,c.id) and ic.organization_id=w.organization_id where c.organization_id=w.organization_id and c.job_id=w.job_id)
 or nullif(w.compliance_details#>>'{customs,zone_status}','') is not null
 or exists(select 1 from public.cargo_units c where c.organization_id=w.organization_id and c.job_id=w.job_id and nullif(c.metadata#>>'{wr_details,customs,zone_status}','') is not null)
 ))
$$;
revoke all on function public.nodara_wr_requires_regulated_workflow(uuid) from public,anon;
grant execute on function public.nodara_wr_requires_regulated_workflow(uuid) to authenticated;
CREATE OR REPLACE FUNCTION public.nodara_complete_receiving(p_wr_id uuid, p_transport_quantity numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare w public.warehouse_receipts%rowtype; l public.transport_receiving_links%rowtype; count_links integer; cumulative numeric; expected numeric; v_status text; v_regulated boolean; v_missing jsonb;
begin
 select * into w from public.warehouse_receipts where id=p_wr_id for update;
 if w.id is null or not public.is_org_member(w.organization_id) then raise exception 'Receipt access denied' using errcode='42501';end if;
 if w.completed_at is not null then return jsonb_build_object('completed',true,'existing',true);end if;
 if not exists(select 1 from public.jobs where id=w.job_id and organization_id=w.organization_id and customer_id is not null) then raise exception 'Choose the inventory customer';end if;
 v_regulated:=public.nodara_wr_requires_regulated_workflow(w.id);
 if v_regulated and (not exists(select 1 from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)='shipper' and nullif(trim(display_name),'') is not null)
 or not exists(select 1 from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)='consignee' and nullif(trim(display_name),'') is not null))
 then raise exception 'Regulated receiving requires shipper and consignee';end if;
 if not exists(select 1 from public.cargo_units where job_id=w.job_id and parent_id is null)
 or exists(select 1 from public.cargo_units where job_id=w.job_id and (processing_status is distinct from 'processed' or metadata->>'editor_draft'='true'
 or (parent_id is null and coalesce(current_location_id,warehouse_location_id) is null))) then
 raise exception 'Process all cargo and assign root cargo locations before completion';end if;
 if v_regulated and exists(select 1 from public.warehouse_visits where warehouse_receipt_id=w.id and direction='inbound' and time_in is not null and driver_id_verified is distinct from true) then
 raise exception 'Verify the checked-in driver ID before completion';end if;
 if exists(select 1 from public.operational_flags where warehouse_receipt_id=w.id and active and (v_regulated or severity::text='critical' or upper(flag_type) like '%HOLD%' or upper(flag_type) like '%CUSTOMS%' or upper(flag_type) like '%FTZ%' or upper(flag_type) like '%BONDED%')) then raise exception 'Resolve critical or compliance holds before completion';end if;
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
 perform public.nodara_post_receipt_stock(w.id);
 insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id) values(w.organization_id,w.job_id,w.id,'STEP_COMPLETED',jsonb_build_object('step_key','complete','transport_quantity',p_transport_quantity,'transport_state',v_status,'ordinary_receiving',not v_regulated,'shipper_recorded',exists(select 1 from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)='shipper'),'consignee_recorded',exists(select 1 from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)='consignee')),auth.uid());
 return jsonb_build_object('completed',true,'transport_state',v_status);
end $function$;
CREATE OR REPLACE FUNCTION public.nodara_located_stock_ready(p_org uuid, p_cargo uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
with recursive
 b as (
  select c.*,j.customer_id,w.id wr_id,w.status::text wr_status,w.completed_at,w.compliance_details,
   i.base_uom,coalesce(i.owner_entity_id,i.entity_id) master_owner
  from public.cargo_units c join public.jobs j on j.id=c.job_id and j.organization_id=c.organization_id
  left join public.inventory_items i on i.id=c.inventory_item_id and i.organization_id=c.organization_id
  join lateral (select w.* from public.warehouse_receipts w where w.organization_id=c.organization_id and w.job_id=c.job_id order by (w.id::text=coalesce(c.metadata->>'warehouse_receipt_id','')) desc,w.created_at desc,w.id limit 1) w on true
  where c.id=p_cargo and c.organization_id=p_org and auth.uid() is not null and public.is_org_member(p_org)
 ),
 a as (
  select c.id,c.parent_id,c.organization_id,c.job_id,c.metadata,c.inventory_item_id,c.status::text state,c.processing_status,c.warehouse_location_id,c.current_location_id,c.cargo_object_id,0 depth,array[c.id] path from b c
  union all select c.id,c.parent_id,c.organization_id,c.job_id,c.metadata,c.inventory_item_id,c.status::text,c.processing_status,c.warehouse_location_id,c.current_location_id,c.cargo_object_id,a.depth+1,a.path||c.id
  from a join public.cargo_units c on c.id=a.parent_id and c.organization_id=a.organization_id and c.job_id=a.job_id
  where cardinality(a.path)<32 and not c.id=any(a.path)
 ),
 root as (select a.*,coalesce(a.warehouse_location_id,a.current_location_id) loc from a where parent_id is null),
 tree as (
  select c.id,c.parent_id,c.metadata,c.cargo_object_id,c.inventory_item_id,c.status::text state,array[c.id] path
  from root r join public.cargo_units c on c.id=r.id
  union all select c.id,c.parent_id,c.metadata,c.cargo_object_id,c.inventory_item_id,c.status::text,t.path||c.id
  from tree t join public.cargo_units c on c.parent_id=t.id and c.organization_id=p_org where cardinality(t.path)<32 and not c.id=any(t.path)
 )
 select exists(
 select 1 from b join root r on true join public.warehouse_locations l on l.id=r.loc and l.organization_id=p_org
 where b.wr_status='receiving' and b.completed_at is null and b.customer_id is not null
 and b.quantity>0 and b.quantity::text not in('NaN','Infinity','-Infinity') and nullif(btrim(b.uom),'') is not null
 and b.status::text in ('received','stored') and b.processing_status='processed'
 and coalesce(b.metadata->>'inventory_control_level','UNSPECIFIED')<>'PACKAGING'
 and (b.metadata->>'inventory_control_level'='INVENTORY' or not exists(select 1 from public.cargo_units c where c.parent_id=b.id and c.organization_id=p_org and c.quantity>0))
 and (b.inventory_item_id is null or (upper(btrim(b.base_uom))=upper(btrim(b.uom)) and (b.master_owner is null or b.master_owner=b.customer_id)))
 and (not coalesce(b.track_individually,false) and nullif(btrim(b.serial_number),'') is null or b.quantity=1 and nullif(btrim(b.serial_number),'') is not null)
 and (nullif(b.metadata#>>'{wr_details,stock,expires_on}','') is null or public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,expires_on}')>=current_date)
 and (nullif(b.metadata#>>'{wr_details,stock,manufactured_on}','') is null or public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,manufactured_on}') is not null)
 and (public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,manufactured_on}') is null or public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,expires_on}') is null or public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,manufactured_on}')<=public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,expires_on}'))
 and l.active and l.picking_enabled and not coalesce(l.ftz,false) and not coalesce(l.bonded,false) and not coalesce(l.restricted,false)
 and not exists(select 1 from a where state not in ('received','stored','allocated','picked') or processing_status is distinct from 'processed' or metadata->>'editor_draft'='true' or lower(coalesce(metadata->>'inventory_hold','false'))='true' or metadata#>>'{wr_details,stock,condition}' in ('DAMAGED','QUARANTINE','QC_HOLD') or (depth>0 and (metadata->>'inventory_control_level'='INVENTORY' or inventory_item_id is not null)) or (coalesce(warehouse_location_id,current_location_id) is not null and coalesce(warehouse_location_id,current_location_id) is distinct from r.loc))
 and not exists(select 1 from tree t where t.state not in ('released','shipped','deleted','void','cancelled') and (
  upper(coalesce(nullif(t.metadata#>>'{wr_details,regulatory,regime}',''),'UNSPECIFIED')) not in ('UNSPECIFIED','DOMESTIC')
  or nullif(t.metadata#>>'{wr_details,customs,admission}','') is not null or nullif(t.metadata#>>'{wr_details,customs,zone_status}','') is not null or nullif(t.metadata#>>'{wr_details,customs,inbond}','') is not null or nullif(t.metadata#>>'{wr_details,regulatory,bond_entry}','') is not null
  or exists(select 1 from public.ftz_inventory_identity_cargo f where f.organization_id=p_org and f.cargo_object_id=coalesce(t.cargo_object_id,t.id))))
 and not exists(select 1 from public.ftz_admission_receipts f where f.organization_id=p_org and f.warehouse_receipt_id=b.wr_id)
 and upper(coalesce(nullif(b.compliance_details#>>'{regulatory,regime}',''),'UNSPECIFIED')) in ('DOMESTIC','UNSPECIFIED')
 and nullif(b.compliance_details#>>'{customs,admission}','') is null and nullif(b.compliance_details#>>'{customs,zone_status}','') is null and nullif(b.compliance_details#>>'{customs,inbond}','') is null and nullif(b.compliance_details#>>'{regulatory,bond_entry}','') is null
 and not exists(select 1 from public.receiving_controls c where c.warehouse_receipt_id=b.wr_id and not((c.verified and lower(c.status) not in ('pending','hold')) or lower(c.status) in ('complete','cleared','released')))
 and not exists(select 1 from public.operational_flags f where f.warehouse_receipt_id=b.wr_id and f.active and (f.severity::text='critical' or upper(f.flag_type) like '%HOLD%' or upper(f.flag_type) like '%CUSTOMS%' or upper(f.flag_type) like '%FTZ%' or upper(f.flag_type) like '%BONDED%'))
 and not exists(select 1 from public.cargo_events e where e.organization_id=p_org and e.cargo_object_id in(b.id,coalesce(b.cargo_object_id,b.id)) and e.event_type='INVENTORY_RECEIVED')
 and not exists(select 1 from public.cr_express_receipts e where e.cargo_unit_id=b.id)
 and not exists(select 1 from public.cargo_release_lines q where q.organization_id=p_org and q.cargo_unit_id=b.id)
 and not exists(with recursive d(id,path) as (select c.id,array[c.id] from public.cargo_units c where c.parent_id=b.id and c.organization_id=p_org union all select c.id,d.path||c.id from d join public.cargo_units c on c.parent_id=d.id and c.organization_id=p_org where cardinality(d.path)<32 and not c.id=any(d.path)) select 1 from d join public.cargo_units c on c.id=d.id where c.metadata->>'inventory_control_level'='INVENTORY' or c.inventory_item_id is not null)
 )
$function$;

create or replace function public.nodara_wr_quick_add_cargo(p_wr_id uuid,p_request uuid,p_data jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare w public.warehouse_receipts; j public.jobs; v_id uuid; v_loc uuid; v_cust uuid; v_data jsonb; res jsonb; n numeric; v_weight numeric; v_l numeric; v_w numeric; v_h numeric;
begin
 select * into w from public.warehouse_receipts where id=p_wr_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(w.organization_id) then raise exception 'Receipt access denied';end if;
 if p_request is null or jsonb_typeof(p_data)<>'object' or length(p_data::text)>20000 then raise exception 'Invalid cargo data';end if;
 select id into v_id from public.cargo_units where organization_id=w.organization_id and job_id=w.job_id and metadata->>'quick_request_id'=p_request::text;
 if found then return jsonb_build_object('id',v_id,'existing',true);end if;
 if w.completed_at is not null or w.status::text not in ('receiving','draft') then raise exception 'Receipt is closed';end if;
 if public.nodara_wr_requires_regulated_workflow(w.id) then raise exception 'Regulated cargo uses the detailed receiving editor';end if;
 select * into j from public.jobs where id=w.job_id and organization_id=w.organization_id for update;
 v_cust:=nullif(p_data->>'customer_id','')::uuid;
 if v_cust is not null and not exists(select 1 from public.entities where id=v_cust and organization_id=w.organization_id) then raise exception 'Customer is outside this workspace';end if;
 if j.customer_id is null and v_cust is not null then update public.jobs set customer_id=v_cust where id=j.id and organization_id=w.organization_id;
 elsif v_cust is not null and j.customer_id is distinct from v_cust then raise exception 'Receipt customer differs. Choose the receipt owner in Parties first';end if;
 v_loc:=nullif(p_data->>'location_id','')::uuid;
 if v_loc is not null and not exists(select 1 from public.warehouse_locations where id=v_loc and organization_id=w.organization_id and active and picking_enabled and not(ftz or bonded or restricted)) then raise exception 'Choose an active general warehouse location';end if;
 v_weight:=nullif(p_data->>'weight_lb','')::numeric;v_l:=nullif(p_data->>'length_in','')::numeric;v_w:=nullif(p_data->>'width_in','')::numeric;v_h:=nullif(p_data->>'height_in','')::numeric;
 if exists(select 1 from unnest(array[v_weight,v_l,v_w,v_h]) v where v<0 or v::text in ('NaN','Infinity','-Infinity')) then raise exception 'Measurements must be finite and nonnegative';end if;
 v_data:=p_data||jsonb_build_object('inventory_control_level','INVENTORY','parent_id',null,'description',coalesce(nullif(btrim(p_data->>'description'),''),nullif(btrim(p_data->>'part_number'),''),p_data->>'package_type'));
 res:=public.nodara_wr_bulk_cargo(w.id,'create','{}'::uuid[],1,v_data,true);
 v_id:=(res#>>'{ids,0}')::uuid;
 if v_id is null then raise exception 'Cargo was not created';end if;
 update public.cargo_units set weight_lb=v_weight,length_in=v_l,width_in=v_w,height_in=v_h,metadata=metadata||jsonb_build_object('quick_request_id',p_request::text,'entry_mode','QUICK_RECEIVING') where organization_id=w.organization_id and id=v_id;
 if v_loc is not null then perform public.move_cargo_location_atomic(v_id,v_loc,'PUTAWAY','WAREHOUSE_RECEIPT',w.id,'Quick receiving');end if;
 return jsonb_build_object('id',v_id,'location_id',v_loc,'available',(select coalesce(p.available,0) from public.nodara_inventory_positions(w.organization_id,null,null,null,v_id) p));
end $$;
revoke all on function public.nodara_wr_quick_add_cargo(uuid,uuid,jsonb) from public,anon;
grant execute on function public.nodara_wr_quick_add_cargo(uuid,uuid,jsonb) to authenticated;
