-- Documentary case identity and transaction records; no WR, CR or cargo-object dependency.
create table public.ftz_book_cases (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null references public.organizations(id),
 anchor_line_id uuid not null,
 created_at timestamptz not null default now(),
 created_by uuid not null default auth.uid(),
 unique(organization_id,id),unique(organization_id,anchor_line_id),
 foreign key(organization_id,anchor_line_id) references public.ftz_book_lines(organization_id,id)
);
create table public.ftz_book_case_records (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null,
 case_id uuid not null,
 kind text not null check(kind in ('NOTE','REFERENCE','INSPECTION','EXCEPTION')),
 subject text not null check(length(btrim(subject)) between 1 and 250),
 content text not null default '' check(length(content)<=10000),
 record_date date not null,
 created_at timestamptz not null default now(),
 created_by uuid not null default auth.uid(),
 foreign key(organization_id,case_id) references public.ftz_book_cases(organization_id,id)
);
create index ftz_book_records_case on public.ftz_book_case_records(organization_id,case_id,record_date desc,id);

create table public.ftz_book_operations (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null references public.organizations(id),
 operation_type text not null check(operation_type in ('WITHDRAWAL','TALLY_IN','TALLY_OUT')),
 operation_number text not null check(length(btrim(operation_number)) between 1 and 200),
 operation_date date not null,
 reference text not null default '' check(length(reference)<=300),
 destination text not null default '' check(length(destination)<=300),
 notes text not null default '' check(length(notes)<=4000),
 related_withdrawal_id uuid,
 created_at timestamptz not null default now(),
 created_by uuid not null default auth.uid(),
 unique(organization_id,id),unique(organization_id,operation_type,operation_number),
 foreign key(organization_id,related_withdrawal_id) references public.ftz_book_operations(organization_id,id),
 check((operation_type='TALLY_OUT')=(related_withdrawal_id is not null))
);
create index ftz_book_operations_period on public.ftz_book_operations(organization_id,operation_type,operation_date desc,id);
create table public.ftz_book_operation_lines (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null,
 operation_id uuid not null,
 line_id uuid not null,
 expected_quantity numeric not null check(expected_quantity>=0 and expected_quantity<=1000000000000 and scale(expected_quantity)<=6),
 observed_quantity numeric not null check(observed_quantity>=0 and observed_quantity<=1000000000000 and scale(observed_quantity)<=6),
 variance numeric generated always as (observed_quantity-expected_quantity) stored,
 uom text not null,
 snapshot jsonb not null default '{}',
 ledger_event_id uuid references public.ftz_book_events(id),
 notes text not null default '' check(length(notes)<=2000),
 created_at timestamptz not null default now(),
 unique(organization_id,id),unique(organization_id,operation_id,line_id),
 foreign key(organization_id,operation_id) references public.ftz_book_operations(organization_id,id),
 foreign key(organization_id,line_id) references public.ftz_book_lines(organization_id,id)
);
create index ftz_book_operation_line_fk on public.ftz_book_operation_lines(organization_id,line_id,operation_id);
create table public.ftz_book_discrepancy_notes (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null,
 operation_line_id uuid not null,
 resolution text not null check(resolution in ('OPEN','EXPLAINED','REPORTED')),
 notes text not null check(length(btrim(notes)) between 1 and 4000),
 created_at timestamptz not null default now(),
 created_by uuid not null default auth.uid(),
 foreign key(organization_id,operation_line_id) references public.ftz_book_operation_lines(organization_id,id)
);
create index ftz_book_discrepancy_history on public.ftz_book_discrepancy_notes(organization_id,operation_line_id,created_at desc,id);

