-- Standalone documentary in-bond monitoring. No legal posting, warehouse movement or ACE filing.
create table public.ftz_book_inbonds (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null references public.organizations(id),
 inbond_number text not null check(length(btrim(inbond_number)) between 1 and 100 and inbond_number=upper(btrim(inbond_number))),
 entry_type text not null default 'UNKNOWN' check(entry_type in ('UNKNOWN','IT','TE','IE','OTHER')),
 direction text not null default 'INBOUND' check(direction in ('INBOUND','OUTBOUND')),
 customer text not null default '' check(length(customer)<=300),
 carrier text not null default '' check(length(carrier)<=300),
 origin_port text not null default '' check(length(origin_port)<=150),
 destination_port text not null default '' check(length(destination_port)<=150),
 reference text not null default '' check(length(reference)<=300),
 filed_on date, accepted_on date, departure_on date, arrived_on date, zone_arrival_on date, last_port_arrival_on date,
 deadline_date date, deadline_basis text not null default '' check(length(deadline_basis)<=500),
 deadline_satisfied_on date, deadline_evidence text not null default '' check(length(deadline_evidence)<=1000),
 follow_up_on date,
 closed_on date, closure_evidence text not null default '' check(length(closure_evidence)<=1000),
 notes text not null default '' check(length(notes)<=10000),
 archived_at timestamptz, archive_reason text not null default '' check(length(archive_reason)<=1000),
 created_by uuid not null default auth.uid(), created_at timestamptz not null default now(),updated_at timestamptz not null default now(),
 unique(organization_id,id),unique(organization_id,inbond_number),
 check(deadline_date is null or length(btrim(deadline_basis))>0),
 check(deadline_satisfied_on is null or length(btrim(deadline_evidence))>0),
 check(closed_on is null or length(btrim(closure_evidence))>0),
 check(archived_at is null or length(btrim(archive_reason))>0)
);
create index ftz_book_inbonds_due_idx on public.ftz_book_inbonds(organization_id,deadline_date,id) where archived_at is null;
create table public.ftz_book_inbond_cases (
 organization_id uuid not null,
 inbond_id uuid not null,
 case_id uuid not null,
 created_at timestamptz not null default now(),
 created_by uuid not null default auth.uid(),
 primary key(organization_id,inbond_id,case_id),
 foreign key(organization_id,inbond_id) references public.ftz_book_inbonds(organization_id,id),
 foreign key(organization_id,case_id) references public.ftz_book_cases(organization_id,id)
);
create index ftz_book_inbond_cases_case_idx on public.ftz_book_inbond_cases(organization_id,case_id,inbond_id);
create table public.ftz_book_inbond_history (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null,
 inbond_id uuid not null,
 changed_at timestamptz not null default now(), changed_by uuid,
 previous jsonb not null, revised jsonb not null,
 foreign key(organization_id,inbond_id) references public.ftz_book_inbonds(organization_id,id)
);
create index ftz_book_inbond_history_idx on public.ftz_book_inbond_history(organization_id,inbond_id,changed_at desc);
alter table public.ftz_book_inbonds enable row level security;
alter table public.ftz_book_inbond_cases enable row level security;
alter table public.ftz_book_inbond_history enable row level security;
revoke all on public.ftz_book_inbonds,public.ftz_book_inbond_cases,public.ftz_book_inbond_history from public,anon,authenticated;
grant select on public.ftz_book_inbonds,public.ftz_book_inbond_cases,public.ftz_book_inbond_history to authenticated;
grant insert(organization_id,inbond_number,entry_type,direction,customer,carrier,origin_port,destination_port,reference,filed_on,accepted_on,departure_on,arrived_on,zone_arrival_on,last_port_arrival_on,deadline_date,deadline_basis,deadline_satisfied_on,deadline_evidence,follow_up_on,closed_on,closure_evidence,notes) on public.ftz_book_inbonds to authenticated;
grant update(inbond_number,entry_type,direction,customer,carrier,origin_port,destination_port,reference,filed_on,accepted_on,departure_on,arrived_on,zone_arrival_on,last_port_arrival_on,deadline_date,deadline_basis,deadline_satisfied_on,deadline_evidence,follow_up_on,closed_on,closure_evidence,notes,archived_at,archive_reason) on public.ftz_book_inbonds to authenticated;
grant insert(organization_id,inbond_id,case_id) on public.ftz_book_inbond_cases to authenticated;
create policy ftz_ib_read on public.ftz_book_inbonds for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy ftz_ib_add on public.ftz_book_inbonds for insert to authenticated with check(public.nodara_is_org_member(organization_id) and created_by=(select auth.uid()));
create policy ftz_ib_edit on public.ftz_book_inbonds for update to authenticated using(public.nodara_is_org_member(organization_id)) with check(public.nodara_is_org_member(organization_id));
create policy ftz_ib_links_read on public.ftz_book_inbond_cases for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy ftz_ib_links_add on public.ftz_book_inbond_cases for insert to authenticated with check(public.nodara_is_org_member(organization_id) and created_by=(select auth.uid()) and exists(select 1 from public.ftz_book_inbonds b where b.organization_id=ftz_book_inbond_cases.organization_id and b.id=inbond_id and b.archived_at is null) and exists(select 1 from public.ftz_book_cases c join public.ftz_book_lines l on l.organization_id=c.organization_id and l.id=c.anchor_line_id where c.organization_id=ftz_book_inbond_cases.organization_id and c.id=case_id and l.archived_at is null));
create policy ftz_ib_history_read on public.ftz_book_inbond_history for select to authenticated using(public.nodara_is_org_member(organization_id));
create function nodara_private.ftz_book_inbond_audit() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new is not distinct from old then return new;end if;
 if auth.uid() is null or not public.nodara_is_org_member(old.organization_id) then raise exception 'Workspace access denied';end if;
 new.updated_at=clock_timestamp();
 insert into public.ftz_book_inbond_history(organization_id,inbond_id,changed_by,previous,revised) values(old.organization_id,old.id,auth.uid(),to_jsonb(old),to_jsonb(new));
 return new;
