CREATE OR REPLACE FUNCTION public.inventory_move(p_cargo_unit_id uuid, p_to_location_id uuid, p_reason text DEFAULT NULL::text, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_org uuid;
  c cargo_units%rowtype;
  r record;
begin
  select organization_id into v_org
  from cargo_units
  where id=p_cargo_unit_id and public.is_org_member(organization_id);
  if v_org is null then raise exception 'No workspace found'; end if;

  select * into c
  from cargo_units
  where id=p_cargo_unit_id and organization_id=v_org
  for update;
  if not found then raise exception 'Cargo unit not found'; end if;

  if p_to_location_id is null or not exists(
    select 1 from warehouse_locations
    where id=p_to_location_id and organization_id=v_org and active=true and not coalesce(ftz,false) and not coalesce(bonded,false) and not coalesce(restricted,false)
  ) then raise exception 'Target warehouse location is invalid or inactive'; end if;

  if exists(
    with recursive descendants(id,path) as (
      select c.id,array[c.id] union all select x.id,d.path||x.id from descendants d join cargo_units x on x.parent_id=d.id and x.organization_id=v_org where not x.id=any(d.path) and cardinality(d.path)<32
    ) select 1 from descendants d join lateral public.nodara_inventory_positions(v_org,null,null,null,d.id) p on true
    where p.regulatory_state<>'GENERAL' or p.stock_state in ('RECEIVING','REVIEW','BALANCE_REVIEW')
  ) then raise exception 'Regulated or unposted inventory must use its specific workflow';end if;
  for r in
    with recursive subtree as (
      select id,inventory_item_id,quantity,warehouse_location_id,lot_number
      from cargo_units where id=c.id and organization_id=v_org
      union all
      select x.id,x.inventory_item_id,x.quantity,x.warehouse_location_id,x.lot_number
      from cargo_units x join subtree s on x.parent_id=s.id
      where x.organization_id=v_org
    )
    select inventory_item_id,warehouse_location_id,lot_number,sum(quantity) qty
    from subtree
    where inventory_item_id is not null and coalesce(quantity,0)>0
    group by inventory_item_id,warehouse_location_id,lot_number
  loop
    if r.warehouse_location_id is distinct from p_to_location_id then
      update inventory_balances
      set quantity_base=quantity_base-r.qty,updated_at=now()
      where organization_id=v_org
        and inventory_item_id=r.inventory_item_id
        and warehouse_location_id is not distinct from r.warehouse_location_id
        and lot_number is not distinct from r.lot_number
        and quantity_base>=r.qty;
      if not found then raise exception 'Inventory balance is missing or insufficient for this move'; end if;
      delete from inventory_balances
      where organization_id=v_org and inventory_item_id=r.inventory_item_id
        and warehouse_location_id is not distinct from r.warehouse_location_id
        and lot_number is not distinct from r.lot_number
        and quantity_base<=0 and quantity_reserved<=0;
      insert into inventory_balances(organization_id,inventory_item_id,warehouse_location_id,lot_number,quantity_base,quantity_reserved)
      values(v_org,r.inventory_item_id,p_to_location_id,r.lot_number,r.qty,0)
      on conflict (organization_id,inventory_item_id,warehouse_location_id,lot_number)
      do update set quantity_base=inventory_balances.quantity_base+excluded.quantity_base,updated_at=now();
    end if;
  end loop;

  with recursive subtree as (
    select id from cargo_units where id=c.id and organization_id=v_org
    union all
    select x.id from cargo_units x join subtree s on x.parent_id=s.id where x.organization_id=v_org
  )
  update cargo_units set warehouse_location_id=p_to_location_id,updated_at=now()
  where id in (select id from subtree);

  insert into inventory_transactions(
    organization_id,cargo_unit_id,transaction_type,quantity_before,quantity_after,
    from_location_id,to_location_id,status_before,status_after,reason,notes
  ) values(
    v_org,c.id,'MOVE',c.quantity,c.quantity,c.warehouse_location_id,p_to_location_id,
    c.status::text,c.status::text,p_reason,p_notes
  );

  return jsonb_build_object('id',c.id,'location_id',p_to_location_id);
end;$function$

