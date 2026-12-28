
-- Reusable product classification; no transactional references or receipt-specific values.
create or replace function public.nodara_wr_reusable_details(p_details jsonb)
returns jsonb language sql immutable security invoker set search_path='' as $$
 select coalesce(jsonb_object_agg(g,fields),'{}') from (
  select g,jsonb_object_agg(k,v) fields
  from jsonb_each(case when jsonb_typeof(p_details)='object' then p_details else '{}'::jsonb end) a(g,d)
  cross join lateral jsonb_each(case when jsonb_typeof(d)='object' then d else '{}'::jsonb end) b(k,v)
  where ((g='customs' and k in ('hts','origin','manufacturer','customs_notes'))
     or (g='export' and k in ('schedule_b','eccn','export_notes'))
     or (g='hazmat' and k in ('un','shipping_name','class','packing_group','emergency_phone','dg_notes')))
    and jsonb_typeof(v) in ('string','number') and length(trim(v#>>'{}')) between 1 and 2000
  group by g
 ) s
$$;
create or replace function public.nodara_wr_merge_details(p_base jsonb,p_overrides jsonb)
returns jsonb language sql immutable security invoker set search_path='' as $$
 select coalesce(jsonb_object_agg(k,coalesce(p_base->k,'{}')||coalesce(p_overrides->k,'{}')),'{}')
 from (select jsonb_object_keys(coalesce(p_base,'{}')) k union select jsonb_object_keys(coalesce(p_overrides,'{}')) k) groups
$$;
create or replace function public.nodara_wr_product_classification(p_metadata jsonb)
returns jsonb language sql immutable security invoker set search_path='' as $$
 select public.nodara_wr_merge_details(
  public.nodara_wr_reusable_details(jsonb_build_object('customs',jsonb_build_object('hts',p_metadata->'hs_code','origin',p_metadata->'country_origin','manufacturer',p_metadata->'manufacturer_id'),'export',jsonb_build_object('schedule_b',p_metadata->'schedule_b','eccn',p_metadata->'eccn'))),
  public.nodara_wr_reusable_details(p_metadata->'wr_product_defaults'))
$$;
create or replace function public.nodara_wr_search_products(p_wr_id uuid,p_query text default '',p_stock_uom text default null)
returns setof public.inventory_items language sql stable security invoker set search_path='' as $$
 select i.* from public.warehouse_receipts r join public.jobs j on j.id=r.job_id and j.organization_id=r.organization_id
 join public.inventory_items i on i.organization_id=r.organization_id
 where r.id=p_wr_id and auth.uid() is not null and public.is_org_member(r.organization_id)
 and (coalesce(i.owner_entity_id,i.entity_id) is null or coalesce(i.owner_entity_id,i.entity_id)=j.customer_id)
 and (p_stock_uom is null or upper(trim(i.base_uom))=upper(trim(p_stock_uom)))
 and (trim(coalesce(p_query,''))='' or strpos(lower(concat_ws(' ',i.part_number,i.sku,i.description,i.metadata->>'barcode',i.metadata->>'model')),lower(left(trim(p_query),200)))>0)
 order by (lower(trim(p_query)) in (lower(i.part_number),lower(i.sku))) desc nulls last,(coalesce(i.owner_entity_id,i.entity_id) is null),coalesce(i.part_number,i.sku,i.description),i.id
 limit 25
$$;
create or replace function public.nodara_wr_save_product_defaults(p_wr_id uuid,p_product_id uuid,p_details jsonb,p_overwrite boolean default false)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare r public.warehouse_receipts%rowtype; cust uuid; m jsonb; old_details jsonb; new_details jsonb;
begin
 select * into r from public.warehouse_receipts where id=p_wr_id;
 if r.id is null or auth.uid() is null or not public.is_org_member(r.organization_id) then raise exception 'Receipt access denied' using errcode='42501';end if;
 if r.completed_at is not null or lower(r.status::text) in ('completed','cancelled','canceled','closed') then raise exception 'Receipt is closed';end if;
 select customer_id into cust from public.jobs where id=r.job_id and organization_id=r.organization_id;
 select coalesce(metadata,'{}') into m from public.inventory_items where id=p_product_id and organization_id=r.organization_id and (coalesce(owner_entity_id,entity_id) is null or coalesce(owner_entity_id,entity_id)=cust) for update;
 if not found then raise exception 'Product is not available for this receipt' using errcode='42501';end if;
 old_details:=public.nodara_wr_product_classification(m);
 new_details:=public.nodara_wr_reusable_details(p_details);
 if coalesce(p_overwrite,false) then new_details:=public.nodara_wr_merge_details(old_details,new_details);
 else new_details:=public.nodara_wr_merge_details(new_details,old_details);end if;
 if new_details is distinct from old_details or m->'wr_product_defaults' is null then
  -- Keep the legacy Part Master fields consistent with the reusable definition.
  m:=jsonb_set(m,'{wr_product_defaults}',new_details,true);
  if new_details->'customs'?'hts' then m:=jsonb_set(m,'{hs_code}',new_details->'customs'->'hts',true);end if;
  if new_details->'customs'?'origin' then m:=jsonb_set(m,'{country_origin}',new_details->'customs'->'origin',true);end if;
  update public.inventory_items set metadata=m,updated_at=now() where id=p_product_id and organization_id=r.organization_id;
  if not found then raise exception 'Product update not permitted' using errcode='42501';end if;
 end if;
 return new_details;
end $$;
revoke all on function public.nodara_wr_reusable_details(jsonb),public.nodara_wr_merge_details(jsonb,jsonb),public.nodara_wr_product_classification(jsonb),public.nodara_wr_search_products(uuid,text,text),public.nodara_wr_save_product_defaults(uuid,uuid,jsonb,boolean) from public,anon;
grant execute on function public.nodara_wr_reusable_details(jsonb),public.nodara_wr_merge_details(jsonb,jsonb),public.nodara_wr_product_classification(jsonb),public.nodara_wr_search_products(uuid,text,text),public.nodara_wr_save_product_defaults(uuid,uuid,jsonb,boolean) to authenticated;
-- Recover only classifications that agree across previously linked cargo. Existing master values win.
with consistent as (
 select i.id,g,k,min(v::text)::jsonb v
 from public.inventory_items i
 join public.cargo_units c on c.inventory_item_id=i.id and c.organization_id=i.organization_id
 join public.jobs j on j.id=c.job_id and j.organization_id=i.organization_id
 cross join lateral jsonb_each(public.nodara_wr_reusable_details(c.metadata->'wr_details')) a(g,d)
 cross join lateral jsonb_each(d) b(k,v)
 where (coalesce(i.owner_entity_id,i.entity_id) is null or coalesce(i.owner_entity_id,i.entity_id)=j.customer_id)
 and coalesce(c.metadata->>'editor_draft','false')<>'true'
 group by i.id,g,k having count(distinct v)=1
), grouped as (select id,g,jsonb_object_agg(k,v) d from consistent group by id,g),
 historical as (select id,jsonb_object_agg(g,d) d from grouped group by id),
 resolved as (select i.id,public.nodara_wr_merge_details(coalesce(h.d,'{}'),public.nodara_wr_product_classification(i.metadata)) d from public.inventory_items i left join historical h on h.id=i.id)
 update public.inventory_items i set metadata=jsonb_set(coalesce(i.metadata,'{}'),'{wr_product_defaults}',r.d,true)
 from resolved r where i.id=r.id and r.d<>'{}' and r.d is distinct from i.metadata->'wr_product_defaults';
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
  v_prior jsonb; v_result jsonb; v_meta jsonb; v_product uuid; v_is_package_stock boolean; v_details jsonb; v_master public.inventory_items%rowtype; v_resolved jsonb:='[]'::jsonb;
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
    if v_product is not null and not exists(select 1 from public.inventory_items where id=v_product and organization_id=r.organization_id and (coalesce(owner_entity_id,entity_id) is null or coalesce(owner_entity_id,entity_id)=v_customer)) then raise exception 'Inventory item does not belong to this customer.' using errcode='42501';end if;
    if v_product is not null and not exists(select 1 from public.inventory_items where id=v_product and upper(trim(base_uom))=case when v_control='package' then upper(trim(v_levels->(v_depths-1)->>'uom')) else v_uom end) then raise exception 'The selected inventory master uses a different stock unit. Choose a matching unit or enter a one-time item.';end if;
    if v_product is not null then
      select * into v_master from public.inventory_items where id=v_product and organization_id=r.organization_id;
      v_details:=public.nodara_wr_merge_details(public.nodara_wr_product_classification(v_master.metadata),v_details);
      v_item:=v_item||jsonb_build_object('sku',v_master.sku,'part_number',v_master.part_number,'description',coalesce(nullif(trim(v_item->>'description'),''),v_master.description));
      if coalesce(v_item->>'save_product_defaults','false')='true' then
        perform public.nodara_wr_save_product_defaults(r.id,v_product,v_details,true);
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
    insert into public.wr_packing_templates(organization_id,customer_id,name,configuration) values(r.organization_id,v_customer,trim(p_template_name),jsonb_set(p_config,'{items}',(select jsonb_agg(value-'details'-'lot'-'save_product_defaults') from jsonb_array_elements(v_items))))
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
    if v_product is not null and (v_role<>'INVENTORY' or not exists(select 1 from public.inventory_items where id=v_product and organization_id=r.organization_id and (coalesce(owner_entity_id,entity_id) is null or coalesce(owner_entity_id,entity_id)=v_customer) and upper(trim(base_uom))=v_uom)) then raise exception 'Select a matching inventory master and stock unit for this customer.';end if;
    if v_product is not null then
      select public.nodara_wr_merge_details(public.nodara_wr_product_classification(metadata),v_details),p_payload||jsonb_build_object('sku',sku,'part_number',part_number,'description',coalesce(nullif(trim(p_payload->>'description'),''),description)) into v_details,p_payload
      from public.inventory_items where id=v_product and organization_id=r.organization_id;
      if coalesce(p_payload->>'save_product_defaults','false')='true' then perform public.nodara_wr_save_product_defaults(r.id,v_product,v_details,true);end if;
    end if;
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
end $function$;
-- Atomic, workspace-scoped cargo import with deterministic source IDs, master-data matching and retry safety.
create or replace function public.nodara_wr_import_cargo(
 p_wr_id uuid,p_request_id uuid,p_rows jsonb,p_item_mode text default 'match',p_source text default null,p_allow_duplicate boolean default false
) returns jsonb language plpgsql security invoker set search_path='' as $$
declare
 r public.warehouse_receipts%rowtype; v_customer uuid; v_line jsonb; v_parent_line jsonb; v_details jsonb; v_meta jsonb;
 v_key text; v_parent_key text; v_parent uuid; v_id uuid; v_codes jsonb:='{}'; v_parent_rows jsonb:='{}'; v_ids uuid[]:='{}'; v_roots uuid[]:='{}';
 v_qty numeric; v_type text; v_uom text; v_role text; v_sku text; v_part text; v_desc text; v_lot text; v_serial text; v_uin text;
 v_w numeric;v_l numeric;v_width numeric;v_h numeric;v_weight_basis text;v_dimension_basis text;
 v_product uuid; v_master public.inventory_items%rowtype; v_matches uuid[]; v_created_products int:=0; v_linked int:=0; v_unlinked int:=0;
 v_source_row int; v_source_id text; v_result jsonb; v_prior jsonb; v_fingerprint text; v_existing_fingerprint text;v_request_fingerprint text;
begin
 select * into r from public.warehouse_receipts where id=p_wr_id for update;
 if r.id is null or auth.uid() is null or not public.is_org_member(r.organization_id) then raise exception 'Receipt access denied' using errcode='42501';end if;
 if p_request_id is null then raise exception 'Missing import request ID';end if;
 if p_rows is null or jsonb_typeof(p_rows)<>'array' or jsonb_array_length(p_rows) not between 1 and 1000 or octet_length(p_rows::text)>4*1024*1024 then raise exception 'Import 1–1,000 cargo records per transaction, with a maximum normalized payload of 4 MB.';end if;
 if p_item_mode not in ('match','create','one_time') or p_item_mode is null then raise exception 'Invalid product matching mode';end if;
 v_fingerprint:=md5(p_rows::text);v_request_fingerprint:=md5(p_rows::text||'|'||p_item_mode);
 select event_data->'result',event_data->>'request_fingerprint' into v_prior,v_existing_fingerprint from public.workflow_events where organization_id=r.organization_id and warehouse_receipt_id=r.id and event_type='WR_CARGO_IMPORTED' and event_data->>'request_id'=p_request_id::text order by created_at desc limit 1;
 if v_prior is not null then
  if v_existing_fingerprint is distinct from v_request_fingerprint then raise exception 'Import request ID was previously used for a different sheet. Start a new import.';end if;
  return v_prior||jsonb_build_object('retried',true);
 end if;
 if r.completed_at is not null or lower(r.status::text) in ('completed','cancelled','canceled','closed') then raise exception 'Cargo can only be imported into an open receipt.';end if;
 -- An identical normalized sheet cannot silently be imported twice.
 select event_data->'result' into v_prior from public.workflow_events where organization_id=r.organization_id and warehouse_receipt_id=r.id and event_type='WR_CARGO_IMPORTED' and event_data->>'fingerprint'=v_fingerprint order by created_at desc limit 1;
 if v_prior is not null and not coalesce(p_allow_duplicate,false) then return jsonb_build_object('duplicate',true,'previous_count',v_prior->'count');end if;
 select customer_id into v_customer from public.jobs where id=r.job_id and organization_id=r.organization_id;
 if p_item_mode='create' and v_customer is null then raise exception 'Choose a saved customer before creating reusable product records.';end if;
 -- Source rows are normalized and topologically ordered before this request. Validate again on the server.
 for v_line in select value from jsonb_array_elements(p_rows) loop
  v_source_row:=coalesce(nullif(v_line->>'source_row','')::integer,0);
  begin
   if jsonb_typeof(v_line)<>'object' then raise exception 'Invalid cargo row';end if;
   v_key:=nullif(trim(v_line->>'key'),'');v_parent_key:=nullif(trim(v_line->>'parent_key'),'');
   v_source_id:=nullif(trim(v_line->>'source_id'),'');
   if v_key is null or length(v_key)>600 or v_codes?v_key then raise exception 'Missing or duplicate source cargo ID';end if;
   if length(coalesce(v_source_id,''))>200 then raise exception 'Source ID exceeds 200 characters';end if;
   v_parent:=null;v_parent_line:=null;
   if v_parent_key is not null then
    if not(v_codes?v_parent_key) then raise exception 'Parent cargo ID must be present earlier in the import';end if;
    v_parent:=(v_codes->>v_parent_key)::uuid;v_parent_line:=v_parent_rows->v_parent_key;
    if v_parent_line->>'role'<>'PACKAGING' or (v_parent_line->>'quantity')::numeric<>1 then raise exception 'Parent must be one physical packaging unit';end if;
    if (v_parent_line->>'depth')::int>=24 then raise exception 'Nesting exceeds 24 levels';end if;
   end if;
   v_type:=upper(trim(coalesce(v_line->>'package_type','')));v_uom:=upper(trim(coalesce(v_line->>'uom','')));v_role:=upper(trim(coalesce(v_line->>'role','')));
   if v_type not in ('PALLET','SKID','CRATE','CARTON','BOX','DRUM','BAG','PIECE','CASE','BUNDLE','ROLL') and not exists(select 1 from public.organization_reference_options where organization_id=r.organization_id and option_group='PACKAGE_TYPE' and active and upper(code)=v_type) then raise exception 'Unknown or inactive package type %',v_type;end if;
   if v_uom !~ '^[A-Z0-9][A-Z0-9 ._/-]{0,29}$' then raise exception 'Invalid UOM';end if;
   if v_role not in ('PACKAGING','INVENTORY') or (v_role='PACKAGING' and v_type='PIECE') then raise exception 'Invalid inventory role or packaging type';end if;
   v_qty:=nullif(v_line->>'quantity','')::numeric;
   if v_qty is null or v_qty::text in ('NaN','Infinity','-Infinity') or v_qty<=0 or v_qty>1000000000 then raise exception 'Quantity must be positive and finite';end if;
   v_sku:=nullif(trim(v_line->>'sku'),'');v_part:=nullif(trim(v_line->>'part_number'),'');v_desc:=nullif(trim(v_line->>'description'),'');v_lot:=nullif(trim(v_line->>'lot'),'');v_serial:=nullif(trim(v_line->>'serial'),'');v_uin:=nullif(trim(v_line->>'uin'),'');
   if greatest(length(coalesce(v_sku,'')),length(coalesce(v_part,'')),length(coalesce(v_lot,'')),length(coalesce(v_serial,'')),length(coalesce(v_uin,'')))>200 or length(coalesce(v_desc,''))>1000 then raise exception 'Cargo field is too long';end if;
   if v_role='INVENTORY' and coalesce(v_sku,v_part,v_desc) is null then raise exception 'Inventory requires a SKU, part number or description';end if;
   if v_role='PACKAGING' and coalesce(v_sku,v_part,v_serial,v_uin) is not null then raise exception 'Packaging-only cargo cannot carry product identifiers';end if;
   if v_serial is not null then
    if v_qty<>1 then raise exception 'Serial-numbered inventory must have quantity 1';end if;
    if exists(select 1 from public.cargo_units where organization_id=r.organization_id and job_id=r.job_id and lower(serial_number)=lower(v_serial) and lower(coalesce(sku,part_number,description,''))=lower(coalesce(v_sku,v_part,v_desc,''))) then raise exception 'Duplicate serial number for this product on the receipt';end if;
   end if;
   v_w:=nullif(v_line->>'weight_lb','')::numeric;v_l:=nullif(v_line->>'length_in','')::numeric;v_width:=nullif(v_line->>'width_in','')::numeric;v_h:=nullif(v_line->>'height_in','')::numeric;
   if exists(select 1 from unnest(array[v_w,v_l,v_width,v_h]) n where n is not null and (n::text in ('NaN','Infinity','-Infinity') or n<0 or n>3000000000)) then raise exception 'Invalid measurements';end if;
   v_weight_basis:=upper(coalesce(nullif(v_line->>'gross_weight_basis',''),'LINE_TOTAL'));v_dimension_basis:=upper(coalesce(nullif(v_line->>'dimension_basis',''),'PER_UNIT'));
   if v_weight_basis not in ('LINE_TOTAL','PER_UNIT','MEASURED_OBJECT') or v_dimension_basis not in ('LINE_TOTAL','PER_UNIT','MEASURED_OBJECT') then raise exception 'Invalid measurement basis';end if;
   v_details:=public.nodara_wr_shared_details(v_line->'details');
   if v_line->'details'->'commercial'->>'value_basis'='line' and v_details->'commercial'?'value' then v_details:=jsonb_set(v_details,'{commercial,value_basis}','"line"'::jsonb);end if;
   if v_role='PACKAGING' and v_details-'notes'<>'{}'::jsonb then raise exception 'Product details belong to inventory lines';end if;
   v_product:=null;
   if v_role='INVENTORY' and p_item_mode<>'one_time' and coalesce(v_sku,v_part) is not null then
    select coalesce(array_agg(id),'{}') into v_matches from (
      select id,dense_rank() over(order by (coalesce(owner_entity_id,entity_id) is null)) priority
      from public.inventory_items where organization_id=r.organization_id and (coalesce(owner_entity_id,entity_id) is null or coalesce(owner_entity_id,entity_id)=v_customer) and ((v_sku is not null and lower(sku)=lower(v_sku)) or (v_part is not null and lower(part_number)=lower(v_part)))
    ) matched where priority=1;
    if cardinality(v_matches)>1 then raise exception 'SKU and/or part number match multiple saved products. Correct the sheet or import one-time items.';end if;
    if cardinality(v_matches)=1 then
     select * into v_master from public.inventory_items where id=v_matches[1] and organization_id=r.organization_id and (coalesce(owner_entity_id,entity_id) is null or coalesce(owner_entity_id,entity_id)=v_customer);
     if upper(trim(coalesce(v_master.base_uom,'')))<>v_uom then raise exception 'Saved product % uses UOM %, not %. Correct the sheet or import as one-time inventory.',coalesce(v_sku,v_part),v_master.base_uom,v_uom;end if;
     if (v_sku is not null and v_master.sku is not null and lower(v_master.sku)<>lower(v_sku)) or (v_part is not null and v_master.part_number is not null and lower(v_master.part_number)<>lower(v_part)) then raise exception 'SKU and part number disagree with the saved product';end if;
     v_product:=v_master.id;v_sku:=coalesce(v_sku,v_master.sku);v_part:=coalesce(v_part,v_master.part_number);v_desc:=coalesce(v_desc,v_master.description);
     v_details:=public.nodara_wr_merge_details(public.nodara_wr_product_classification(v_master.metadata),v_details);
    elsif p_item_mode='create' then
     begin
      insert into public.inventory_items(organization_id,owner_entity_id,sku,part_number,description,base_uom,metadata) values(r.organization_id,v_customer,v_sku,v_part,v_desc,v_uom,jsonb_build_object('source','WR_IMPORT','wr_product_defaults',public.nodara_wr_reusable_details(v_details))) returning id into v_product;
      v_created_products:=v_created_products+1;
     exception when unique_violation then raise exception 'A product with this SKU/part combination already exists. Review the Part Master or choose one-time inventory.';end;
    end if;
   end if;
   if v_role='INVENTORY' then if v_product is null then v_unlinked:=v_unlinked+1;else v_linked:=v_linked+1;end if;end if;
   v_id:=gen_random_uuid();v_meta:=jsonb_build_object('warehouse_receipt_id',r.id,'editor_draft',false,'entry_mode','SPREADSHEET_IMPORT','inventory_control_level',v_role,'wr_details',v_details,'import_source_id',v_source_id,'import_source_row',v_source_row,'import_request_id',p_request_id,'input_weight_unit','LB','input_dimension_unit','IN','weight_basis',case when v_weight_basis='PER_UNIT' then 'EACH' else 'TOTAL' end);
   insert into public.cargo_units(id,organization_id,job_id,parent_id,handling_unit_code,description,package_type,quantity,uom,status,processing_status,metadata,sku,part_number,lot_number,serial_number,uin,inventory_item_id,weight_lb,length_in,width_in,height_in,gross_weight_basis,dimension_basis,measurement_status)
   values(v_id,r.organization_id,r.job_id,v_parent,'HU-'||upper(substr(replace(v_id::text,'-',''),1,16)),coalesce(v_desc,v_sku,v_part,v_source_id,initcap(v_type)),v_type,v_qty,v_uom,'received','processed',v_meta,v_sku,v_part,v_lot,v_serial,v_uin,v_product,v_w,v_l,v_width,v_h,v_weight_basis,v_dimension_basis,'UNVERIFIED');
   v_codes:=v_codes||jsonb_build_object(v_key,v_id);v_parent_rows:=v_parent_rows||jsonb_build_object(v_key,jsonb_build_object('role',v_role,'quantity',v_qty,'depth',coalesce((v_parent_line->>'depth')::int,0)+1));v_ids:=array_append(v_ids,v_id);if v_parent is null then v_roots:=array_append(v_roots,v_id);end if;
  exception when others then raise exception 'Spreadsheet row %: %',v_source_row,sqlerrm using errcode=sqlstate;
  end;
 end loop;
 v_result:=jsonb_build_object('count',cardinality(v_ids),'root_ids',v_roots,'linked_inventory_lines',v_linked,'one_time_inventory_lines',v_unlinked,'created_products',v_created_products);
 insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id)
 values(r.organization_id,r.job_id,r.id,'WR_CARGO_IMPORTED',jsonb_build_object('request_id',p_request_id,'fingerprint',v_fingerprint,'request_fingerprint',v_request_fingerprint,'source',left(coalesce(p_source,'Spreadsheet'),200),'result',v_result),auth.uid());
 return v_result;
end $$;
revoke all on function public.nodara_wr_import_cargo(uuid,uuid,jsonb,text,text,boolean) from public,anon;
grant execute on function public.nodara_wr_import_cargo(uuid,uuid,jsonb,text,text,boolean) to authenticated;
