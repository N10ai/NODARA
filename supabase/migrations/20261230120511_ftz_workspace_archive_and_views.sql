-- Reversible archival. Documentary register is independent of warehouse inventory.
alter table public.ftz_book_lines add column archived_at timestamptz, add column archive_batch uuid, add column archived_by uuid, add column archive_reason text;
alter table public.ftz_book_lines add constraint ftz_book_archive_complete check((archived_at is null and archive_batch is null and archived_by is null and archive_reason is null) or (archived_at is not null and archive_batch is not null and archived_by is not null and length(btrim(archive_reason))>0));
alter table public.ftz_book_lines drop constraint ftz_book_lines_organization_id_admission_number_source_line_key;
create unique index ftz_book_active_identity on public.ftz_book_lines(organization_id,admission_number,source_line) where archived_at is null;
create index ftz_book_archive_batch on public.ftz_book_lines(organization_id,archive_batch) where archived_at is not null;
create schema if not exists nodara_private;
revoke all on schema nodara_private from public,anon;
grant usage on schema nodara_private to authenticated;

create function nodara_private.ftz_book_archive(p_organization_id uuid,p_admission_number text,p_confirmation text,p_reason text,p_batch uuid default null) returns jsonb language plpgsql security definer set search_path='' as $$
declare batch uuid; n integer; l record;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if p_admission_number is null or p_confirmation is distinct from p_admission_number then raise exception 'Confirmation must match admission number';end if;
 if length(btrim(coalesce(p_reason,''))) not between 1 and 1000 then raise exception 'Enter a reason (1–1000 characters)';end if;
 perform pg_advisory_xact_lock(hashtextextended('ftz-book:'||p_organization_id::text,0));
 for l in select id from public.ftz_book_lines where organization_id=p_organization_id and admission_number=p_admission_number and (case when p_batch is null then archived_at is null else archive_batch=p_batch end) order by id loop
  perform pg_advisory_xact_lock(hashtextextended(l.id::text,0));
 end loop;
 if p_batch is null then
  batch:=gen_random_uuid();
  update public.ftz_book_lines set archived_at=now(),archive_batch=batch,archived_by=auth.uid(),archive_reason=btrim(p_reason) where organization_id=p_organization_id and admission_number=p_admission_number and archived_at is null;
 else
  if exists(select 1 from public.ftz_book_lines where organization_id=p_organization_id and admission_number=p_admission_number and archived_at is null) then raise exception 'An active admission with this number already exists. Remove that version before restoring.';end if;
  update public.ftz_book_lines set archived_at=null,archive_batch=null,archived_by=null,archive_reason=null where organization_id=p_organization_id and admission_number=p_admission_number and archive_batch=p_batch;
  batch:=p_batch;
 end if;
 get diagnostics n=row_count;
 if n=0 then raise exception 'Admission not found';end if;
 return jsonb_build_object('count',n,'archive_batch',batch);
end $$;
revoke all on function nodara_private.ftz_book_archive(uuid,text,text,text,uuid) from public,anon;
grant execute on function nodara_private.ftz_book_archive(uuid,text,text,text,uuid) to authenticated;
create function public.nodara_ftz_book_archive(p_organization_id uuid,p_admission_number text,p_confirmation text,p_reason text,p_batch uuid default null) returns jsonb language sql set search_path='' as $$ select nodara_private.ftz_book_archive(p_organization_id,p_admission_number,p_confirmation,p_reason,p_batch) $$;
revoke all on function public.nodara_ftz_book_archive(uuid,text,text,text,uuid) from public,anon;
grant execute on function public.nodara_ftz_book_archive(uuid,text,text,text,uuid) to authenticated;

create function public.nodara_ftz_book_archived_guard() returns trigger language plpgsql set search_path='' as $$
begin
 if old.archived_at is not null and new.archived_at is not null and (to_jsonb(old) - array['archived_at','archive_batch','archived_by','archive_reason']) is distinct from (to_jsonb(new) - array['archived_at','archive_batch','archived_by','archive_reason']) then
  raise exception 'Restore the archived admission before editing';
 end if;
 return new;
end $$;
revoke all on function public.nodara_ftz_book_archived_guard() from public,anon,authenticated;
create trigger ftz_book_archived_guard before update on public.ftz_book_lines for each row execute function public.nodara_ftz_book_archived_guard();

