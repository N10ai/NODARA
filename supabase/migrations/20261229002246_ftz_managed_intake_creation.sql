-- Atomic managed enrollment on the current application create/import routes. Legacy API remains unchanged.
create or replace function public.nodara_ftz_enroll_intakes(p_organization_id uuid,p_ids uuid[])
returns int language plpgsql security definer set search_path='' as $$
declare n int;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) or coalesce(cardinality(p_ids),0) not between 1 and 1000 then raise exception 'Invalid intake enrollment';end if;
 if exists(select 1 from unnest(p_ids) as x(admission_id) left join public.ftz_admissions a on a.id=x.admission_id and a.organization_id=p_organization_id where a.id is null or a.admission_status in ('CLOSED','CANCELLED')) then raise exception 'Admission unavailable for managed intake';end if;
 insert into public.ftz_intake_cases(admission_id,organization_id,profile,updated_by)
 select distinct x.admission_id,p_organization_id,'{"route":"UNKNOWN","movement":"UNKNOWN","go_basis":"NONE","review_state":"PENDING","review_hours":72,"docs":{}}'::jsonb,auth.uid() from unnest(p_ids) as x(admission_id)
 on conflict(admission_id) do nothing;
 get diagnostics n=row_count;return n;
end $$;
revoke all on function public.nodara_ftz_enroll_intakes(uuid,uuid[]) from public,anon;
grant execute on function public.nodara_ftz_enroll_intakes(uuid,uuid[]) to authenticated;

create or replace function public.nodara_ftz_create_intake_admission(p_organization_id uuid,p_admission_number text,p_source_reference text,p_requested_ftz_status text)
returns uuid language plpgsql security invoker set search_path='' as $$
declare id uuid;
begin
 id:=public.nodara_create_ftz_admission(p_organization_id,p_admission_number,p_source_reference,p_requested_ftz_status);
 perform public.nodara_ftz_enroll_intakes(p_organization_id,array[id]);return id;
end $$;
revoke all on function public.nodara_ftz_create_intake_admission(uuid,text,text,text) from public,anon;
grant execute on function public.nodara_ftz_create_intake_admission(uuid,text,text,text) to authenticated;

create or replace function public.nodara_ftz_import_managed_admissions(p_organization_id uuid,p_rows jsonb,p_request_id uuid)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare r jsonb;ids uuid[];
begin
 r:=public.nodara_ftz_import_admissions(p_organization_id,p_rows,p_request_id);
 select array_agg((x->>'id')::uuid) into ids from jsonb_array_elements(r->'admissions') x;
 perform public.nodara_ftz_enroll_intakes(p_organization_id,ids);
 return r;
end $$;
revoke all on function public.nodara_ftz_import_managed_admissions(uuid,jsonb,uuid) from public,anon;
grant execute on function public.nodara_ftz_import_managed_admissions(uuid,jsonb,uuid) to authenticated;
