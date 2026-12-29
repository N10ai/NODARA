CREATE OR REPLACE FUNCTION public.nodara_wr_build_packing(p_wr_id uuid, p_request_id uuid, p_config jsonb, p_template_name text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  r public.warehouse_receipts%rowtype;
  v_customer uuid;
  v_levels jsonb; v_items jsonb; v_level jsonb; v_item jsonb;
  v_control text; v_type text; v_uom text; v_label text;
  v_count numeric; v_qty numeric; v_n integer; v_depth integer:=0; v_depths integer; v_i integer;
  v_mult numeric:=1; v_rows numeric:=0; v_root_offset integer; v_root integer;
  v_parents jsonb:='[{"id":null,"path":"","root_number":0}]'::jsonb; v_next jsonb; v_parent jsonb; v_id uuid; v_parent_id uuid; v_path text;
  v_ids uuid[]:='{}'::uuid[]; v_roots uuid[]:='{}'::uuid[];
  v_prior jsonb; v_result jsonb; v_meta jsonb; v_product uuid; v_is_package_stock boolean; v_details jsonb; v_master public.inventory_items%rowtype; v_resolved jsonb:='[]'::jsonb; v_scope jsonb; v_leaf_no integer:=0; v_selected integer;
begin
  select * into r from public.warehouse_receipts where id=p_wr_id for update;
  if r.id is null or auth.uid() is null or not public.is_org_member(r.organization_id) then raise exception 'Receipt access denied' using errcode='42501';end if;
  if p_request_id is null then raise exception 'Missing packing request ID';end if;
  select event_data->'result' into v_prior from public.workflow_events where warehouse_receipt_id=r.id and organization_id=r.organization_id and event_type='WR_PACKING_BUILT' and event_data->>'request_id'=p_request_id::text order by created_at desc limit 1;
  if v_prior is not null then return v_prior;end if;
  if r.completed_at is not null or lower(r.status::text) in ('completed','cancelled','canceled','closed') then raise exception 'Cargo can only be added to an open receipt.';end if;
  if p_config is null or jsonb_typeof(p_config)<>'object' or octet_length(p_config::text)>40000 then raise exception 'Invalid packing configuration';end if;
  v_levels:=p_config->'levels'; v_items:=p_config->'items';v_control:=coalesce(p_config->>'control','items');
  if jsonb_typeof(v_levels) is distinct from 'array' or jsonb_typeof(v_items) is distinct from 'array' then raise exception 'Choose packing levels and inventory lines';end if;
  v_depths:=jsonb_array_length(v_levels);
  if v_depths>6 or jsonb_array_length(v_items) not between 1 and 20 or v_control not in ('items','package') then raise exception 'Use up to six packaging levels and 1–20 inventory lines per container.';end if;
  if v_control='package' and (v_depths=0 or jsonb_array_length(v_items)<>1) then raise exception 'Sealed package control requires one product and at least one packaging level.';end if;
  select customer_id into v_customer from public.jobs where id=r.job_id and organization_id=r.organization_id;
  if nullif(trim(p_template_name),'') is not null and (v_customer is null or length(trim(p_template_name))>100 or not exists(select 1 from public.entities where id=v_customer and organization_id=r.organization_id)) then raise exception 'Select a saved customer before saving a reusable configuration.';end if;
  for v_level in select value from jsonb_array_elements(v_levels) loop
    v_type:=upper(trim(coalesce(v_level->>'type','')));v_uom:=upper(trim(coalesce(v_level->>'uom','')));v_count:=nullif(v_level->>'count','')::numeric;
    if v_type='' or length(v_type)>60 or v_type in ('PIECE','EA','PCS','UNIT','ITEM','EACH') or v_uom='' or length(v_uom)>30 or v_count is null or v_count::text in ('NaN','Infinity','-Infinity') or v_count<1 or v_count>100 or trunc(v_count)<>v_count then raise exception 'Choose a package type and a whole quantity from 1 to 100 at each level.';end if;
    v_mult:=v_mult*v_count;v_rows:=v_rows+v_mult;
    if v_rows>500 then raise exception 'A build may create up to 500 actual records. Split larger receipts into several builds.';end if;
  end loop;
  
  for v_item in select value from jsonb_array_elements(v_items) loop
    v_scope:=v_item->'package_indices';
    if v_scope is not null then
      if v_control<>'items' or v_depths=0 or jsonb_typeof(v_scope) is distinct from 'array' or jsonb_array_length(v_scope) not between 1 and 500 then raise exception 'Package placement requires one or more actual inner packages';end if;
      if exists(select 1 from jsonb_array_elements(v_scope) x where jsonb_typeof(x)<>'number' or x::text !~ '^[1-9][0-9]{0,2}$') then raise exception 'Invalid package index';end if;
      if exists(select 1 from jsonb_array_elements_text(v_scope) x where x::integer>v_mult) or (select count(distinct x) from jsonb_array_elements_text(v_scope) x)<>jsonb_array_length(v_scope) then raise exception 'Package placement is outside the packing structure or duplicated';end if;
      v_selected:=jsonb_array_length(v_scope);
    else v_selected:=v_mult::integer;end if;
    if v_control='items' then v_rows:=v_rows+v_selected;end if;
    if v_rows>500 then raise exception 'A build may create up to 500 actual records. Split larger receipts into several builds.';end if;
    v_qty:=nullif(v_item->>'quantity','')::numeric;v_uom:=upper(trim(coalesce(v_item->>'uom','')));
    if v_qty is null or v_qty::text in ('NaN','Infinity','-Infinity') or v_qty<=0 or v_qty>1000000000 or v_uom='' or length(v_uom)>30 then raise exception 'Every inventory line needs a positive quantity and unit.';end if;
    if coalesce(nullif(trim(v_item->>'sku'),''),nullif(trim(v_item->>'part_number'),''),nullif(trim(v_item->>'description'),'')) is null then raise exception 'Every inventory line needs a SKU, part number, or description.';end if;
    if length(coalesce(v_item->>'sku',''))>200 or length(coalesce(v_item->>'part_number',''))>200 or length(coalesce(v_item->>'description',''))>1000 or length(coalesce(v_item->>'lot',''))>200 then raise exception 'An item detail is too long.';end if;
    v_details:=public.nodara_wr_shared_details(v_item->'details');
    v_product:=nullif(v_item->>'inventory_item_id','')::uuid;
    if v_product is not null and not exists(select 1 from public.inventory_items where id=v_product and organization_id=r.organization_id and (coalesce(owner_entity_id,entity_id) is null or coalesce(owner_entity_id,entity_id)=v_customer)) then raise exception 'Inventory item does not belong to this customer.' using errcode='42501';end if;
    if v_product is not null and not exists(select 1 from public.inventory_items where id=v_product and upper(trim(base_uom))=case when v_control='package' then upper(trim(v_levels->(v_depths-1)->>'uom')) else v_uom end) then raise exception 'The selected inventory master uses a different stock unit. Choose a matching unit or enter a one-time item.';end if;
    if v_product is not null then
      select * into v_master from public.inventory_items where id=v_product and organization_id=r.organization_id;
      v_details:=public.nodara_wr_merge_details(public.nodara_wr_product_classification(v_master.metadata),v_details);
      v_item:=v_item||jsonb_build_object('sku',v_master.sku,'part_number',v_master.part_number,'description',coalesce(nullif(trim(v_item->>'description'),''),v_master.description));
      if coalesce(v_item->>'save_product_defaults','false')='true' then
        perform public.nodara_wr_save_product_defaults(r.id,v_product,v_details,false);
      end if;
    end if;
    v_resolved:=v_resolved||jsonb_build_array(v_item||jsonb_build_object('details',v_details));

  end loop;
  v_items:=v_resolved;
  select greatest(count(*)::integer,coalesce(max(case when metadata->>'builder_root_number' ~ '^[0-9]{1,8}$' then (metadata->>'builder_root_number')::integer end),0)) into v_root_offset from public.cargo_units where job_id=r.job_id and organization_id=r.organization_id and parent_id is null;
  for v_level in select value from jsonb_array_elements(v_levels) loop
    v_depth:=v_depth+1;v_next:='[]'::jsonb;
    v_type:=upper(trim(v_level->>'type'));v_uom:=upper(trim(v_level->>'uom'));v_n:=(v_level->>'count')::numeric::integer;
    v_is_package_stock:=v_control='package' and v_depth=v_depths;
    v_item:=case when v_is_package_stock then v_items->0 else '{}'::jsonb end;
    for v_parent in select value from jsonb_array_elements(v_parents) loop
      v_parent_id:=nullif(v_parent->>'id','')::uuid;
      for v_i in 1..v_n loop
        v_id:=gen_random_uuid();v_root:=case when v_depth=1 then v_root_offset+v_i else (v_parent->>'root_number')::integer end;
        v_path:=case when v_depth=1 then v_root::text else (v_parent->>'path')||'-'||lpad(v_i::text,greatest(2,length(v_i::text)),'0') end;
        v_label:=initcap(replace(v_type,'_',' '))||' '||case when v_depth=1 then lpad(v_root::text,greatest(3,length(v_root::text)),'0') else v_path end;
        v_meta:=jsonb_build_object('warehouse_receipt_id',r.id,'editor_draft',false,'entry_mode','PACKING_BUILDER','inventory_control_level',case when v_is_package_stock then 'INVENTORY' else 'PACKAGING' end,'builder_root_number',v_root,'wr_details',case when v_is_package_stock then public.nodara_wr_shared_details(v_item->'details')||jsonb_build_object('packaging',jsonb_build_object('contents_quantity',(v_item->>'quantity')::numeric,'contents_uom',upper(trim(v_item->>'uom')),'contents_description',nullif(trim(v_item->>'description'),''))) else '{}'::jsonb end);
        insert into public.cargo_units(id,organization_id,job_id,parent_id,handling_unit_code,description,package_type,quantity,uom,status,processing_status,metadata,sku,part_number,lot_number,inventory_item_id)
        values(v_id,r.organization_id,r.job_id,v_parent_id,'HU-'||upper(substr(replace(v_id::text,'-',''),1,16)),v_label,v_type,1,v_uom,'received','processed',v_meta,nullif(trim(v_item->>'sku'),''),nullif(trim(v_item->>'part_number'),''),nullif(trim(v_item->>'lot'),''),nullif(v_item->>'inventory_item_id','')::uuid);
        v_ids:=array_append(v_ids,v_id);if v_depth=1 then v_roots:=array_append(v_roots,v_id);end if;
        v_next:=v_next||jsonb_build_array(jsonb_build_object('id',v_id,'path',v_path,'root_number',v_root));
      end loop;
    end loop;
    v_parents:=v_next;
  end loop;
  if v_control='items' then
    for v_parent in select value from jsonb_array_elements(v_parents) loop
      v_leaf_no:=v_leaf_no+1; v_parent_id:=nullif(v_parent->>'id','')::uuid;
      for v_item in select value from jsonb_array_elements(v_items) loop
        if v_item ? 'package_indices' and not (v_item->'package_indices' @> jsonb_build_array(v_leaf_no)) then continue;end if;
        v_id:=gen_random_uuid();v_qty:=(v_item->>'quantity')::numeric;v_uom:=upper(trim(v_item->>'uom'));
        v_meta:=jsonb_build_object('warehouse_receipt_id',r.id,'editor_draft',false,'entry_mode','PACKING_BUILDER','inventory_control_level','INVENTORY','wr_details',public.nodara_wr_shared_details(v_item->'details'));
        insert into public.cargo_units(id,organization_id,job_id,parent_id,handling_unit_code,description,package_type,quantity,uom,status,processing_status,metadata,sku,part_number,lot_number,inventory_item_id)
        values(v_id,r.organization_id,r.job_id,v_parent_id,'HU-'||upper(substr(replace(v_id::text,'-',''),1,16)),coalesce(nullif(trim(v_item->>'description'),''),nullif(trim(v_item->>'sku'),''),nullif(trim(v_item->>'part_number'),'')),'PIECE',v_qty,v_uom,'received','processed',v_meta,nullif(trim(v_item->>'sku'),''),nullif(trim(v_item->>'part_number'),''),nullif(trim(v_item->>'lot'),''),nullif(v_item->>'inventory_item_id','')::uuid);
        v_ids:=array_append(v_ids,v_id);if v_parent_id is null then v_roots:=array_append(v_roots,v_id);end if;
      end loop;
    end loop;
  end if;
  if nullif(trim(p_template_name),'') is not null then
    insert into public.wr_packing_templates(organization_id,customer_id,name,configuration) values(r.organization_id,v_customer,trim(p_template_name),jsonb_set(p_config,'{items}',(select jsonb_agg(value-'details'-'lot'-'save_product_defaults') from jsonb_array_elements(v_items))))
    on conflict(organization_id,customer_id,name) do update set configuration=excluded.configuration,updated_at=now();
  end if;
  v_result:=jsonb_build_object('count',cardinality(v_ids),'ids',v_ids,'root_ids',v_roots);
  insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id)
  values(r.organization_id,r.job_id,r.id,'WR_PACKING_BUILT',jsonb_build_object('request_id',p_request_id,'result',v_result,'configuration',p_config),auth.uid());
  return v_result;