-- Warehouse-linked admissions stay in the physical ledger; archive only the case.
create function public.nodara_ftz_case_archive(p_admission_id uuid,p_confirmation text,p_reason text,p_restore boolean default false) returns boolean language plpgsql set search_path='' as $$
declare a public.ftz_admissions%rowtype;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission not found or workspace access denied';end if;
 if p_confirmation is distinct from a.admission_number then raise exception 'Confirmation must match admission number';end if;
 if length(btrim(coalesce(p_reason,''))) not between 1 and 1000 then raise exception 'Enter a reason (1–1000 characters)';end if;
 if p_restore then
  update public.ftz_admissions set metadata=(coalesce(metadata,'{}')-'nodara_archive')||jsonb_build_object('nodara_archive_restore',jsonb_build_object('at',now(),'by',auth.uid(),'reason',p_reason)) where id=a.id;
 else
  update public.ftz_admissions set metadata=coalesce(metadata,'{}')||jsonb_build_object('nodara_archive',jsonb_build_object('at',now(),'by',auth.uid(),'reason',p_reason)) where id=a.id;
 end if;
 return true;
end $$;
revoke all on function public.nodara_ftz_case_archive(uuid,text,text,boolean) from public,anon;
grant execute on function public.nodara_ftz_case_archive(uuid,text,text,boolean) to authenticated;

create or replace function public.nodara_ftz_book_event_guard() returns trigger language plpgsql set search_path='' as $$
declare l public.ftz_book_lines%rowtype; low_balance numeric;
begin
 if auth.uid() is null or not public.nodara_is_org_member(new.organization_id) then raise exception 'Workspace access denied';end if;
 -- Serialize all changes to a line, including concurrent withdrawals.
 perform pg_advisory_xact_lock(hashtextextended(new.line_id::text,0));
 select * into l from public.ftz_book_lines where id=new.line_id and organization_id=new.organization_id;
 if not found then raise exception 'Admission line not found';end if;
 if l.archived_at is not null then raise exception 'Restore this archived admission before recording movements';end if;
 if new.event_date<l.admission_date or new.event_date>(now() at time zone 'America/New_York')::date then raise exception 'Movement date must be on or after admission and not in the future';end if;
 if new.kind='COUNT' then return new;end if;
 select min(balance) into low_balance from (
  select l.quantity+sum(delta) over(order by event_date rows unbounded preceding) balance from (
   select event_date,sum(delta) delta from (
    select e.event_date,case when e.kind='ADJUST_IN' then e.quantity when e.kind in ('OUT','ADJUST_OUT') then -e.quantity else 0 end delta from public.ftz_book_events e where e.organization_id=new.organization_id and e.line_id=new.line_id
    union all select new.event_date,case when new.kind='ADJUST_IN' then new.quantity else -new.quantity end
   ) movements group by event_date
  ) daily
 ) balances;
 if low_balance<0 then raise exception 'Movement would make the documentary balance negative (including later movements)';end if;
 return new;
end $$;
revoke all on function public.nodara_ftz_book_event_guard() from public,anon,authenticated;

create or replace function public.nodara_ftz_book_import(p_organization_id uuid,p_rows jsonb,p_source_file text default '') returns jsonb language plpgsql set search_path='' as $$
declare r jsonb; l public.ftz_book_lines%rowtype; added integer:=0; skipped integer:=0; a text; s text;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 1000 or length(p_rows::text)>5000000 then raise exception 'Import 1–1,000 lines';end if;
 -- All imports for one workspace are atomic; duplicates must match original quantities, identity and fields.
 perform pg_advisory_xact_lock(hashtextextended('ftz-book:'||p_organization_id::text,0));
 for r in select value from jsonb_array_elements(p_rows) loop
  a:=btrim(r->>'admission_number');s:=btrim(r->>'source_line');
  if a is null or s is null or (r->>'admission_date') is null or (r->>'admission_date')::date>(now() at time zone 'America/New_York')::date then raise exception 'Admission number, stable source line and non-future admission date required';end if;
  select * into l from public.ftz_book_lines where organization_id=p_organization_id and admission_number=a and source_line=s and archived_at is null;
  if found then
   if l.admission_date=(r->>'admission_date')::date and l.quantity=(r->>'quantity')::numeric and l.uom=r->>'uom' and l.part_number=coalesce(r->>'part_number','') and l.description=coalesce(r->>'description','') and l.zone_status=r->>'zone_status' and l.customer=coalesce(r->>'customer','') and l.zone_site=coalesce(r->>'zone_site','') and l.details=coalesce(r->'details','{}') then skipped:=skipped+1;continue;end if;
   raise exception 'Import conflicts with existing admission % line %. Review the existing line; no rows imported.',a,s;
  end if;
  insert into public.ftz_book_lines(organization_id,admission_number,source_line,admission_date,customer,zone_site,zone_status,part_number,description,quantity,uom,details,source_file)
  values(p_organization_id,a,s,(r->>'admission_date')::date,coalesce(r->>'customer',''),coalesce(r->>'zone_site',''),r->>'zone_status',coalesce(r->>'part_number',''),coalesce(r->>'description',''),(r->>'quantity')::numeric,r->>'uom',coalesce(r->'details','{}'),left(coalesce(p_source_file,''),300));
  added:=added+1;
 end loop;
 return jsonb_build_object('added',added,'skipped',skipped);
