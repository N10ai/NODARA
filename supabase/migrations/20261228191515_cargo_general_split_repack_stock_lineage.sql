-- Quantity-preserving general-stock split and repack with receipt/lot lineage.
CREATE OR REPLACE FUNCTION public.inventory_split(p_cargo_unit_id uuid, p_split_quantity numeric, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_org uuid;
  c cargo_units%rowtype;
  new_id uuid;
begin
  select organization_id into v_org from cargo_units where id=p_cargo_unit_id and public.is_org_member(organization_id);
  if v_org is null then raise exception 'No workspace found'; end if;
  select * into c from cargo_units where id=p_cargo_unit_id and organization_id=v_org for update;
  if not found then raise exception 'Cargo unit not found'; end if;
  if p_split_quantity is null or p_split_quantity::text in ('NaN','Infinity','-Infinity') or p_split_quantity<=0 or p_split_quantity>=coalesce(c.quantity,0) then raise exception 'Split quantity must be greater than zero and less than current quantity'; end if;
  perform public.nodara_assert_general_stock(v_org,c.id);
  if exists(select 1 from cargo_units k where k.parent_id=c.id and k.quantity>0) then raise exception 'Split the inventory level, not a parent with contents';end if;
  if c.track_individually or nullif(trim(c.serial_number),'') is not null then raise exception 'Serialized inventory cannot be quantity-split'; end if;
  if exists(select 1 from cargo_release_lines l join cargo_releases r on r.id=l.cargo_release_id where l.cargo_unit_id=c.id and upper(r.status) not in ('CANCELLED','CANCELED','VOID','RELEASED','COMPLETED','CLOSED','DELETED')) then raise exception 'Cargo is committed to a Cargo Release and cannot be split'; end if;

  update cargo_units set quantity=c.quantity-p_split_quantity,weight_lb=case when c.gross_weight_basis='PER_UNIT' then c.weight_lb else c.weight_lb*(c.quantity-p_split_quantity)/c.quantity end,measurement_status='UNVERIFIED',updated_at=now() where id=c.id;
  insert into cargo_units(
    organization_id,parent_id,job_id,inventory_item_id,package_type,quantity,uom,description,status,
    sku,part_number,lot_number,warehouse_location_id,weight_lb,length_in,width_in,height_in,metadata,processing_status,gross_weight_basis,dimension_basis,measurement_status,handling_unit_code
  ) values(
    v_org,c.parent_id,c.job_id,c.inventory_item_id,c.package_type,p_split_quantity,c.uom,c.description,c.status,
    c.sku,c.part_number,c.lot_number,c.warehouse_location_id,case when c.gross_weight_basis='PER_UNIT' then c.weight_lb else c.weight_lb*p_split_quantity/c.quantity end,case when c.dimension_basis='PER_UNIT' then c.length_in end,case when c.dimension_basis='PER_UNIT' then c.width_in end,case when c.dimension_basis='PER_UNIT' then c.height_in end,
    coalesce(c.metadata,'{}'::jsonb)||jsonb_build_object('split_from',c.id::text),c.processing_status,c.gross_weight_basis,c.dimension_basis,'UNVERIFIED','HU-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,10))
  ) returning id into new_id;

  insert into inventory_transactions(organization_id,cargo_unit_id,transaction_type,quantity_before,quantity_after,from_location_id,to_location_id,status_before,status_after,reason,notes)
  values(v_org,c.id,'SPLIT',c.quantity,c.quantity-p_split_quantity,c.warehouse_location_id,c.warehouse_location_id,c.status::text,c.status::text,'Split cargo',coalesce(p_notes,'')||case when coalesce(p_notes,'')='' then '' else ' · ' end||'New cargo unit: '||new_id::text);
  insert into inventory_transactions(organization_id,cargo_unit_id,transaction_type,quantity_before,quantity_after,from_location_id,to_location_id,status_before,status_after,reason,notes)
  values(v_org,new_id,'SPLIT',0,p_split_quantity,c.warehouse_location_id,c.warehouse_location_id,c.status::text,c.status::text,'Created by split','Source cargo unit: '||c.id::text);
  return jsonb_build_object('source_id',c.id,'new_id',new_id,'source_quantity',c.quantity-p_split_quantity,'split_quantity',p_split_quantity);
end;$function$;

CREATE OR REPLACE FUNCTION public.inventory_repack(p_source_cargo_unit_id uuid, p_move_quantity numeric, p_new_package_type text, p_new_location_id uuid DEFAULT NULL::uuid, p_new_weight_lb numeric DEFAULT NULL::numeric, p_new_length_in numeric DEFAULT NULL::numeric, p_new_width_in numeric DEFAULT NULL::numeric, p_new_height_in numeric DEFAULT NULL::numeric, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_org uuid;
  src cargo_units%rowtype;
  new_root_id uuid;
  new_child_id uuid;
  new_hu text;
  target_location uuid;
begin
  select organization_id into v_org from cargo_units where id=p_source_cargo_unit_id and public.is_org_member(organization_id);
  if v_org is null then raise exception 'No workspace found'; end if;
  select * into src from cargo_units where id=p_source_cargo_unit_id and organization_id=v_org for update;
  if not found then raise exception 'Source cargo unit not found'; end if;
  if src.inventory_item_id is null then raise exception 'Repack requires an inventory-linked cargo level. Select the contained item/package instead of the handling-unit shell'; end if;
  if p_move_quantity is null or p_move_quantity::text in ('NaN','Infinity','-Infinity') or p_move_quantity<=0 or p_move_quantity>coalesce(src.quantity,0) then raise exception 'Repack quantity must be greater than zero and no more than source quantity'; end if;
  perform public.nodara_assert_general_stock(v_org,src.id);
  if exists(select 1 from cargo_units k where k.parent_id=src.id and k.quantity>0) then raise exception 'Repack contained stock, not a parent with contents';end if;
  if src.track_individually or nullif(trim(src.serial_number),'') is not null then raise exception 'Individually tracked cargo requires a unit-level repack';end if;
  if nullif(trim(p_new_package_type),'') is null then raise exception 'New handling unit package type is required'; end if;
  if exists(select 1 from cargo_release_lines l join cargo_releases r on r.id=l.cargo_release_id where l.cargo_unit_id=src.id and upper(r.status) not in ('CANCELLED','CANCELED','VOID','RELEASED','COMPLETED','CLOSED','DELETED')) then raise exception 'Cargo is committed to a Cargo Release and cannot be repacked'; end if;
  target_location:=coalesce(p_new_location_id,(select location_id from public.nodara_inventory_positions(v_org,null,null,null,src.id)));
  if target_location is not null and not exists(select 1 from warehouse_locations where id=target_location and organization_id=v_org and active=true and not coalesce(ftz,false) and not coalesce(bonded,false) and not coalesce(restricted,false)) then raise exception 'Target location must be active general stock'; end if;
  new_hu:='HU-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,10));

  insert into cargo_units(organization_id,parent_id,job_id,package_type,quantity,uom,description,status,warehouse_location_id,weight_lb,length_in,width_in,height_in,handling_unit_code,uin,metadata,processing_status)
  values(v_org,null,src.job_id,upper(p_new_package_type),1,case upper(p_new_package_type) when 'PALLET' then 'PLT' when 'BOX' then 'BOX' when 'CARTON' then 'CTN' when 'CRATE' then 'CRT' else 'EA' end,'Repacked handling unit',src.status,target_location,p_new_weight_lb,p_new_length_in,p_new_width_in,p_new_height_in,new_hu,new_hu,jsonb_build_object('repacked_from',src.id::text,'inventory_control_level','PACKAGING'),src.processing_status)
  returning id into new_root_id;

  insert into cargo_units(organization_id,parent_id,job_id,inventory_item_id,package_type,quantity,uom,description,status,sku,part_number,serial_number,lot_number,warehouse_location_id,weight_lb,length_in,width_in,height_in,metadata,processing_status,gross_weight_basis,dimension_basis,measurement_status)
  values(v_org,new_root_id,src.job_id,src.inventory_item_id,src.package_type,p_move_quantity,src.uom,src.description,src.status,src.sku,src.part_number,src.serial_number,src.lot_number,target_location,case when src.gross_weight_basis='PER_UNIT' then src.weight_lb else src.weight_lb*p_move_quantity/src.quantity end,case when src.dimension_basis='PER_UNIT' then src.length_in end,case when src.dimension_basis='PER_UNIT' then src.width_in end,case when src.dimension_basis='PER_UNIT' then src.height_in end,coalesce(src.metadata,'{}'::jsonb)||jsonb_build_object('repacked_from',src.id::text),src.processing_status,src.gross_weight_basis,src.dimension_basis,'UNVERIFIED')
  returning id into new_child_id;

  update cargo_units set quantity=quantity-p_move_quantity,weight_lb=case when src.gross_weight_basis='PER_UNIT' then src.weight_lb else src.weight_lb*(src.quantity-p_move_quantity)/src.quantity end,measurement_status='UNVERIFIED',updated_at=now() where id=src.id;

  if target_location is distinct from src.warehouse_location_id then
    update inventory_balances set quantity_base=quantity_base-p_move_quantity,updated_at=now()
    where organization_id=v_org and inventory_item_id=src.inventory_item_id
      and warehouse_location_id is not distinct from src.warehouse_location_id
      and lot_number is not distinct from src.lot_number and quantity_base>=p_move_quantity;
    if not found then raise exception 'Inventory balance is missing or insufficient for this repack'; end if;
    delete from inventory_balances where organization_id=v_org and inventory_item_id=src.inventory_item_id
      and warehouse_location_id is not distinct from src.warehouse_location_id
      and lot_number is not distinct from src.lot_number and quantity_base<=0 and quantity_reserved<=0;
    insert into inventory_balances(organization_id,inventory_item_id,warehouse_location_id,lot_number,quantity_base,quantity_reserved)
    values(v_org,src.inventory_item_id,target_location,src.lot_number,p_move_quantity,0)
    on conflict (organization_id,inventory_item_id,warehouse_location_id,lot_number)
    do update set quantity_base=inventory_balances.quantity_base+excluded.quantity_base,updated_at=now();
  end if;

  insert into inventory_transactions(organization_id,cargo_unit_id,transaction_type,quantity_before,quantity_after,from_location_id,to_location_id,status_before,status_after,reason,notes)
  values(v_org,src.id,'REPACK',src.quantity,src.quantity-p_move_quantity,src.warehouse_location_id,target_location,src.status::text,src.status::text,'Repacked cargo',coalesce(p_notes,'')||case when coalesce(p_notes,'')='' then '' else ' · ' end||'Moved '||p_move_quantity::text||' '||coalesce(src.uom,'')||' to '||new_hu);
  insert into inventory_transactions(organization_id,cargo_unit_id,transaction_type,quantity_before,quantity_after,from_location_id,to_location_id,status_before,status_after,reason,notes)
  values(v_org,new_child_id,'REPACK',0,p_move_quantity,src.warehouse_location_id,target_location,src.status::text,src.status::text,'Created by repack','Source cargo unit: '||src.id::text||' · New handling unit: '||new_hu);
  return jsonb_build_object('source_id',src.id,'source_remaining',src.quantity-p_move_quantity,'new_root_id',new_root_id,'new_child_id',new_child_id,'handling_unit_code',new_hu,'moved_quantity',p_move_quantity);
end;$function$;