end $function$
;
create or replace function public.nodara_wr_save_new_item(p_wr_id uuid,p_request uuid,p_data jsonb,p_location uuid default null)
returns public.cargo_units language plpgsql security invoker set search_path='' as $$
declare w public.warehouse_receipts;j public.jobs; u public.cargo_units; p public.cargo_units; actual_parent public.cargo_units; v_parent uuid; v_id uuid; v_cust uuid; v_role text; v_meta jsonb; v_payload jsonb; res jsonb; v_type text;
begin
 select * into w from public.warehouse_receipts where id=p_wr_id for update;
 if not found or auth.uid() is null or not public.is_org_member(w.organization_id) then raise exception 'Receipt access denied';end if;
 if p_request is null or jsonb_typeof(p_data) is distinct from 'object' or octet_length(p_data::text)>40000 then raise exception 'Invalid cargo data';end if;
 select * into u from public.cargo_units where organization_id=w.organization_id and job_id=w.job_id and metadata->>'unified_request_id'=p_request::text; if found then return u;end if;
 if w.completed_at is not null or lower(w.status::text) in ('completed','closed','cancelled','canceled') then raise exception 'Receipt is closed';end if;
 select * into j from public.jobs where id=w.job_id and organization_id=w.organization_id for update;
 v_cust:=nullif(p_data->>'customer_id','')::uuid;
 if v_cust is not null and not exists(select 1 from public.entities where organization_id=w.organization_id and id=v_cust) then raise exception 'Customer belongs to another workspace';end if;
 if j.customer_id is null and v_cust is not null then update public.jobs set customer_id=v_cust where id=j.id and organization_id=w.organization_id;
 elsif v_cust is not null and j.customer_id is distinct from v_cust then raise exception 'Receipt customer has changed. Reopen the receipt.';end if;
 p:=jsonb_populate_record(null::public.cargo_units,p_data);
 if p.quantity is null or p.quantity<=0 or p.quantity::text in ('NaN','Infinity','-Infinity') or exists(select 1 from unnest(array[p.weight_lb,p.length_in,p.width_in,p.height_in,p.units_per_parent]) x where x<0 or x::text in ('NaN','Infinity','-Infinity')) then raise exception 'Positive quantity and valid measurements required';end if;
 v_parent:=p.parent_id;
 if v_parent is not null then
  select * into actual_parent from public.cargo_units where organization_id=w.organization_id and job_id=w.job_id and id=v_parent for update;
  if not found then raise exception 'Container is no longer available';end if;
  if actual_parent.inventory_item_id is not null or coalesce(actual_parent.metadata->>'sealed_inventory','false')='true' or actual_parent.metadata->>'inventory_control_level'='INVENTORY' and exists(select 1 from public.cargo_units where parent_id=v_parent) then raise exception 'The parent controls stock. Use repack for existing inventory.';end if;
  if actual_parent.metadata->>'inventory_control_level' is distinct from 'PACKAGING' then
   update public.cargo_units set metadata=coalesce(metadata,'{}')||jsonb_build_object('inventory_control_level','PACKAGING','editor_draft',false),processing_status='processed' where id=v_parent and organization_id=w.organization_id;
  end if;
 end if;
 v_role:=coalesce(p.metadata->>'inventory_control_level','INVENTORY');if v_role='UNSPECIFIED' then v_role:='INVENTORY';end if;
 v_payload:=p_data||jsonb_build_object('inventory_control_level',v_role,'details',coalesce(p.metadata->'wr_details','{}'::jsonb),'description',coalesce(nullif(trim(p.description),''),nullif(trim(p.part_number),''),p.package_type));
 res:=public.nodara_wr_bulk_cargo(w.id,'create','{}'::uuid[],1,v_payload,true);
 v_id:=(res#>>'{ids,0}')::uuid;
 if v_id is null then raise exception 'Cargo not created';end if;
 update public.cargo_units set weight_lb=p.weight_lb,length_in=p.length_in,width_in=p.width_in,height_in=p.height_in,lot_number=p.lot_number,serial_number=p.serial_number,uin=p.uin,units_per_parent=p.units_per_parent,gross_weight_basis=coalesce(p.gross_weight_basis,'LINE_TOTAL'),dimension_basis=coalesce(p.dimension_basis,'PER_UNIT'),track_individually=coalesce(p.track_individually,false),label_profile=p.label_profile,
 metadata=metadata||jsonb_strip_nulls(jsonb_build_object('unified_request_id',p_request::text,'entry_mode','UNIFIED_RECEIVING','input_weight_unit',p.metadata->'input_weight_unit','input_dimension_unit',p.metadata->'input_dimension_unit','weight_basis',p.metadata->'weight_basis'))
 where organization_id=w.organization_id and id=v_id returning * into u;
 if p_location is not null then
  if v_parent is not null then raise exception 'Contents inherit the parent warehouse location';end if;
  perform public.move_cargo_location_atomic(v_id,p_location,'PUTAWAY','WAREHOUSE_RECEIPT',w.id,'Receiving location');
  select * into u from public.cargo_units where organization_id=w.organization_id and id=v_id;
 end if;
 return u;
end $$;
revoke all on function public.nodara_wr_save_new_item(uuid,uuid,jsonb,uuid) from public,anon;
grant execute on function public.nodara_wr_save_new_item(uuid,uuid,jsonb,uuid) to authenticated;