end $$;
revoke all on function public.nodara_ftz_book_import(uuid,jsonb,text) from public,anon;
grant execute on function public.nodara_ftz_book_import(uuid,jsonb,text) to authenticated;


create or replace function public.nodara_ftz_book_report(p_organization_id uuid,p_start date,p_end date,p_query text default '',p_offset integer default 0,p_limit integer default 100,p_open_only boolean default false) returns jsonb language plpgsql stable set search_path='' as $$
declare result jsonb;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if p_start is null or p_end is null or p_start>p_end or p_offset<0 or p_limit not between 1 and 500 then raise exception 'Invalid report parameters';end if;
 with base as (
  select l.* from public.ftz_book_lines l where l.organization_id=p_organization_id and l.admission_date<=p_end and l.archived_at is null
  and (coalesce(p_query,'')='' or strpos(lower(concat_ws(' ',l.admission_number,l.source_line,l.customer,l.zone_site,l.part_number,l.description,l.details::text)),lower(p_query))>0)
 ), movements as (
  select e.line_id,
   coalesce(sum(case when kind='ADJUST_IN' then e.quantity when kind in ('OUT','ADJUST_OUT') then -e.quantity else 0 end) filter(where event_date<p_start),0) before_delta,
   coalesce(sum(e.quantity) filter(where kind='OUT' and event_date>=p_start),0) removals,
   coalesce(sum(e.quantity) filter(where kind='ADJUST_IN' and event_date>=p_start),0) adjustment_plus,
   coalesce(sum(e.quantity) filter(where kind='ADJUST_OUT' and event_date>=p_start),0) adjustment_minus
  from public.ftz_book_events e join base b on b.id=e.line_id where e.organization_id=p_organization_id and e.event_date<=p_end group by e.line_id
 ), positions as (
  select b.*,c.event_date last_count_date,c.quantity last_count_quantity,c.reference last_count_reference,
   case when c.id is not null then c.quantity-(b.quantity+coalesce((select sum(case when e.kind='ADJUST_IN' then e.quantity when e.kind in ('OUT','ADJUST_OUT') then -e.quantity else 0 end) from public.ftz_book_events e where e.organization_id=b.organization_id and e.line_id=b.id and e.event_date<=c.event_date),0)) end count_variance,case when b.admission_date<p_start then b.quantity else 0 end+coalesce(m.before_delta,0) opening,
   case when b.admission_date>=p_start then b.quantity else 0 end receipts,
   coalesce(m.removals,0) removals,coalesce(m.adjustment_plus,0) adjustment_plus,coalesce(m.adjustment_minus,0) adjustment_minus,
   (b.zone_status='UNKNOWN' or b.customer='' or coalesce(b.details->>'hts','')='' or coalesce(b.details->>'origin','')='' or coalesce(b.details->>'manufacturer_id','')='' or (not(b.details?'unit_value') and not(b.details?'line_value') and coalesce(b.details->>'value_reference','')='')) needs_review
  from base b left join movements m on m.line_id=b.id
  left join lateral(select e.id,e.event_date,e.quantity,e.reference from public.ftz_book_events e where e.organization_id=b.organization_id and e.line_id=b.id and e.kind='COUNT' and e.event_date<=p_end order by e.event_date desc,e.created_at desc,e.id desc limit 1)c on true
 ), balances as (
  select p.*,p.opening+p.receipts-p.removals+p.adjustment_plus-p.adjustment_minus closing from positions p
 ), filtered as (select * from balances where not p_open_only or closing>0),
 units as (select uom,sum(opening) opening,sum(receipts) receipts,sum(removals) removals,sum(adjustment_plus) adjustment_plus,sum(adjustment_minus) adjustment_minus,sum(closing) closing from filtered group by uom),
 page as (select * from filtered order by admission_date desc,admission_number,source_line,id offset p_offset limit p_limit)
 select jsonb_build_object('total',(select count(*) from filtered),'admissions',(select count(distinct admission_number) from filtered),'review_count',(select count(*) from filtered where needs_review),'variance_count',(select count(*) from filtered where count_variance<>0),'units',coalesce((select jsonb_agg(to_jsonb(units) order by uom) from units),'[]'),'rows',coalesce((select jsonb_agg(to_jsonb(page) order by admission_date desc,admission_number,source_line,id) from page),'[]')) into result;
 return result;