alter table public.ftz_book_cases enable row level security;
alter table public.ftz_book_case_records enable row level security;
alter table public.ftz_book_operations enable row level security;
alter table public.ftz_book_operation_lines enable row level security;
alter table public.ftz_book_discrepancy_notes enable row level security;
revoke all on public.ftz_book_cases,public.ftz_book_case_records,public.ftz_book_operations,public.ftz_book_operation_lines,public.ftz_book_discrepancy_notes from public,anon,authenticated;
grant select on public.ftz_book_cases,public.ftz_book_case_records,public.ftz_book_operations,public.ftz_book_operation_lines,public.ftz_book_discrepancy_notes to authenticated;
grant insert(organization_id,case_id,kind,subject,content,record_date) on public.ftz_book_case_records to authenticated;
grant insert(organization_id,operation_line_id,resolution,notes) on public.ftz_book_discrepancy_notes to authenticated;
create policy book_cases_read on public.ftz_book_cases for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy book_records_read on public.ftz_book_case_records for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy book_records_add on public.ftz_book_case_records for insert to authenticated with check(public.nodara_is_org_member(organization_id) and created_by=(select auth.uid()) and exists(select 1 from public.ftz_book_cases c join public.ftz_book_lines l on l.id=c.anchor_line_id and l.organization_id=c.organization_id where c.id=case_id and c.organization_id=ftz_book_case_records.organization_id and l.archived_at is null));
create policy book_operations_read on public.ftz_book_operations for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy book_operation_lines_read on public.ftz_book_operation_lines for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy book_discrepancy_read on public.ftz_book_discrepancy_notes for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy book_discrepancy_add on public.ftz_book_discrepancy_notes for insert to authenticated with check(public.nodara_is_org_member(organization_id) and created_by=(select auth.uid()) and exists(select 1 from public.ftz_book_operation_lines x where x.id=operation_line_id and x.organization_id=ftz_book_discrepancy_notes.organization_id and x.variance<>0));

-- A case's anchor remains stable when the admission is archived/reimported.
create function nodara_private.ftz_book_open_case(p_organization_id uuid,p_admission_number text,p_archive_batch uuid default null) returns uuid language plpgsql security definer set search_path='' as $$
declare c uuid; l uuid;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 perform pg_advisory_xact_lock(hashtextextended('ftz-book:'||p_organization_id::text,0));
 select a.id into c from public.ftz_book_cases a join public.ftz_book_lines b on b.id=a.anchor_line_id and b.organization_id=a.organization_id where a.organization_id=p_organization_id and b.admission_number=p_admission_number and b.archive_batch is not distinct from p_archive_batch limit 1;
 if found then return c;end if;
 select id into l from public.ftz_book_lines where organization_id=p_organization_id and admission_number=p_admission_number and archive_batch is not distinct from p_archive_batch order by created_at,id limit 1;
 if not found then raise exception 'Admission not found';end if;
 insert into public.ftz_book_cases(organization_id,anchor_line_id) values(p_organization_id,l) returning id into c;
 return c;
end $$;
revoke all on function nodara_private.ftz_book_open_case(uuid,text,uuid) from public,anon;
grant execute on function nodara_private.ftz_book_open_case(uuid,text,uuid) to authenticated;
create function public.nodara_ftz_book_open_case(p_organization_id uuid,p_admission_number text,p_archive_batch uuid default null) returns uuid language sql set search_path='' as $$ select nodara_private.ftz_book_open_case(p_organization_id,p_admission_number,p_archive_batch) $$;
revoke all on function public.nodara_ftz_book_open_case(uuid,text,uuid) from public,anon;
grant execute on function public.nodara_ftz_book_open_case(uuid,text,uuid) to authenticated;

