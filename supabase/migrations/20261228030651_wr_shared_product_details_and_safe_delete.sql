-- Inventory details are snapshots of this receipt, not shipment data stored in reusable templates.
create or replace function public.nodara_wr_shared_details(p_details jsonb)
returns jsonb language plpgsql immutable security invoker set search_path='' as $$
declare d jsonb:=coalesce(p_details,'{}'::jsonb); result jsonb:='{}'::jsonb; g text; k text; v jsonb; group_result jsonb; groups jsonb:='{"commercial":["po","so","invoice","value","currency","value_basis"],"customs":["hts","origin","manufacturer","entry","inbond","admission","zone_status","customs_notes"],"export":["schedule_b","itn","eccn","license","export_notes"],"hazmat":["un","shipping_name","class","packing_group","emergency_phone","dg_notes"],"notes":["text"]}'::jsonb;
begin
 if jsonb_typeof(d)<>'object' or octet_length(d::text)>16000 then raise exception 'Invalid shared cargo details';end if;
 for g in select jsonb_object_keys(groups) loop
  if not d?g then continue;end if;
  if jsonb_typeof(d->g)<>'object' then raise exception 'Invalid cargo detail group';end if;
  group_result:='{}'::jsonb;
  for k in select jsonb_array_elements_text(groups->g) loop
    v:=d->g->k;
    if v is null or v='null'::jsonb or v='""'::jsonb then continue;end if;
    if jsonb_typeof(v) not in ('string','number') or length(v#>>'{}')>2000 then raise exception 'Invalid or oversized cargo detail';end if;
    if g='commercial' and k='value' then
      if (v#>>'{}') !~ '^[0-9]+(\.[0-9]+)?$' or (v#>>'{}')::numeric>1000000000000 then raise exception 'Declared unit value must be a valid nonnegative amount';end if;
    end if;
    if k<>'value_basis' then group_result:=group_result||jsonb_build_object(k,v);end if;
  end loop;
  if g='commercial' and group_result?'value' then group_result:=group_result||'{"value_basis":"unit"}'::jsonb;end if;
  if group_result<>'{}'::jsonb then result:=result||jsonb_build_object(g,group_result);end if;
 end loop;
 return result;
end $$;
revoke all on function public.nodara_wr_shared_details(jsonb) from public,anon;
grant execute on function public.nodara_wr_shared_details(jsonb) to authenticated;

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
  v_prior jsonb; v_result jsonb; v_meta jsonb; v_product uuid; v_is_package_stock boolean; v_details jsonb;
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
  if v_control='items' then v_rows:=v_rows+v_mult*jsonb_array_length(v_items);end if;
  if v_rows>500 then raise exception 'A build may create up to 500 actual records. Split larger receipts into several builds.';end if;
  for v_item in select value from jsonb_array_elements(v_items) loop
    v_qty:=nullif(v_item->>'quantity','')::numeric;v_uom:=upper(trim(coalesce(v_item->>'uom','')));
    if v_qty is null or v_qty::text in ('NaN','Infinity','-Infinity') or v_qty<=0 or v_qty>1000000000 or v_uom='' or length(v_uom)>30 then raise exception 'Every inventory line needs a positive quantity and unit.';end if;
    if coalesce(nullif(trim(v_item->>'sku'),''),nullif(trim(v_item->>'part_number'),''),nullif(trim(v_item->>'description'),'')) is null then raise exception 'Every inventory line needs a SKU, part number, or description.';end if;
    if length(coalesce(v_item->>'sku',''))>200 or length(coalesce(v_item->>'part_number',''))>200 or length(coalesce(v_item->>'description',''))>1000 or length(coalesce(v_item->>'lot',''))>200 then raise exception 'An item detail is too long.';end if;
    v_details:=public.nodara_wr_shared_details(v_item->'details');
    v_product:=nullif(v_item->>'inventory_item_id','')::uuid;
    if v_product is not null and not exists(select 1 from public.inventory_items where id=v_product and organization_id=r.organization_id and owner_entity_id=v_customer) then raise exception 'Inventory item does not belong to this customer.' using errcode='42501';end if;
    if v_product is not null and not exists(select 1 from public.inventory_items where id=v_product and upper(trim(base_uom))=case when v_control='package' then upper(trim(v_levels->(v_depths-1)->>'uom')) else v_uom end) then raise exception 'The selected inventory master uses a different stock unit. Choose a matching unit or enter a one-time item.';end if;
  end loop;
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
      v_parent_id:=nullif(v_parent->>'id','')::uuid;
      for v_item in select value from jsonb_array_elements(v_items) loop
        v_id:=gen_random_uuid();v_qty:=(v_item->>'quantity')::numeric;v_uom:=upper(trim(v_item->>'uom'));
        v_meta:=jsonb_build_object('warehouse_receipt_id',r.id,'editor_draft',false,'entry_mode','PACKING_BUILDER','inventory_control_level','INVENTORY','wr_details',public.nodara_wr_shared_details(v_item->'details'));
        insert into public.cargo_units(id,organization_id,job_id,parent_id,handling_unit_code,description,package_type,quantity,uom,status,processing_status,metadata,sku,part_number,lot_number,inventory_item_id)
        values(v_id,r.organization_id,r.job_id,v_parent_id,'HU-'||upper(substr(replace(v_id::text,'-',''),1,16)),coalesce(nullif(trim(v_item->>'description'),''),nullif(trim(v_item->>'sku'),''),nullif(trim(v_item->>'part_number'),'')),'PIECE',v_qty,v_uom,'received','processed',v_meta,nullif(trim(v_item->>'sku'),''),nullif(trim(v_item->>'part_number'),''),nullif(trim(v_item->>'lot'),''),nullif(v_item->>'inventory_item_id','')::uuid);
        v_ids:=array_append(v_ids,v_id);if v_parent_id is null then v_roots:=array_append(v_roots,v_id);end if;
      end loop;
    end loop;
  end if;
  if nullif(trim(p_template_name),'') is not null then
    insert into public.wr_packing_templates(organization_id,customer_id,name,configuration) values(r.organization_id,v_customer,trim(p_template_name),jsonb_set(p_config,'{items}',(select jsonb_agg(value-'details'-'lot') from jsonb_array_elements(v_items))))
    on conflict(organization_id,customer_id,name) do update set configuration=excluded.configuration,updated_at=now();
  end if;
  v_result:=jsonb_build_object('count',cardinality(v_ids),'ids',v_ids,'root_ids',v_roots);
  insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id)
  values(r.organization_id,r.job_id,r.id,'WR_PACKING_BUILT',jsonb_build_object('request_id',p_request_id,'result',v_result,'configuration',p_config),auth.uid());
  return v_result;
end $function$
;
CREATE OR REPLACE FUNCTION public.nodara_wr_bulk_cargo(p_wr_id uuid, p_action text, p_ids uuid[] DEFAULT '{}'::uuid[], p_count integer DEFAULT 1, p_payload jsonb DEFAULT '{}'::jsonb, p_include_contents boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  r public.warehouse_receipts%rowtype;
  src public.cargo_units%rowtype;
  v_ids uuid[] := '{}'::uuid[];
  v_objects uuid[] := '{}'::uuid[];
  v_created uuid[] := '{}'::uuid[];
  v_map jsonb; v_new uuid; v_parent uuid;
  v_qty numeric; v_role text; v_type text; v_uom text; v_draft boolean;
  v_total integer; v_product uuid; v_customer uuid; v_details jsonb; v_n integer; v_action text:=lower(p_action);
begin
  select * into r from public.warehouse_receipts where id=p_wr_id for update;
  if r.id is null or auth.uid() is null or not public.is_org_member(r.organization_id) then
    raise exception 'Receipt access denied' using errcode='42501';
  end if;
  if r.completed_at is not null or lower(r.status::text) in ('completed','cancelled','canceled','closed') then
    raise exception 'Bulk cargo changes require an open warehouse receipt.';
  end if;
  if v_action not in ('create','duplicate','delete') or v_action is null then raise exception 'Unknown bulk cargo action';end if;
  if v_action<>'delete' and (p_count is null or p_count<1 or p_count>100) then
    raise exception 'Choose between 1 and 100 copies or new lines per operation.';
  end if;

  if v_action='create' then
    v_parent:=nullif(p_payload->>'parent_id','')::uuid;
    v_type:=upper(trim(coalesce(p_payload->>'package_type','')));
    v_uom:=upper(trim(coalesce(p_payload->>'uom','')));
    v_role:=coalesce(nullif(p_payload->>'inventory_control_level',''),'UNSPECIFIED');
    v_qty:=nullif(p_payload->>'quantity','')::numeric;
    if v_type='' or length(v_type)>100 or v_uom='' or length(v_uom)>30 or v_qty is null or v_qty<=0 or v_qty::text in ('NaN','Infinity','-Infinity') then
      raise exception 'Select a package type and enter a positive finite quantity per cargo line.';
    end if;
    if v_role not in ('UNSPECIFIED','PACKAGING','INVENTORY') then raise exception 'Invalid inventory role';end if;
    if v_parent is not null then
      if not exists(select 1 from public.cargo_units where id=v_parent and job_id=r.job_id and organization_id=r.organization_id) then
        raise exception 'The selected container does not belong to this receipt' using errcode='42501';
      end if;
      if v_role='INVENTORY' and exists(
        with recursive ancestors(id,parent_id,role) as (
          select id,parent_id,metadata->>'inventory_control_level' from public.cargo_units where id=v_parent and job_id=r.job_id and organization_id=r.organization_id
          union select c.id,c.parent_id,c.metadata->>'inventory_control_level' from public.cargo_units c join ancestors a on c.id=a.parent_id where c.job_id=r.job_id and c.organization_id=r.organization_id
        )select 1 from ancestors where role='INVENTORY'
      ) then raise exception 'An ancestor already controls inventory. Choose Packaging or Unspecified.';end if;
    end if;
    v_details:=public.nodara_wr_shared_details(p_payload->'details');
    if nullif(trim(p_payload->>'notes'),'') is not null then v_details:=v_details||jsonb_build_object('notes',jsonb_build_object('text',nullif(trim(p_payload->>'notes'),'')));end if;
    v_product:=nullif(p_payload->>'inventory_item_id','')::uuid;
    select customer_id into v_customer from public.jobs where id=r.job_id and organization_id=r.organization_id;
    if v_product is not null and (v_role<>'INVENTORY' or not exists(select 1 from public.inventory_items where id=v_product and organization_id=r.organization_id and owner_entity_id=v_customer and upper(trim(base_uom))=v_uom)) then raise exception 'Select a matching inventory master and stock unit for this customer.';end if;
    for i in 1..p_count loop
      v_new:=gen_random_uuid();
      insert into public.cargo_units(id,organization_id,job_id,parent_id,handling_unit_code,package_type,quantity,uom,description,sku,part_number,inventory_item_id,status,processing_status,metadata)
      values(v_new,r.organization_id,r.job_id,v_parent,'HU-'||upper(substr(replace(v_new::text,'-',''),1,12)),v_type,v_qty,v_uom,
        nullif(trim(p_payload->>'description'),''),nullif(trim(p_payload->>'sku'),''),nullif(trim(p_payload->>'part_number'),''),v_product,
        'received','processed',jsonb_build_object('editor_draft',false,'entry_mode','BATCH','inventory_control_level',v_role,'wr_details',v_details));
      v_created:=array_append(v_created,v_new);
    end loop;
    v_total:=cardinality(v_created);
  else
    if coalesce(cardinality(p_ids),0)=0 then raise exception 'Select at least one cargo line.';end if;
    select count(distinct id) into v_n from public.cargo_units where id=any(p_ids) and job_id=r.job_id and organization_id=r.organization_id;
    if v_n<>(select count(distinct x) from unnest(p_ids) x) or array_position(p_ids,null) is not null then raise exception 'One or more selected cargo lines are not available on this receipt.' using errcode='42501';end if;
    with recursive tree(id) as (
      select id from public.cargo_units where id=any(p_ids) and job_id=r.job_id and organization_id=r.organization_id
      union
      select c.id from public.cargo_units c join tree t on c.parent_id=t.id
        where c.job_id=r.job_id and c.organization_id=r.organization_id and (v_action='delete' or p_include_contents)
    ) select coalesce(array_agg(id),'{}'::uuid[]) into v_ids from tree;
    v_total:=cardinality(v_ids);
    if v_action='duplicate' then
      if v_total*p_count>500 then raise exception 'This operation would create more than 500 lines. Use smaller batches.';end if;
      -- Process parent before child. When contents are excluded, every selected line remains a sibling.
      for i in 1..p_count loop
        v_map:='{}'::jsonb;
        for src in
          with recursive ordered(id,depth,path) as (
            select c.id,0,array[c.id] from public.cargo_units c
            where c.id=any(v_ids) and (not p_include_contents or c.parent_id is null or not(c.parent_id=any(v_ids)))
            union all
            select c.id,o.depth+1,o.path||c.id from public.cargo_units c join ordered o on c.parent_id=o.id
            where p_include_contents and c.id=any(v_ids) and not(c.id=any(o.path))
          ) select u.* from ordered o join public.cargo_units u on u.id=o.id order by o.depth,u.created_at,u.id
        loop
          v_new:=gen_random_uuid();
          v_parent:=case when p_include_contents and v_map ? coalesce(src.parent_id::text,'') then (v_map->>src.parent_id::text)::uuid else src.parent_id end;
          v_draft:=src.processing_status<>'processed' or coalesce(src.metadata->>'editor_draft','false')='true' or nullif(src.serial_number,'') is not null or nullif(src.uin,'') is not null;
          insert into public.cargo_units(id,organization_id,job_id,parent_id,handling_unit_code,description,package_type,quantity,weight_lb,length_in,width_in,height_in,status,sku,part_number,lot_number,uom,units_per_parent,track_individually,inventory_item_id,label_profile,dimension_basis,gross_weight_basis,measurement_status,processing_status,metadata)
          values(v_new,r.organization_id,r.job_id,v_parent,'HU-'||upper(substr(replace(v_new::text,'-',''),1,12)),src.description,src.package_type,src.quantity,src.weight_lb,src.length_in,src.width_in,src.height_in,'received',src.sku,src.part_number,src.lot_number,src.uom,src.units_per_parent,src.track_individually,src.inventory_item_id,src.label_profile,src.dimension_basis,src.gross_weight_basis,'UNVERIFIED',case when v_draft then 'pending' else 'processed' end,
            jsonb_build_object('editor_draft',v_draft,'entry_mode','DUPLICATE','inventory_control_level',coalesce(src.metadata->>'inventory_control_level','UNSPECIFIED'),'wr_details',coalesce(src.metadata->'wr_details','{}'::jsonb))||
            jsonb_strip_nulls(jsonb_build_object('input_weight_unit',src.metadata->'input_weight_unit','input_dimension_unit',src.metadata->'input_dimension_unit','weight_basis',src.metadata->'weight_basis')));
          v_map:=v_map||jsonb_build_object(src.id::text,v_new);
          v_created:=array_append(v_created,v_new);
        end loop;
        if (select count(*) from jsonb_object_keys(v_map))<>v_total then raise exception 'Invalid cargo hierarchy. No copies were created.';end if;
      end loop;
      v_total:=cardinality(v_created);
    else
      -- Do not silently erase downstream inventory, compliance, release, document or movement history.
      if exists(select 1 from public.cargo_units where id=any(v_ids) and (lower(status::text) not in ('expected','received') or (cargo_object_id is not null and cargo_object_id<>id))) then
        raise exception 'One or more cargo lines are already in inventory or a downstream operation. Reverse that operation before deleting.';
      end if;
      if exists(select 1 from public.cargo_objects where id=any(v_ids) and (organization_id<>r.organization_id or source_type<>'WAREHOUSE_RECEIPT' or source_id is distinct from r.id)) then raise exception 'Cargo has a different source record; deletion blocked.';end if;
      select coalesce(array_agg(id),'{}'::uuid[]) into v_objects from public.cargo_objects where id=any(v_ids) and organization_id=r.organization_id;
      if exists(select 1 from public.cargo_units where parent_id=any(v_ids) and not(id=any(v_ids))) or
         exists(select 1 from public.cargo_objects where parent_cargo_id=any(v_objects) and not(id=any(v_objects))) or
         exists(select 1 from public.cargo_allocations where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.cargo_release_lines where cargo_unit_id=any(v_ids) or requested_cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.cargo_release_pick_events where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.inventory_movements where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.inventory_transactions where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.cargo_location_movements where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.receipt_lines where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.documents where cargo_unit_id=any(v_ids) or cargo_object_id=any(v_objects)) or
         exists(select 1 from public.document_groups where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.warehouse_receipt_attachments where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.document_links where cargo_object_id=any(v_objects)) or
         exists(select 1 from public.compliance_requirements where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.receiving_controls where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.operational_flags where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.exceptions where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.workflow_events where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.measurements where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.label_prints where cargo_unit_id=any(v_ids)) or
         exists(select 1 from public.cargo_assignments where cargo_object_id=any(v_objects) and not(transaction_type='WAREHOUSE_RECEIPT' and transaction_id=r.id and assignment_role='SOURCE')) or
         exists(select 1 from public.cargo_events where cargo_object_id=any(v_objects) or from_cargo_id=any(v_objects) or to_cargo_id=any(v_objects)) or
         exists(select 1 from public.consolidation_container_cargo where cargo_object_id=any(v_objects)) or
         exists(select 1 from public.ftz_admission_reconciliation where cargo_object_id=any(v_objects)) or
         exists(select 1 from public.ftz_inventory_identity_cargo where cargo_object_id=any(v_objects)) or
         exists(select 1 from public.ftz_disposition_lines where cargo_object_id=any(v_objects)) or
         exists(select 1 from public.ftz_inventory_ledger where cargo_object_id=any(v_objects))
      then raise exception 'Cargo has recorded operations, attachments, compliance or downstream links. Resolve those records before deleting; nothing was removed.';end if;
      delete from public.cargo_units where id=any(v_ids) and job_id=r.job_id and organization_id=r.organization_id;
      get diagnostics v_n=row_count;
      if v_n<>v_total then raise exception 'Not all selected cargo could be deleted; no changes were made.';end if;
      delete from public.cargo_objects where id=any(v_objects) and organization_id=r.organization_id and source_type='WAREHOUSE_RECEIPT' and source_id=r.id;
      get diagnostics v_n=row_count;
      if v_n<>cardinality(v_objects) then raise exception 'The cargo mirror could not be deleted; no changes were made.';end if;
    end if;
  end if;
  insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id)
  values(r.organization_id,r.job_id,r.id,case v_action when 'create' then 'CARGO_BATCH_CREATED' when 'duplicate' then 'CARGO_DUPLICATED' else 'CARGO_BATCH_DELETED' end,
    jsonb_build_object('count',v_total,'created_ids',v_created,'selected_ids',p_ids),auth.uid());
  return jsonb_build_object('count',v_total,'ids',v_created);
end $function$
;
-- Review and execute the same deletion plan in one database transaction.
create table public.wr_deletion_history (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null references public.organizations(id),
 warehouse_receipt_id uuid not null,
 receipt_number text not null,
 actor_id uuid not null default auth.uid(),
 deleted_at timestamptz not null default now(),
 impact jsonb not null
);
alter table public.wr_deletion_history enable row level security;
revoke all on table public.wr_deletion_history from public,anon,authenticated;
grant select,insert on table public.wr_deletion_history to authenticated;
create policy wr_deletion_history_read on public.wr_deletion_history for select to authenticated using(public.is_org_member(organization_id));
create policy wr_deletion_history_insert on public.wr_deletion_history for insert to authenticated with check(public.is_org_member(organization_id) and actor_id=auth.uid());

create or replace function public.nodara_wr_delete_checked(p_wr_id uuid, p_confirmation text default null, p_expected jsonb default null)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
 r public.warehouse_receipts%rowtype; o uuid; tx uuid;
 units uuid[]; objects uuid[]; lines uuid[]; releases uuid[]; ships uuid[]; docs uuid[]; links uuid[];
 blockers text[]:='{}'; impact jsonb; cr_info jsonb; ship_info jsonb; d_count int; a_count int; n int;
begin
 select * into r from public.warehouse_receipts where id=p_wr_id for update;
 if r.id is null or auth.uid() is null or not public.is_org_member(r.organization_id) then raise exception 'Receipt access denied' using errcode='42501';end if;
 o:=r.organization_id;
 if exists(select 1 from public.warehouse_receipts where job_id=r.job_id and id<>r.id) then raise exception 'More than one receipt shares this job. Separate them before deletion.';end if;
 select id into tx from public.transactions where organization_id=o and transaction_type='WAREHOUSE_RECEIPT' and domain_record_id=r.id;
 perform 1 from public.cargo_units where organization_id=o and job_id=r.job_id order by id for update;
 select coalesce(array_agg(id order by id),'{}') into units from public.cargo_units where organization_id=o and job_id=r.job_id;
 select coalesce(array_agg(id order by id),'{}') into objects from public.cargo_objects where organization_id=o and ((source_type in ('WR','WAREHOUSE_RECEIPT') and source_id=r.id) or id=any(units) or id in(select cargo_object_id from public.cargo_units where id=any(units)));
 perform 1 from public.cargo_objects where id=any(objects) order by id for update;
 select coalesce(array_agg(id order by id),'{}') into lines from public.cargo_release_lines where organization_id=o and (cargo_unit_id=any(units) or requested_cargo_unit_id=any(units));
 select coalesce(array_agg(distinct z order by z),'{}') into releases from (
  select cargo_release_id z from public.cargo_release_lines where id=any(lines)
  union select transaction_id from public.cargo_assignments where organization_id=o and cargo_object_id=any(objects) and transaction_type='CARGO_RELEASE' and status<>'REMOVED'
  union select case when source_id=r.id then target_id else source_id end from public.operational_links where organization_id=o and active and ((source_id=r.id and target_type='CARGO_RELEASE') or (target_id=r.id and source_type='CARGO_RELEASE'))
 ) s;
 select coalesce(array_agg(distinct z order by z),'{}') into ships from (
  select transaction_id z from public.cargo_assignments where organization_id=o and cargo_object_id=any(objects) and transaction_type='SHIPMENT' and status<>'REMOVED'
  union select case when source_id=r.id then target_id else source_id end from public.operational_links where organization_id=o and active and ((source_id=r.id and target_type='SHIPMENT') or (target_id=r.id and source_type='SHIPMENT'))
 ) s;
 perform 1 from public.cargo_releases where organization_id=o and id=any(releases) order by id for update;
 perform 1 from public.shipments where organization_id=o and id=any(ships) order by id for update;
 perform 1 from public.cargo_release_lines where id=any(lines) order by id for update;
 select coalesce(array_agg(id order by id),'{}') into docs from public.documents where organization_id=o and (warehouse_receipt_id=r.id or job_id=r.job_id or cargo_unit_id=any(units) or transaction_id=tx);
 select coalesce(array_agg(id order by id),'{}') into links from public.operational_links where organization_id=o and ((source_id=r.id and source_type in ('WR','WAREHOUSE_RECEIPT')) or (target_id=r.id and target_type in ('WR','WAREHOUSE_RECEIPT')));
 -- Never erase posted or shared history. Unposted allocations and shipment links may be removed.
 if exists(select 1 from public.cargo_units where id=any(units) and lower(status::text) in ('released','shipped','picked')) then blockers:=array_append(blockers,'Cargo has already been picked or departed. Reverse that movement first.');end if;
 if exists(select 1 from public.cargo_releases where id=any(releases) and (upper(status) not in ('DRAFT','ALLOCATED','READY','CANCELLED','CANCELED') or signed_at is not null or confirmed_at is not null or pod_completed_at is not null)) then blockers:=array_append(blockers,'A linked Cargo Release is posted or signed. Reverse or void it first.');end if;
 if exists(select 1 from public.cargo_release_lines where id=any(lines) and (coalesce(picked_quantity,0)>0 or picked_at is not null or staged_at is not null))
 or exists(select 1 from public.cargo_release_pick_events where cargo_unit_id=any(units) or cargo_release_line_id=any(lines))
 or exists(select 1 from public.cargo_release_evidence where cargo_release_line_id=any(lines))
 or exists(select 1 from public.ftz_disposition_lines where cargo_release_line_id=any(lines))
 then blockers:=array_append(blockers,'Release picking, evidence or disposition history exists. Preserve this record and use the release reversal workflow.');end if;
 if exists(select 1 from public.shipments where id=any(ships) and (upper(status) not in ('DRAFT','BOOKED','CANCELLED','CANCELED') or actual_departure is not null or actual_arrival is not null))
 or exists(select 1 from public.shipment_document_issues where shipment_id=any(ships) and upper(status) in ('ISSUED','VOID'))
 then blockers:=array_append(blockers,'A linked shipment has departed or issued documents. Cancel or void through the shipment workflow.');end if;
 if exists(select 1 from public.ftz_admission_receipts where warehouse_receipt_id=r.id)
 or exists(select 1 from public.ftz_inventory_ledger where cargo_object_id=any(objects))
 or exists(select 1 from public.ftz_inventory_identity_cargo where cargo_object_id=any(objects))
 or exists(select 1 from public.ftz_disposition_lines where cargo_object_id=any(objects))
 or exists(select 1 from public.ftz_admission_reconciliation where cargo_object_id=any(objects))
 then blockers:=array_append(blockers,'FTZ admission or ledger history exists. Use the FTZ correction workflow.');end if;
 if exists(select 1 from public.inventory_movements where cargo_unit_id=any(units))
 or exists(select 1 from public.inventory_transactions where cargo_unit_id=any(units))
 or exists(select 1 from public.inventory_balances b join public.cargo_units u on u.inventory_item_id=b.inventory_item_id and u.organization_id=b.organization_id and u.warehouse_location_id is not distinct from b.warehouse_location_id and u.lot_number is not distinct from b.lot_number where u.id=any(units) and (b.quantity_base<>0 or b.quantity_reserved<>0))
 then blockers:=array_append(blockers,'Posted inventory balances or movement history exist. Reverse the stock movement first.');end if;
 if exists(select 1 from public.cargo_allocations a where a.cargo_unit_id=any(units) and not(a.cargo_release_line_id=any(lines))) then blockers:=array_append(blockers,'Cargo has an allocation belonging to another transaction. Remove that allocation first.');end if;
 if exists(select 1 from public.cargo_units where parent_id=any(units) and not(id=any(units))) or exists(select 1 from public.cargo_objects where parent_cargo_id=any(objects) and not(id=any(objects))) or exists(select 1 from public.cargo_units where cargo_object_id=any(objects) and not(id=any(units))) then blockers:=array_append(blockers,'Some cargo is shared with another receipt. Separate it first.');end if;
 if exists(select 1 from public.cargo_assignments where cargo_object_id=any(objects) and status<>'REMOVED' and transaction_type not in ('WR','WAREHOUSE_RECEIPT','CARGO_RELEASE','SHIPMENT'))
 or exists(select 1 from public.consolidation_container_cargo where cargo_object_id=any(objects))
 or exists(select 1 from public.consolidation_house_sources where warehouse_receipt_id=r.id)
 or exists(select 1 from public.transport_receiving_links where warehouse_receipt_id=r.id)
 or exists(select 1 from public.transport_order_cargo where cargo_unit_id=any(units) or (source_type in ('WR','WAREHOUSE_RECEIPT') and source_id=r.id))
 then blockers:=array_append(blockers,'Cargo belongs to a consolidation or transport movement. Detach it in that module first.');end if;
 if exists(select 1 from public.operational_links where id=any(links) and active and (case when source_id=r.id then target_type else source_type end) not in ('CARGO_RELEASE','SHIPMENT')) then blockers:=array_append(blockers,'A different operational workflow is linked. Remove that link first.');end if;
 if exists(select 1 from public.documents where id=any(docs) and (regulatory or ftz_controlled))
 or exists(select 1 from public.document_links where document_id=any(docs) and ((transaction_id is not null and transaction_id is distinct from tx) or (cargo_object_id is not null and not(cargo_object_id=any(objects))) or entity_id is not null or (context_id is not null and context_id<>r.id and not(context_id=any(objects)) and not(context_id=any(units)))))
 or exists(select 1 from public.document_activity where document_id=any(docs))
 or exists(select 1 from public.signature_requests where document_id=any(docs) or transaction_id=tx or target_id=r.id)
 or exists(select 1 from public.instruction_document_snapshots where document_id=any(docs))
 or exists(select 1 from public.ftz_document_links where document_id=any(docs))
 then blockers:=array_append(blockers,'Protected, shared or audited documents are linked. Remove or archive them through Documents before deletion.');end if;
 if exists(select 1 from public.charges where job_id=r.job_id)
 or exists(select 1 from public.operational_charges where transaction_id=tx or originating_transaction_id=tx or bill_on_transaction_id=tx or (source_id=r.id and source_type in ('WR','WAREHOUSE_RECEIPT')))
 or exists(select 1 from public.quote_transaction_links where transaction_id=tx)
 or exists(select 1 from public.custody_transfers where warehouse_receipt_id=r.id)
 or exists(select 1 from public.instruction_requests where source_id=r.id and source_type in ('WR','WAREHOUSE_RECEIPT'))
 then blockers:=array_append(blockers,'Billing, instructions or custody history is linked. Resolve it before deletion.');end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'number',c.release_number,'status',c.status,'lines_removed',(select count(*) from public.cargo_release_lines l where l.cargo_release_id=c.id and l.id=any(lines)),'lines_kept',(select count(*) from public.cargo_release_lines l where l.cargo_release_id=c.id and not(l.id=any(lines)))) order by c.id),'[]') into cr_info from public.cargo_releases c where c.id=any(releases) and c.organization_id=o;
 select coalesce(jsonb_agg(jsonb_build_object('id',s.id,'number',s.shipment_number,'status',s.status,'lines_removed',(select count(*) from public.cargo_assignments a where a.transaction_type='SHIPMENT' and a.transaction_id=s.id and a.cargo_object_id=any(objects) and a.status<>'REMOVED')) order by s.id),'[]') into ship_info from public.shipments s where s.id=any(ships) and s.organization_id=o;
 select count(*) into a_count from public.cargo_assignments where cargo_object_id=any(objects) or (transaction_type in ('WR','WAREHOUSE_RECEIPT') and transaction_id=r.id);
 impact:=jsonb_build_object('receipt_number',r.receipt_number,'cargo_count',cardinality(units),'cargo_object_count',cardinality(objects),'document_count',cardinality(docs),'assignment_count',a_count,'releases',cr_info,'shipments',ship_info,'blockers',to_jsonb(blockers),'fingerprint',md5(concat_ws('|',units::text,objects::text,lines::text,docs::text,links::text,cr_info::text,ship_info::text,r.updated_at::text,a_count::text)));
 if p_confirmation is null then return impact;end if;
 if p_confirmation is distinct from r.receipt_number or p_expected is distinct from impact then raise exception 'The receipt or its dependencies changed. Review the deletion plan again.';end if;
 if cardinality(blockers)>0 then raise exception '%',array_to_string(blockers,' ');end if;
 -- Remove only lines/links belonging to this receipt; keep CR and shipment headers, other cargo and master records.
 delete from public.cargo_allocations where organization_id=o and cargo_release_line_id=any(lines);
 delete from public.cargo_release_lines where organization_id=o and id=any(lines);
 update public.cargo_releases c set status='DRAFT',updated_at=now() where c.organization_id=o and c.id=any(releases) and c.status in ('ALLOCATED','READY') and not exists(select 1 from public.cargo_release_lines l where l.cargo_release_id=c.id);
 update public.shipments set metadata=coalesce(metadata,'{}')||jsonb_build_object('cargo_review_required',true,'last_removed_wr',r.receipt_number),updated_at=now() where organization_id=o and id=any(ships);
 delete from public.cargo_assignments where organization_id=o and (cargo_object_id=any(objects) or (transaction_type in ('WR','WAREHOUSE_RECEIPT') and transaction_id=r.id));
 delete from public.cargo_events where organization_id=o and (cargo_object_id=any(objects) or (transaction_type in ('WR','WAREHOUSE_RECEIPT') and transaction_id=r.id));
 delete from public.operational_links where organization_id=o and id=any(links);
 delete from public.operations_request_transactions where organization_id=o and warehouse_receipt_id=r.id;
 delete from public.receipt_lines where organization_id=o and (warehouse_receipt_id=r.id or cargo_unit_id=any(units));
 delete from public.warehouse_space_allocations where organization_id=o and ((transaction_type in ('WR','WAREHOUSE_RECEIPT') and transaction_id=r.id) or handling_unit_id=any(units));
 delete from public.warehouse_visits where organization_id=o and warehouse_receipt_id=r.id;
 delete from public.documents where organization_id=o and id=any(docs);
 delete from public.warehouse_receipts where organization_id=o and id=r.id;
 get diagnostics n=row_count;
 if n<>1 then raise exception 'Receipt deletion not authorized';end if;
 delete from public.jobs where organization_id=o and id=r.job_id;
 get diagnostics n=row_count;
 if n<>1 then raise exception 'Job deletion not authorized';end if;
 delete from public.cargo_objects where organization_id=o and id=any(objects);
 if exists(select 1 from public.cargo_objects where id=any(objects)) then raise exception 'Cargo removal not authorized';end if;
 insert into public.wr_deletion_history(organization_id,warehouse_receipt_id,receipt_number,impact) values(o,r.id,r.receipt_number,impact);
 return impact||jsonb_build_object('deleted',true);
end $$;
revoke all on function public.nodara_wr_delete_checked(uuid,text,jsonb) from public,anon;
grant execute on function public.nodara_wr_delete_checked(uuid,text,jsonb) to authenticated;
