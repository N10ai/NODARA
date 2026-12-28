-- Atomic bulk cargo operations scoped to a single open warehouse receipt.
-- Caller permissions and RLS remain in force; no privileged API is introduced.
create or replace function public.nodara_wr_bulk_cargo(
  p_wr_id uuid, p_action text, p_ids uuid[] default '{}'::uuid[],
  p_count integer default 1, p_payload jsonb default '{}'::jsonb,
  p_include_contents boolean default true
) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare
  r public.warehouse_receipts%rowtype;
  src public.cargo_units%rowtype;
  v_ids uuid[] := '{}'::uuid[];
  v_objects uuid[] := '{}'::uuid[];
  v_created uuid[] := '{}'::uuid[];
  v_map jsonb; v_new uuid; v_parent uuid;
  v_qty numeric; v_role text; v_type text; v_uom text; v_draft boolean;
  v_total integer; v_n integer; v_action text:=lower(p_action);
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
    for i in 1..p_count loop
      v_new:=gen_random_uuid();
      insert into public.cargo_units(id,organization_id,job_id,parent_id,handling_unit_code,package_type,quantity,uom,description,sku,part_number,status,processing_status,metadata)
      values(v_new,r.organization_id,r.job_id,v_parent,'HU-'||upper(substr(replace(v_new::text,'-',''),1,12)),v_type,v_qty,v_uom,
        nullif(trim(p_payload->>'description'),''),nullif(trim(p_payload->>'sku'),''),nullif(trim(p_payload->>'part_number'),''),
        'received','processed',jsonb_build_object('editor_draft',false,'entry_mode','BATCH','inventory_control_level',v_role,'wr_details',jsonb_build_object('notes',jsonb_build_object('text',nullif(trim(p_payload->>'notes'),'')))));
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
end $$;
revoke all on function public.nodara_wr_bulk_cargo(uuid,text,uuid[],integer,jsonb,boolean) from public,anon;
grant execute on function public.nodara_wr_bulk_cargo(uuid,text,uuid[],integer,jsonb,boolean) to authenticated;
;