end $$;
revoke all on function public.nodara_ftz_book_report(uuid,date,date,text,integer,integer,boolean) from public,anon;
grant execute on function public.nodara_ftz_book_report(uuid,date,date,text,integer,integer,boolean) to authenticated;

create function public.nodara_ftz_book_workspace(p_organization_id uuid,p_start date,p_end date,p_query text default '',p_offset integer default 0,p_limit integer default 100,p_open_only boolean default false,p_view text default 'inventory',p_admission text default null,p_archive_batch uuid default null) returns jsonb language plpgsql stable set search_path='' as $$
declare result jsonb;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if p_start is null or p_end is null or p_start>p_end or p_offset<0 or p_limit not between 1 and 500 then raise exception 'Invalid report parameters';end if;
 with base as (
  select l.* from public.ftz_book_lines l where l.organization_id=p_organization_id and l.admission_date<=p_end and (case when p_view='archive' or p_archive_batch is not null then l.archived_at is not null else l.archived_at is null end) and (p_admission is null or l.admission_number=p_admission) and (p_archive_batch is null or l.archive_batch=p_archive_batch)
  and (coalesce(p_query,'')='' or strpos(lower(concat_ws(' ',l.admission_number,l.source_line,l.customer,l.zone_site,l.part_number,l.description,l.details::text)),lower(p_query))>0)
 ), movements as (
  select e.line_id,
   coalesce(sum(case when kind='ADJUST_IN' then e.quantity when kind in ('OUT','ADJUST_OUT') then -e.quantity else 0 end) filter(where event_date<p_start),0) before_delta,
   coalesce(sum(e.quantity) filter(where kind='OUT' and event_date>=p_start),0) removals,
   coalesce(sum(e.quantity) filter(where kind='ADJUST_IN' and event_date>=p_start),0) adjustment_plus,
   coalesce(sum(e.quantity) filter(where kind='ADJUST_OUT' and event_date>=p_start),0) adjustment_minus
  from public.ftz_book_events e join base b on b.id=e.line_id where e.organization_id=p_organization_id and e.event_date<=p_end group by e.line_id
 ), positions as (
  select b.*,c.event_date last_count_date,c.quantity last_count_quantity,c.reference last_count_reference,
   case when c.id is not null then c.quantity-(b.quantity+coalesce((select sum(case when e.kind='ADJUST_IN' then e.quantity when e.kind in ('OUT','ADJUST_OUT') then -e.quantity else 0 end) from public.ftz_book_events e where e.organization_id=b.organization_id and e.line_id=b.id and e.event_date<=c.event_date),0)) end count_variance,case when b.admission_date<p_start then b.quantity else 0 end+coalesce(m.before_delta,0) opening,
   case when b.admission_date>=p_start then b.quantity else 0 end receipts,
   coalesce(m.removals,0) removals,coalesce(m.adjustment_plus,0) adjustment_plus,coalesce(m.adjustment_minus,0) adjustment_minus,
   (b.zone_status='UNKNOWN' or b.customer='' or coalesce(b.details->>'hts','')='' or coalesce(b.details->>'origin','')='' or coalesce(b.details->>'manufacturer_id','')='' or (not(b.details?'unit_value') and not(b.details?'line_value') and coalesce(b.details->>'value_reference','')='')) needs_review
  from base b left join movements m on m.line_id=b.id
  left join lateral(select e.id,e.event_date,e.quantity,e.reference from public.ftz_book_events e where e.organization_id=b.organization_id and e.line_id=b.id and e.kind='COUNT' and e.event_date<=p_end order by e.event_date desc,e.created_at desc,e.id desc limit 1)c on true
 ), balances as (
  select p.*,p.opening+p.receipts-p.removals+p.adjustment_plus-p.adjustment_minus closing from positions p
 ), filtered as (select * from balances where (not p_open_only or closing>0) and (p_view<>'review' or needs_review or coalesce(count_variance,0)<>0)),
 units as (select uom,sum(opening) opening,sum(receipts) receipts,sum(removals) removals,sum(adjustment_plus) adjustment_plus,sum(adjustment_minus) adjustment_minus,sum(closing) closing from filtered group by uom),
 grouped as (
 select admission_number,archive_batch,min(admission_date) admission_date,max(archived_at) archived_at,max(archive_reason) archive_reason,count(*) line_count,count(*) filter(where needs_review) review_count,count(*) filter(where closing>0) open_lines,
 string_agg(distinct nullif(customer,''),', ') customer,string_agg(distinct zone_status,', ') zone_status,
 jsonb_agg(distinct uom) uoms from filtered group by admission_number,archive_batch
 ), ledger as (
 select b.id line_id,b.admission_number,b.source_line,b.part_number,b.description,b.customer,b.uom,b.admission_date event_date,'ADMISSION'::text kind,b.quantity,b.quantity delta,b.admission_number reference,b.details->>'notes' notes,b.created_at,b.id event_id from filtered b where b.admission_date between p_start and p_end
 union all
 select b.id,b.admission_number,b.source_line,b.part_number,b.description,b.customer,b.uom,e.event_date,e.kind,e.quantity,case when e.kind='ADJUST_IN' then e.quantity when e.kind in ('OUT','ADJUST_OUT') then -e.quantity else 0 end,e.reference,e.notes,e.created_at,e.id from filtered b join public.ftz_book_events e on e.line_id=b.id and e.organization_id=b.organization_id where e.event_date between p_start and p_end
 ), sku as (
 select part_number,description,uom,zone_status,customer,count(*) line_count,sum(opening) opening,sum(receipts) receipts,sum(removals) removals,sum(adjustment_plus) adjustment_plus,sum(adjustment_minus) adjustment_minus,sum(closing) closing from filtered group by part_number,description,uom,zone_status,customer
 ), output as (
 select to_jsonb(g) item,g.admission_date sort_date,g.admission_number sort_key,coalesce(g.archive_batch::text,'') sort_id from grouped g where p_view in ('admissions','archive')
 union all select to_jsonb(l),l.event_date,l.admission_number,l.event_id::text from ledger l where p_view='ledger'
 union all select to_jsonb(k),p_end,concat_ws('|',k.part_number,k.description,k.customer,k.uom,k.zone_status),'' from sku k where p_view='sku'
 union all select to_jsonb(f),f.admission_date,f.admission_number,f.id::text from filtered f where p_view not in ('admissions','archive','ledger','sku')
 ), page as (select * from output order by sort_date desc,sort_key,sort_id offset p_offset limit p_limit)
 select jsonb_build_object('total',(select count(*) from output),'line_count',(select count(*) from filtered),'admissions',(select count(distinct admission_number) from filtered),'review_count',(select count(*) from filtered where needs_review),'variance_count',(select count(*) from filtered where count_variance<>0),'units',coalesce((select jsonb_agg(to_jsonb(units) order by uom) from units),'[]'),'rows',coalesce((select jsonb_agg(item order by sort_date desc,sort_key,sort_id) from page),'[]')) into result;
 return result;
end $$;
revoke all on function public.nodara_ftz_book_workspace(uuid,date,date,text,integer,integer,boolean,text,text,uuid) from public,anon;
grant execute on function public.nodara_ftz_book_workspace(uuid,date,date,text,integer,integer,boolean,text,text,uuid) to authenticated;
