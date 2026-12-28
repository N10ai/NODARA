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
   if v_role='INVENTORY' and p_item_mode<>'one_time' and v_customer is not null and coalesce(v_sku,v_part) is not null then
    select coalesce(array_agg(id),'{}') into v_matches from public.inventory_items where organization_id=r.organization_id and owner_entity_id=v_customer and ((v_sku is not null and lower(sku)=lower(v_sku)) or (v_part is not null and lower(part_number)=lower(v_part)));
    if cardinality(v_matches)>1 then raise exception 'SKU and/or part number match multiple saved products. Correct the sheet or import one-time items.';end if;
    if cardinality(v_matches)=1 then
     select * into v_master from public.inventory_items where id=v_matches[1] and organization_id=r.organization_id and owner_entity_id=v_customer;
     if upper(trim(coalesce(v_master.base_uom,'')))<>v_uom then raise exception 'Saved product % uses UOM %, not %. Correct the sheet or import as one-time inventory.',coalesce(v_sku,v_part),v_master.base_uom,v_uom;end if;
     if (v_sku is not null and v_master.sku is not null and lower(v_master.sku)<>lower(v_sku)) or (v_part is not null and v_master.part_number is not null and lower(v_master.part_number)<>lower(v_part)) then raise exception 'SKU and part number disagree with the saved product';end if;
     v_product:=v_master.id;v_sku:=coalesce(v_sku,v_master.sku);v_part:=coalesce(v_part,v_master.part_number);v_desc:=coalesce(v_desc,v_master.description);
    elsif p_item_mode='create' then
     begin
      insert into public.inventory_items(organization_id,owner_entity_id,sku,part_number,description,base_uom,metadata) values(r.organization_id,v_customer,v_sku,v_part,v_desc,v_uom,jsonb_build_object('source','WR_IMPORT')) returning id into v_product;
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