-- Only the posting function can create a withdrawal header/line and its ledger events.
create function nodara_private.ftz_book_post_operation(p_organization_id uuid,p_type text,p_number text,p_date date,p_reference text,p_destination text,p_notes text,p_rows jsonb,p_related_withdrawal_id uuid default null) returns uuid language plpgsql security definer set search_path='' as $$
declare oid uuid; item jsonb; l public.ftz_book_lines%rowtype; prior public.ftz_book_operations%rowtype; expected numeric; actual numeric; eid uuid; i uuid;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if p_type not in ('WITHDRAWAL','TALLY_IN','TALLY_OUT') or length(btrim(coalesce(p_number,''))) not between 1 and 200 or p_date is null or p_date>(now() at time zone 'America/New_York')::date then raise exception 'Valid type, reference number and non-future date required';end if;
 if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 1000 or length(p_rows::text)>2500000 then raise exception 'Select 1–1,000 merchandise lines';end if;
 if (select count(distinct r->>'line_id') from jsonb_array_elements(p_rows) r)<>jsonb_array_length(p_rows) then raise exception 'Each merchandise line may appear only once';end if;
 perform pg_advisory_xact_lock(hashtextextended('ftz-book:'||p_organization_id::text,0));
 if p_type='TALLY_OUT' then
  select * into prior from public.ftz_book_operations where organization_id=p_organization_id and id=p_related_withdrawal_id and operation_type='WITHDRAWAL';
  if not found or p_date<prior.operation_date then raise exception 'Select a posted withdrawal and date on or after its date';end if;
 elsif p_related_withdrawal_id is not null then raise exception 'Only tally-out refers to a withdrawal';end if;
 for i in select (r->>'line_id')::uuid from jsonb_array_elements(p_rows) r order by 1 loop
  perform pg_advisory_xact_lock(hashtextextended(i::text,0));
 end loop;
 insert into public.ftz_book_operations(organization_id,operation_type,operation_number,operation_date,reference,destination,notes,related_withdrawal_id)
 values(p_organization_id,p_type,btrim(p_number),p_date,btrim(coalesce(p_reference,'')),btrim(coalesce(p_destination,'')),coalesce(p_notes,''),p_related_withdrawal_id) returning id into oid;
 for item in select value from jsonb_array_elements(p_rows) loop
  select * into l from public.ftz_book_lines where organization_id=p_organization_id and id=(item->>'line_id')::uuid and archived_at is null;
  if not found then raise exception 'Merchandise line is unavailable or removed';end if;
  if p_date<l.admission_date then raise exception 'Date is before admission %',l.admission_number;end if;
  actual:=(item->>'quantity')::numeric;eid:=null;
  if actual is null or actual<0 or actual>1000000000000 or scale(actual)>6 or (p_type='WITHDRAWAL' and actual=0) then raise exception 'Enter valid quantities, using at most six decimal places';end if;
  if p_type='WITHDRAWAL' then
   expected:=actual;
   -- Existing event guard serializes and rejects negative balance, including backdated withdrawals.
   insert into public.ftz_book_events(organization_id,line_id,event_date,kind,quantity,reference,notes)
   values(p_organization_id,l.id,p_date,'OUT',actual,'Withdrawal '||btrim(p_number),left(concat_ws(' · ',nullif(p_reference,''),nullif(p_destination,''),nullif(p_notes,''),nullif(item->>'notes','')),2000)) returning id into eid;
  elsif p_type='TALLY_IN' then expected:=l.quantity;
  else
   select observed_quantity into expected from public.ftz_book_operation_lines where organization_id=p_organization_id and operation_id=p_related_withdrawal_id and line_id=l.id;
   if not found then raise exception 'Tally-out line must belong to selected withdrawal';end if;
  end if;
  insert into public.ftz_book_operation_lines(organization_id,operation_id,line_id,expected_quantity,observed_quantity,uom,snapshot,ledger_event_id,notes)
  values(p_organization_id,oid,l.id,expected,actual,l.uom,jsonb_build_object('admission_number',l.admission_number,'source_line',l.source_line,'part_number',l.part_number,'description',l.description,'customer',l.customer,'zone_status',l.zone_status,'lot',l.details->>'lot_number','uin',l.details->>'uin'),eid,coalesce(item->>'notes',''));
 end loop;
 return oid;
end $$;
revoke all on function nodara_private.ftz_book_post_operation(uuid,text,text,date,text,text,text,jsonb,uuid) from public,anon;
grant execute on function nodara_private.ftz_book_post_operation(uuid,text,text,date,text,text,text,jsonb,uuid) to authenticated;
create function public.nodara_ftz_book_post_operation(p_organization_id uuid,p_type text,p_number text,p_date date,p_reference text,p_destination text,p_notes text,p_rows jsonb,p_related_withdrawal_id uuid default null) returns uuid language sql set search_path='' as $$ select nodara_private.ftz_book_post_operation(p_organization_id,p_type,p_number,p_date,p_reference,p_destination,p_notes,p_rows,p_related_withdrawal_id) $$;
revoke all on function public.nodara_ftz_book_post_operation(uuid,text,text,date,text,text,text,jsonb,uuid) from public,anon;
grant execute on function public.nodara_ftz_book_post_operation(uuid,text,text,date,text,text,text,jsonb,uuid) to authenticated;

