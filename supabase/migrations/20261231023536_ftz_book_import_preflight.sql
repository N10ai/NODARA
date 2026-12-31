-- Read-only preflight; actual import remains atomic and rechecks all conflicts.
create function public.nodara_ftz_book_import_preview(p_organization_id uuid,p_rows jsonb)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare result jsonb;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied'; end if;
 if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 1000 or length(p_rows::text)>5000000 then raise exception 'Import 1–1,000 lines';end if;
 with requested as (
  select ord::int as row_index, btrim(r->>'admission_number') admission_number,btrim(r->>'source_line') source_line,
    (r->>'admission_date')::date admission_date,(r->>'quantity')::numeric quantity,
    r->>'uom' uom,coalesce(r->>'part_number','') part_number,coalesce(r->>'description','') description,
    r->>'zone_status' zone_status,coalesce(r->>'customer','') customer,coalesce(r->>'zone_site','') zone_site,coalesce(r->'details','{}') details
  from jsonb_array_elements(p_rows) with ordinality as x(r,ord)
 ), compared as (
  select q.*, l.id existing_id,
   array_remove(array[
    case when l.admission_date is distinct from q.admission_date then 'admission_date' end,
    case when l.quantity is distinct from q.quantity then 'quantity' end,
    case when l.uom is distinct from q.uom then 'uom' end,
    case when l.part_number is distinct from q.part_number then 'part_number' end,
    case when l.description is distinct from q.description then 'description' end,
    case when l.zone_status is distinct from q.zone_status then 'zone_status' end,
    case when l.customer is distinct from q.customer then 'customer' end,
    case when l.zone_site is distinct from q.zone_site then 'zone_site' end,
    case when l.details is distinct from q.details then 'details' end],null) differences,
   count(*) over(partition by q.admission_number,q.source_line) duplicates
  from requested q left join public.ftz_book_lines l
   on l.organization_id=p_organization_id and l.admission_number=q.admission_number and l.source_line=q.source_line and l.archived_at is null
 ), outcomes as (
  select row_index,admission_number,source_line,existing_id,
   case when duplicates>1 or admission_number is null or admission_number='' or source_line is null or source_line='' or admission_date is null or admission_date>(now() at time zone 'America/New_York')::date then 'INVALID'
    when existing_id is null then 'NEW' when cardinality(differences)=0 then 'IDENTICAL' else 'CONFLICT' end status,
   case when duplicates>1 then array['duplicate admission/line in file']
    when admission_date>(now() at time zone 'America/New_York')::date then array['future admission date']
    when admission_number is null or admission_number='' or source_line is null or source_line='' or admission_date is null then array['required identity/date']
    when existing_id is not null then differences else array[]::text[] end differences
  from compared
 )
 select jsonb_build_object('new',count(*) filter(where status='NEW'),'identical',count(*) filter(where status='IDENTICAL'),'conflicts',count(*) filter(where status='CONFLICT'),'invalid',count(*) filter(where status='INVALID'),'rows',jsonb_agg(to_jsonb(outcomes) order by row_index)) into result from outcomes;
 return result;
end $$;
revoke all on function public.nodara_ftz_book_import_preview(uuid,jsonb) from public,anon;
grant execute on function public.nodara_ftz_book_import_preview(uuid,jsonb) to authenticated;
