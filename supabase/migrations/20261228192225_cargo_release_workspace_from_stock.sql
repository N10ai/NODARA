-- Resolve release organization from selected cargo, not the actor's oldest membership.
CREATE OR REPLACE FUNCTION public.create_cargo_release_with_lines(p_customer_id uuid DEFAULT NULL::uuid, p_reference text DEFAULT NULL::text, p_scheduled_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_driver_name text DEFAULT NULL::text, p_vehicle_reference text DEFAULT NULL::text, p_instructions text DEFAULT NULL::text, p_notes text DEFAULT NULL::text, p_lines jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_org uuid;
  v_release_id uuid;
  v_number text;
  l jsonb;
  v_count int:=0;
begin
  if jsonb_typeof(p_lines)<>'array' or jsonb_array_length(p_lines)=0 then
    raise exception 'Select at least one cargo line';
  end if;
  select c.organization_id into v_org from public.cargo_units c where c.id=nullif(p_lines->0->>'cargo_unit_id','')::uuid and public.is_org_member(c.organization_id);
  if v_org is null then raise exception 'Select cargo from your active workspace';end if;
  if p_customer_id is not null and not exists(select 1 from entities where id=p_customer_id and organization_id=v_org) then
    raise exception 'Customer is not valid for this workspace';
  end if;

  v_number:=next_cargo_release_number(v_org);
  insert into cargo_releases(
    organization_id,release_number,customer_id,reference,status,scheduled_at,
    driver_name,vehicle_reference,instructions,notes,created_by
  ) values(
    v_org,v_number,p_customer_id,nullif(trim(p_reference),''),'ALLOCATED',p_scheduled_at,
    nullif(trim(p_driver_name),''),nullif(trim(p_vehicle_reference),''),nullif(trim(p_instructions),''),nullif(trim(p_notes),''),auth.uid()
  ) returning id into v_release_id;

  for l in select value from jsonb_array_elements(p_lines) loop
    insert into cargo_release_lines(cargo_release_id,cargo_unit_id,requested_quantity,uom)
    values(
      v_release_id,
      nullif(l->>'cargo_unit_id','')::uuid,
      nullif(l->>'requested_quantity','')::numeric,
      nullif(trim(l->>'uom'),'')
    );
    v_count:=v_count+1;
  end loop;

  return jsonb_build_object('id',v_release_id,'release_number',v_number,'status','ALLOCATED','line_count',v_count);
end;$function$
;