-- Tenant-scoped paginated lists, including discrepancy status, with optional archived case scope.
create function public.nodara_ftz_book_operations_page(p_organization_id uuid,p_kind text,p_start date,p_end date,p_query text default '',p_offset integer default 0,p_limit integer default 100,p_admission text default null,p_archive_batch uuid default null) returns jsonb language plpgsql stable set search_path='' as $$
declare result jsonb;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if p_kind not in ('WITHDRAWAL','TALLY_IN','TALLY_OUT','TALLIES','DISCREPANCY') or p_start is null or p_end is null or p_start>p_end or p_offset<0 or p_limit not between 1 and 500 then raise exception 'Invalid report parameters';end if;
 with matched as (
  select o.*,x.id operation_line_id,x.line_id,x.expected_quantity,x.observed_quantity,x.variance,x.uom,x.snapshot,x.notes line_notes,l.archived_at,
    coalesce(n.resolution,'OPEN') resolution,n.notes resolution_notes,n.created_at resolution_date
  from public.ftz_book_operations o join public.ftz_book_operation_lines x on x.organization_id=o.organization_id and x.operation_id=o.id
   join public.ftz_book_lines l on l.organization_id=x.organization_id and l.id=x.line_id
   left join lateral(select d.resolution,d.notes,d.created_at from public.ftz_book_discrepancy_notes d where d.organization_id=x.organization_id and d.operation_line_id=x.id order by d.created_at desc,d.id desc limit 1)n on true
  where o.organization_id=p_organization_id and o.operation_date between p_start and p_end
  and (p_admission is null or (l.admission_number=p_admission and l.archive_batch is not distinct from p_archive_batch))
  and (case p_kind when 'DISCREPANCY' then x.variance<>0 when 'TALLIES' then o.operation_type in ('TALLY_IN','TALLY_OUT') else o.operation_type=p_kind end)
  and (coalesce(p_query,'')='' or strpos(lower(concat_ws(' ',o.operation_number,o.reference,o.destination,x.snapshot::text,o.notes)),lower(p_query))>0)
 ), grouped as (
 select id,operation_type,operation_number,operation_date,reference,destination,notes,related_withdrawal_id,created_at,count(*) line_count,count(*) filter(where variance<>0) discrepancy_count,count(*) filter(where archived_at is not null) removed_lines
 from matched group by id,operation_type,operation_number,operation_date,reference,destination,notes,related_withdrawal_id,created_at
 ), output as (
 select to_jsonb(g) item,g.operation_date sort_date,g.id::text sort_key from grouped g where p_kind<>'DISCREPANCY'
 union all select to_jsonb(m),m.operation_date,m.operation_line_id::text from matched m where p_kind='DISCREPANCY'
 ), page as (select * from output order by sort_date desc,sort_key offset p_offset limit p_limit)
 select jsonb_build_object('total',(select count(*) from output),'rows',coalesce((select jsonb_agg(item order by sort_date desc,sort_key) from page),'[]'),'line_count',(select count(*) from matched),'differences',(select count(*) from matched where variance<>0)) into result;
 return result;
end $$;
revoke all on function public.nodara_ftz_book_operations_page(uuid,text,date,date,text,integer,integer,text,uuid) from public,anon;
grant execute on function public.nodara_ftz_book_operations_page(uuid,text,date,date,text,integer,integer,text,uuid) to authenticated;

-- Match document context to the tenant before allowing the existing document manager to link evidence.
create function public.nodara_validate_book_document_link() returns trigger language plpgsql set search_path='' as $$
begin
 if new.context_type='FTZ_BOOK_ADMISSION' then
  if not exists(select 1 from public.ftz_book_cases c where c.id=new.context_id and c.organization_id=new.organization_id) then raise exception 'FTZ case workspace mismatch';end if;
 elsif new.context_type='FTZ_BOOK_OPERATION' then
  if not exists(select 1 from public.ftz_book_operations o where o.id=new.context_id and o.organization_id=new.organization_id) then raise exception 'FTZ operation workspace mismatch';end if;
 elsif new.context_type='FTZ_BOOK_LINE' then
  if not exists(select 1 from public.ftz_book_lines l where l.id=new.context_id and l.organization_id=new.organization_id) then raise exception 'FTZ line workspace mismatch';end if;
 end if;
 return new;
end $$;
revoke all on function public.nodara_validate_book_document_link() from public,anon,authenticated;
create trigger trg_validate_book_document_link before insert or update on public.document_links for each row execute function public.nodara_validate_book_document_link();
