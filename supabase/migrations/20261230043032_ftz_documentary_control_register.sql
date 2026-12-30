-- A separate, documentary FTZ register. Never creates cargo or regulatory ledger events.
create table public.ftz_book_lines (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null references public.organizations(id),
 admission_number text not null check(length(btrim(admission_number)) between 1 and 200),
 source_line text not null check(length(btrim(source_line)) between 1 and 200),
 admission_date date not null,
 customer text not null default '' check(length(customer)<=300),
 zone_site text not null default '' check(length(zone_site)<=150),
 zone_status text not null check(zone_status in ('PF','NPF','ZR','DOMESTIC','UNKNOWN')),
 part_number text not null default '' check(length(part_number)<=300),
 description text not null default '' check(length(description)<=1000),
 quantity numeric not null check(quantity>0 and quantity<=1000000000000 and scale(quantity)<=6),
 uom text not null check(uom ~ '^[A-Z0-9][A-Z0-9 ._-]{0,15}$'),
 details jsonb not null default '{}' check(jsonb_typeof(details)='object' and length(details::text)<=18000),
 source_file text not null default '' check(length(source_file)<=300),
 created_at timestamptz not null default now(),
 created_by uuid not null default auth.uid(),
 unique(organization_id,admission_number,source_line),
 unique(organization_id,id),
 check(length(btrim(part_number))>0 or length(btrim(description))>0)
);
create index ftz_book_lines_org_date on public.ftz_book_lines(organization_id,admission_date,id);
create table public.ftz_book_events (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null,
 line_id uuid not null,
 event_date date not null,
 kind text not null check(kind in ('OUT','ADJUST_IN','ADJUST_OUT','COUNT')),
 quantity numeric not null check(quantity>=0 and quantity<=1000000000000 and scale(quantity)<=6),
 reference text not null check(length(btrim(reference)) between 1 and 300),
 notes text not null default '' check(length(notes)<=2000),
 created_at timestamptz not null default now(),
 created_by uuid not null default auth.uid(),
 foreign key(organization_id,line_id) references public.ftz_book_lines(organization_id,id),
 unique(organization_id,line_id,kind,reference),
 check(kind='COUNT' or quantity>0),
 check(kind not in ('ADJUST_IN','ADJUST_OUT') or length(btrim(notes))>0)
);
create index ftz_book_events_line_date on public.ftz_book_events(organization_id,line_id,event_date,id);
create index ftz_book_events_org_date on public.ftz_book_events(organization_id,event_date,id);

create table public.ftz_book_line_history (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null,
 line_id uuid not null,
 changed_at timestamptz not null default now(),
 changed_by uuid not null default auth.uid(),
 previous jsonb not null,
 revised jsonb not null,
 foreign key(organization_id,line_id) references public.ftz_book_lines(organization_id,id)
);
create index ftz_book_history_line on public.ftz_book_line_history(organization_id,line_id,changed_at);

alter table public.ftz_book_lines enable row level security;
alter table public.ftz_book_events enable row level security;
alter table public.ftz_book_line_history enable row level security;
revoke all on public.ftz_book_lines,public.ftz_book_events,public.ftz_book_line_history from anon,authenticated,public;
grant select on public.ftz_book_lines,public.ftz_book_events,public.ftz_book_line_history to authenticated;
grant insert(organization_id,admission_number,source_line,admission_date,customer,zone_site,zone_status,part_number,description,quantity,uom,details,source_file) on public.ftz_book_lines to authenticated;
grant update(customer,zone_site,zone_status,part_number,description,details) on public.ftz_book_lines to authenticated;
grant insert(organization_id,line_id,event_date,kind,quantity,reference,notes) on public.ftz_book_events to authenticated;
grant insert(organization_id,line_id,previous,revised) on public.ftz_book_line_history to authenticated;
create policy book_lines_read on public.ftz_book_lines for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy book_lines_add on public.ftz_book_lines for insert to authenticated with check(public.nodara_is_org_member(organization_id) and created_by=(select auth.uid()));
create policy book_lines_edit on public.ftz_book_lines for update to authenticated using(public.nodara_is_org_member(organization_id)) with check(public.nodara_is_org_member(organization_id));
create policy book_events_read on public.ftz_book_events for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy book_events_add on public.ftz_book_events for insert to authenticated with check(public.nodara_is_org_member(organization_id) and created_by=(select auth.uid()));
create policy book_history_read on public.ftz_book_line_history for select to authenticated using(public.nodara_is_org_member(organization_id));
-- Trigger-only audit inserts; direct inserts denied.
create policy book_history_trigger on public.ftz_book_line_history for insert to authenticated with check(public.nodara_is_org_member(organization_id) and changed_by=(select auth.uid()) and pg_trigger_depth()>0);