end $$;
revoke all on function nodara_private.ftz_book_inbond_audit() from public,anon,authenticated;
create trigger ftz_book_inbond_audit before update on public.ftz_book_inbonds for each row execute function nodara_private.ftz_book_inbond_audit();
-- All data and counts respect table RLS, no elevated API.
create function public.nodara_ftz_book_inbonds_page(p_organization_id uuid,p_case_id uuid default null,p_query text default '',p_scope text default 'open',p_offset int default 0,p_limit int default 50)
returns jsonb language sql stable security invoker set search_path='' as $$
 with base as materialized (
 select b.*, (now() at time zone 'America/New_York')::date as local_day,
 coalesce((select jsonb_agg(jsonb_build_object('case_id',c.id,'admission_number',l.admission_number,'archive_batch',l.archive_batch,'customer',l.customer,'zone_status',l.zone_status,'admission_date',l.admission_date) order by l.admission_number)
 from public.ftz_book_inbond_cases k join public.ftz_book_cases c on c.organization_id=k.organization_id and c.id=k.case_id join public.ftz_book_lines l on l.organization_id=c.organization_id and l.id=c.anchor_line_id
 where k.organization_id=b.organization_id and k.inbond_id=b.id),'[]'::jsonb) as cases
 from public.ftz_book_inbonds b where b.organization_id=p_organization_id and (p_case_id is null or exists(select 1 from public.ftz_book_inbond_cases k where k.organization_id=b.organization_id and k.inbond_id=b.id and k.case_id=p_case_id))
 ), flags as (
 select b.*, case when archived_at is not null then 'removed' when deadline_date is not null and deadline_satisfied_on is null and deadline_date<local_day then 'overdue' when deadline_date is not null and deadline_satisfied_on is null and deadline_date<=local_day+3 then 'due' when deadline_date is null and deadline_satisfied_on is null and closed_on is null then 'unverified' when closed_on is null and follow_up_on<=local_day then 'followup' when closed_on is not null then 'closed' else 'open' end as risk
 from base b
 ), filtered as (
 select * from flags where (p_scope='all' or p_scope='open' and archived_at is null and (closed_on is null or deadline_date is not null and deadline_satisfied_on is null) or p_scope='attention' and risk in ('overdue','due','unverified','followup') or p_scope='closed' and closed_on is not null and archived_at is null or p_scope='removed' and archived_at is not null)
 and (coalesce(btrim(p_query),'')='' or strpos(lower(concat_ws(' ',inbond_number,customer,carrier,reference,origin_port,destination_port,cases::text)),lower(btrim(p_query)))>0)
 ), page as (
 select * from filtered order by case risk when 'overdue' then 0 when 'due' then 1 when 'followup' then 2 when 'unverified' then 3 when 'open' then 4 when 'closed' then 5 else 6 end,deadline_date nulls last,follow_up_on nulls last,inbond_number,id
 limit greatest(1,least(coalesce(p_limit,50),100)) offset greatest(0,coalesce(p_offset,0))
 )
 select jsonb_build_object('total',(select count(*) from filtered),'open',(select count(*) from flags where archived_at is null and (closed_on is null or deadline_date is not null and deadline_satisfied_on is null)),'due',(select count(*) from flags where risk in ('overdue','due')),'unverified',(select count(*) from flags where risk='unverified'),'followup',(select count(*) from flags where risk='followup'),'rows',coalesce((select jsonb_agg(to_jsonb(page)) from page),'[]'::jsonb));
$$;
revoke all on function public.nodara_ftz_book_inbonds_page(uuid,uuid,text,text,int,int) from public,anon;
grant execute on function public.nodara_ftz_book_inbonds_page(uuid,uuid,text,text,int,int) to authenticated;
