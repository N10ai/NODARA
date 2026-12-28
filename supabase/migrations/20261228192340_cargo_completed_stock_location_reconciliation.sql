-- Route completed general-stock moves through the atomic balance-aware operation; preserve receiving putaway.
CREATE OR REPLACE FUNCTION public.move_cargo_location_atomic(p_cargo_unit_id uuid, p_to_location_id uuid, p_movement_type text DEFAULT 'PUTAWAY'::text, p_reference_type text DEFAULT NULL::text, p_reference_id uuid DEFAULT NULL::uuid, p_notes text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare v_org uuid; v_from uuid; v_qty numeric; v_id uuid; v_job uuid; v_completed boolean; v_regulated boolean; v_has_stock boolean;
begin
 select organization_id,warehouse_location_id,quantity,job_id into v_org,v_from,v_qty,v_job from public.cargo_units where id=p_cargo_unit_id for update;
 if not found or auth.uid() is null or not public.is_org_member(v_org) then raise exception 'Cargo unit not found in your workspace'; end if;
 if p_to_location_id is not null and not exists(select 1 from public.warehouse_locations where id=p_to_location_id and organization_id=v_org and active=true) then raise exception 'Location is not active or belongs to another organization'; end if;
 if v_from is not distinct from p_to_location_id then return null; end if;
 insert into public.cargo_location_movements(organization_id,cargo_unit_id,from_location_id,to_location_id,movement_type,quantity,reference_type,reference_id,notes)
 values(v_org,p_cargo_unit_id,v_from,p_to_location_id,upper(coalesce(p_movement_type,'MOVE')),v_qty,p_reference_type,p_reference_id,p_notes) returning id into v_id;
 select exists(select 1 from public.warehouse_receipts w where w.organization_id=v_org and w.job_id=v_job and w.status::text='completed') into v_completed;
 if v_completed then
  with recursive tree(id,path) as (
   select p_cargo_unit_id,array[p_cargo_unit_id] union all select x.id,t.path||x.id from tree t join public.cargo_units x on x.parent_id=t.id and x.organization_id=v_org where not x.id=any(t.path) and cardinality(t.path)<32
  ) select count(*)>0,coalesce(bool_or(p.regulatory_state<>'GENERAL'),false) into v_has_stock,v_regulated from tree t join lateral public.nodara_inventory_positions(v_org,null,null,null,t.id) p on true;
  if v_has_stock and not v_regulated and p_to_location_id is not null then
   perform public.inventory_move(p_cargo_unit_id,p_to_location_id,coalesce(p_movement_type,'MOVE'),p_notes);
   return v_id;
  end if;
  if v_regulated and upper(coalesce(p_reference_type,''))='INVENTORY' then raise exception 'Regulated stock must move through the FTZ or bonded workflow';end if;
  if v_regulated and exists(select 1 from public.warehouse_locations f where f.id=v_from and f.organization_id=v_org and (coalesce(f.ftz,false) or coalesce(f.bonded,false) or coalesce(f.restricted,false)) and not exists(select 1 from public.warehouse_locations t where t.id=p_to_location_id and t.organization_id=v_org and coalesce(t.ftz,false)=coalesce(f.ftz,false) and coalesce(t.bonded,false)=coalesce(f.bonded,false) and coalesce(t.restricted,false)=coalesce(f.restricted,false))) then raise exception 'Regulated location changes require the applicable regulatory workflow';end if;
  if v_has_stock and p_to_location_id is null then raise exception 'Use a controlled inventory move to change a completed stock location';end if;
 end if;
 update public.cargo_units set warehouse_location_id=p_to_location_id where id=p_cargo_unit_id;
 return v_id;
end $function$;

