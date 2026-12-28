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
 select organization_id,status,customer_id into v_org,v_status,v_customer from cargo_releases where id=new.cargo_release_id;
 if v_org is null then raise exception 'Cargo Release not found'; end if;
 if not exists(select 1 from organization_members where organization_id=v_org and user_id=auth.uid()) then raise exception 'Not authorized for this Cargo Release'; end if;
 if upper(coalesce(v_status,'')) not in ('DRAFT','ALLOCATED','READY') then raise exception 'Cargo Release status does not allow allocation changes'; end if;
 select * into c from cargo_units where id=new.cargo_unit_id and organization_id=v_org for update;
 if not found then raise exception 'Cargo unit not found in this workspace'; end if;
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

CREATE OR REPLACE FUNCTION public.confirm_cargo_release(p_release_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$ declare v_org uuid;l record;c cargo_units%rowtype;remaining numeric;v_ftz boolean;v_post jsonb; v_position record;v_release_customer uuid; begin select r.organization_id,r.customer_id into v_org,v_release_customer from cargo_releases r join organization_members om on om.organization_id=r.organization_id where r.id=p_release_id and om.user_id=auth.uid() limit 1; if v_org is null then raise exception 'Cargo release not found'; end if; perform 1 from cargo_releases where id=p_release_id and organization_id=v_org for update; if exists(select 1 from cargo_releases where id=p_release_id and status='RELEASED') then raise exception 'Cargo release is already confirmed'; end if; select exists(select 1 from cargo_release_lines rl join cargo_units cu on cu.id=rl.cargo_unit_id join ftz_inventory_identity_cargo ic on ic.cargo_object_id=cu.cargo_object_id where rl.cargo_release_id=p_release_id) into v_ftz; if v_ftz and not exists(select 1 from ftz_dispositions d where d.cargo_release_id=p_release_id and d.status='AUTHORIZED') then raise exception 'FTZ authorization is required before physical release'; end if; if not exists(select 1 from cargo_release_lines where cargo_release_id=p_release_id) then raise exception 'Cargo release has no lines'; end if; for l in select * from cargo_release_lines where cargo_release_id=p_release_id order by created_at,id loop if l.cargo_unit_id is null or l.requested_quantity is null or l.requested_quantity<=0 then raise exception 'Cargo release line is invalid'; end if; select * into c from cargo_units where id=l.cargo_unit_id and organization_id=v_org for update; if not found then raise exception 'Cargo unit not found'; end if; select * into v_position from nodara_inventory_positions(v_org,null,null,null,c.id);
 if not found then raise exception 'Select inventory-bearing cargo';end if;
 if v_release_customer is not null and v_position.owner_id is distinct from v_release_customer then raise exception 'Cargo belongs to another customer';end if;
 if upper(trim(coalesce(l.uom,c.uom)))<>upper(trim(c.uom)) then raise exception 'Release unit must match cargo stock unit';end if;
 if v_position.regulatory_state='FTZ_POSTED' then if not v_ftz or v_position.stock_state<>'REGULATORY' then raise exception 'FTZ stock needs authorization and review';end if;
 elsif v_position.regulatory_state<>'GENERAL' or v_position.stock_state not in ('AVAILABLE','PARTIAL','ALLOCATED') then raise exception 'Cargo requires review before release: %',v_position.review_reason;end if; if coalesce((c.metadata->>'inventory_hold')::boolean,false)=true then raise exception 'Cargo is on hold and cannot be released'; end if; if upper(coalesce(c.status::text,'')) in ('RELEASED','SHIPPED','DELETED','VOID','CANCELLED') then raise exception 'Cargo unit is not available'; end if; if l.requested_quantity>coalesce(c.quantity,0) then raise exception 'Requested quantity exceeds available cargo'; end if; update cargo_release_lines set release_source_warehouse_location_id=c.warehouse_location_id,release_inventory_item_id=c.inventory_item_id,release_lot_number=c.lot_number where id=l.id; remaining:=coalesce(c.quantity,0)-l.requested_quantity; if c.inventory_item_id is not null then update inventory_balances set quantity_base=quantity_base-l.requested_quantity,updated_at=now() where organization_id=v_org and inventory_item_id=c.inventory_item_id and warehouse_location_id is not distinct from c.warehouse_location_id and lot_number is not distinct from c.lot_number and quantity_base>=l.requested_quantity; if not found then raise exception 'Inventory balance is missing or insufficient for this release'; end if; delete from inventory_balances where organization_id=v_org and inventory_item_id=c.inventory_item_id and warehouse_location_id is not distinct from c.warehouse_location_id and lot_number is not distinct from c.lot_number and quantity_base<=0 and quantity_reserved<=0; end if; if remaining=0 then update cargo_units set quantity=0,status='released'::cargo_status,warehouse_location_id=null,updated_at=now() where id=c.id; else update cargo_units set quantity=remaining,updated_at=now() where id=c.id; end if;
 insert into cargo_events(organization_id,cargo_object_id,event_type,transaction_type,transaction_id,quantity,performed_by,metadata)
 values(v_org,c.id,'INVENTORY_RELEASED','CARGO_RELEASE',p_release_id,l.requested_quantity,auth.uid(),jsonb_build_object('uom',c.uom,'quantity_before',c.quantity,'quantity_after',remaining,'from_location_id',c.warehouse_location_id));
 end loop; update cargo_releases set status='RELEASED',confirmed_at=now(),released_by=auth.uid(),release_stage='POD',updated_at=now() where id=p_release_id and organization_id=v_org; if v_ftz then v_post:=nodara_post_ftz_cargo_release(p_release_id); end if; return jsonb_build_object('id',p_release_id,'status','RELEASED','ftz_posted',v_ftz); end $function$;

