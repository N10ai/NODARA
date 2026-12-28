-- Keep general stock adjustments out of regulated or incomplete cargo.
create or replace function public.nodara_assert_general_stock(p_org uuid,p_cargo uuid,p_allow_hold boolean default false)
returns void language plpgsql stable security invoker set search_path='' as $$
declare p record;
begin
 if auth.uid() is null or not public.is_org_member(p_org) then raise exception 'Workspace access required';end if;
 select * into p from public.nodara_inventory_positions(p_org,null,null,null,p_cargo);
 if not found or p.stock_role not in ('INVENTORY','LEGACY_STOCK') or p.regulatory_state<>'GENERAL'
 or p.stock_state not in ('AVAILABLE','PARTIAL','ALLOCATED','HOLD','EXPIRED','LOCATION_REVIEW')
 or (not p_allow_hold and p.stock_state in ('HOLD','EXPIRED','LOCATION_REVIEW'))
 then raise exception 'Stock is not eligible for a general inventory change. Review regulatory status, receipt, location, hierarchy and balances first.';end if;
 if p.reserved>0 then raise exception 'Stock has an active cargo release allocation';end if;
end $$;
CREATE OR REPLACE FUNCTION public.inventory_adjust(p_cargo_unit_id uuid, p_new_quantity numeric, p_reason text, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_org uuid;
  c cargo_units%rowtype;
  v_delta numeric;
begin
  if p_new_quantity is null or p_new_quantity::text in ('NaN','Infinity','-Infinity') or p_new_quantity<0 then raise exception 'Quantity cannot be negative'; end if;
  if nullif(trim(p_reason),'') is null then raise exception 'Reason is required'; end if;
  select organization_id into v_org from cargo_units where id=p_cargo_unit_id and public.is_org_member(organization_id);
  if v_org is null then raise exception 'No workspace found'; end if;
  select * into c from cargo_units where id=p_cargo_unit_id and organization_id=v_org for update;
  if not found then raise exception 'Cargo unit not found'; end if;
  perform public.nodara_assert_general_stock(v_org,c.id,true);
  if exists(select 1 from cargo_units k where k.parent_id=c.id and k.quantity>0) then raise exception 'Adjust contained inventory individually, not a container';end if;
  if (c.track_individually or nullif(trim(c.serial_number),'') is not null) and p_new_quantity<>c.quantity then raise exception 'Individually tracked quantities require a unit-level reconciliation';end if;
  if exists(select 1 from cargo_release_lines l join cargo_releases r on r.id=l.cargo_release_id where l.cargo_unit_id=c.id and upper(r.status) not in ('CANCELLED','CANCELED','VOID','RELEASED','COMPLETED','CLOSED','DELETED')) then
    raise exception 'Cargo is committed to a Cargo Release and cannot be adjusted directly';
  end if;
  v_delta:=p_new_quantity-coalesce(c.quantity,0);
  if c.inventory_item_id is not null and v_delta<>0 then
    if v_delta<0 then
      update inventory_balances
      set quantity_base=quantity_base+v_delta,updated_at=now()
      where organization_id=v_org and inventory_item_id=c.inventory_item_id
        and warehouse_location_id is not distinct from c.warehouse_location_id
        and lot_number is not distinct from c.lot_number
        and quantity_base>=abs(v_delta);
      if not found then raise exception 'Inventory balance is missing or insufficient for this adjustment'; end if;
      delete from inventory_balances
      where organization_id=v_org and inventory_item_id=c.inventory_item_id
        and warehouse_location_id is not distinct from c.warehouse_location_id
        and lot_number is not distinct from c.lot_number
        and quantity_base<=0 and quantity_reserved<=0;
    else
      insert into inventory_balances(organization_id,inventory_item_id,warehouse_location_id,lot_number,quantity_base,quantity_reserved)
      values(v_org,c.inventory_item_id,c.warehouse_location_id,c.lot_number,v_delta,0)
      on conflict (organization_id,inventory_item_id,warehouse_location_id,lot_number)
      do update set quantity_base=inventory_balances.quantity_base+excluded.quantity_base,updated_at=now();
    end if;
  end if;
  update cargo_units set quantity=p_new_quantity,updated_at=now() where id=c.id;
  insert into inventory_transactions(organization_id,cargo_unit_id,transaction_type,quantity_before,quantity_after,from_location_id,to_location_id,status_before,status_after,reason,notes)
  values(v_org,c.id,'ADJUST',c.quantity,p_new_quantity,c.warehouse_location_id,c.warehouse_location_id,c.status::text,c.status::text,p_reason,p_notes);
  return jsonb_build_object('id',c.id,'quantity',p_new_quantity);
end;$function$;

CREATE OR REPLACE FUNCTION public.inventory_cycle_count(p_cargo_unit_id uuid, p_counted_quantity numeric, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_org uuid;
  c cargo_units%rowtype;
  v_delta numeric;
begin
  if p_counted_quantity is null or p_counted_quantity::text in ('NaN','Infinity','-Infinity') or p_counted_quantity<0 then raise exception 'Counted quantity cannot be negative'; end if;
  select organization_id into v_org from cargo_units where id=p_cargo_unit_id and public.is_org_member(organization_id);
  if v_org is null then raise exception 'No workspace found'; end if;
  select * into c from cargo_units where id=p_cargo_unit_id and organization_id=v_org for update;
  if not found then raise exception 'Cargo unit not found'; end if;
  perform public.nodara_assert_general_stock(v_org,c.id,true);
  if exists(select 1 from cargo_units k where k.parent_id=c.id and k.quantity>0) then raise exception 'Adjust contained inventory individually, not a container';end if;
  if (c.track_individually or nullif(trim(c.serial_number),'') is not null) and p_counted_quantity<>c.quantity then raise exception 'Individually tracked quantities require a unit-level reconciliation';end if;
  if exists(select 1 from cargo_release_lines l join cargo_releases r on r.id=l.cargo_release_id where l.cargo_unit_id=c.id and upper(r.status) not in ('CANCELLED','CANCELED','VOID','RELEASED','COMPLETED','CLOSED','DELETED')) then
    raise exception 'Cargo is committed to a Cargo Release and cannot be cycle-count adjusted';
  end if;
  v_delta:=p_counted_quantity-coalesce(c.quantity,0);
  if c.inventory_item_id is not null and v_delta<>0 then
    if v_delta<0 then
      update inventory_balances set quantity_base=quantity_base+v_delta,updated_at=now()
      where organization_id=v_org and inventory_item_id=c.inventory_item_id
        and warehouse_location_id is not distinct from c.warehouse_location_id
        and lot_number is not distinct from c.lot_number and quantity_base>=abs(v_delta);
      if not found then raise exception 'Inventory balance is missing or insufficient for this cycle count'; end if;
      delete from inventory_balances where organization_id=v_org and inventory_item_id=c.inventory_item_id
        and warehouse_location_id is not distinct from c.warehouse_location_id
        and lot_number is not distinct from c.lot_number and quantity_base<=0 and quantity_reserved<=0;
    else
      insert into inventory_balances(organization_id,inventory_item_id,warehouse_location_id,lot_number,quantity_base,quantity_reserved)
      values(v_org,c.inventory_item_id,c.warehouse_location_id,c.lot_number,v_delta,0)
      on conflict (organization_id,inventory_item_id,warehouse_location_id,lot_number)
      do update set quantity_base=inventory_balances.quantity_base+excluded.quantity_base,updated_at=now();
    end if;
  end if;
  update cargo_units set quantity=p_counted_quantity,updated_at=now() where id=c.id;
  insert into inventory_transactions(organization_id,cargo_unit_id,transaction_type,quantity_before,quantity_after,from_location_id,to_location_id,status_before,status_after,reason,notes)
  values(v_org,c.id,'CYCLE_COUNT',c.quantity,p_counted_quantity,c.warehouse_location_id,c.warehouse_location_id,c.status::text,c.status::text,'Cycle count',p_notes);
  return jsonb_build_object('id',c.id,'quantity',p_counted_quantity,'variance',p_counted_quantity-c.quantity);
end;$function$;