create function public.nodara_ftz_book_line_guard() returns trigger language plpgsql set search_path='' as $$
begin
 new.admission_number:=btrim(new.admission_number);new.source_line:=btrim(new.source_line);
 if new.admission_date>(now() at time zone 'America/New_York')::date then raise exception 'Admission date cannot be in the future';end if;
 return new;
end $$;
revoke all on function public.nodara_ftz_book_line_guard() from public,anon,authenticated;
create trigger ftz_book_line_guard before insert on public.ftz_book_lines for each row execute function public.nodara_ftz_book_line_guard();
create function public.nodara_ftz_book_audit() returns trigger language plpgsql set search_path='' as $$
begin
 if to_jsonb(old) is distinct from to_jsonb(new) then
  insert into public.ftz_book_line_history(organization_id,line_id,previous,revised) values(old.organization_id,old.id,to_jsonb(old),to_jsonb(new));
 end if;
 return new;
end $$;
revoke all on function public.nodara_ftz_book_audit() from public,anon,authenticated;
create trigger ftz_book_line_audit after update on public.ftz_book_lines for each row execute function public.nodara_ftz_book_audit();

create function public.nodara_ftz_book_event_guard() returns trigger language plpgsql set search_path='' as $$
declare l public.ftz_book_lines%rowtype; low_balance numeric;
begin
 if auth.uid() is null or not public.nodara_is_org_member(new.organization_id) then raise exception 'Workspace access denied';end if;
 -- Serialize all changes to a line, including concurrent withdrawals.
 perform pg_advisory_xact_lock(hashtextextended(new.line_id::text,0));
 select * into l from public.ftz_book_lines where id=new.line_id and organization_id=new.organization_id;
 if not found then raise exception 'Admission line not found';end if;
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
create trigger ftz_book_event_guard before insert on public.ftz_book_events for each row execute function public.nodara_ftz_book_event_guard();

create function public.nodara_ftz_book_import(p_organization_id uuid,p_rows jsonb,p_source_file text default '') returns jsonb language plpgsql set search_path='' as $$
declare r jsonb; l public.ftz_book_lines%rowtype; added integer:=0; skipped integer:=0; a text; s text;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 1000 or length(p_rows::text)>5000000 then raise exception 'Import 1–1,000 lines';end if;
 -- All imports for one workspace are atomic; duplicates must match original quantities, identity and fields.
 perform pg_advisory_xact_lock(hashtextextended('ftz-book:'||p_organization_id::text,0));
 for r in select value from jsonb_array_elements(p_rows) loop
  a:=btrim(r->>'admission_number');s:=btrim(r->>'source_line');
  if a is null or s is null or (r->>'admission_date') is null or (r->>'admission_date')::date>(now() at time zone 'America/New_York')::date then raise exception 'Admission number, stable source line and non-future admission date required';end if;
  select * into l from public.ftz_book_lines where organization_id=p_organization_id and admission_number=a and source_line=s;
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

create function public.nodara_ftz_book_report(p_organization_id uuid,p_start date,p_end date,p_query text default '',p_offset integer default 0,p_limit integer default 100,p_open_only boolean default false) returns jsonb language plpgsql stable set search_path='' as $$
declare result jsonb;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if p_start is null or p_end is null or p_start>p_end or p_offset<0 or p_limit not between 1 and 500 then raise exception 'Invalid report parameters';end if;
 with base as (
  select l.* from public.ftz_book_lines l where l.organization_id=p_organization_id and l.admission_date<=p_end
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
