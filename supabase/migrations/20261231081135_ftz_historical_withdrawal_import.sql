-- Historical withdrawal batches reuse the existing immutable operation and movement ledger.
-- Preview is read-only, tenant-scoped; commit locks and revalidates the entire batch.
alter table public.ftz_book_operations add column source_file text not null default '' check(length(source_file)<=300);
create function public.nodara_ftz_book_withdrawal_preview(p_organization_id uuid,p_rows jsonb)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare result jsonb;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 1000 or length(p_rows::text)>5000000 then raise exception 'Import 1–1,000 withdrawal lines';end if;
 with requested as materialized (
  select ord::int row_index,
   btrim(coalesce(r->>'operation_number','')) operation_number,
   case when r->>'operation_date' ~ '^\d{4}-\d{2}-\d{2}$' and pg_input_is_valid(r->>'operation_date','date') then (r->>'operation_date')::date end operation_date,
   btrim(coalesce(r->>'admission_number','')) admission_number,btrim(coalesce(r->>'source_line','')) source_line,
   btrim(coalesce(r->>'part_number','')) part_number,btrim(coalesce(r->>'uin','')) uin,btrim(coalesce(r->>'lot_number','')) lot_number,
   case when r->>'quantity' ~ '^\d{1,13}(\.\d{1,6})?$' then (r->>'quantity')::numeric end quantity,
   upper(btrim(coalesce(r->>'uom',''))) uom,btrim(coalesce(r->>'reference','')) reference,btrim(coalesce(r->>'destination','')) destination,
   btrim(coalesce(r->>'notes','')) notes,btrim(coalesce(r->>'line_notes','')) line_notes,
   coalesce(r->>'matched_line_id','') matched_line_id
  from jsonb_array_elements(p_rows) with ordinality x(r,ord)
 ), candidates as materialized (
  select q.*, c.candidate_count,c.options,
   case when c.candidate_count=1 then (c.options->0->>'id')::uuid end line_id
  from requested q
  cross join lateral (
   select count(*) candidate_count,coalesce(jsonb_agg(to_jsonb(m) order by m.source_line,m.id),'[]') options
   from (select l.id,l.source_line,l.part_number,l.uom,l.details->>'uin' uin,l.details->>'lot_number' lot_number
    from public.ftz_book_lines l where l.organization_id=p_organization_id and l.archived_at is null
    and l.admission_number=q.admission_number and
    (case when q.source_line<>'' then l.source_line=q.source_line
      when q.part_number<>'' or q.uin<>'' or q.lot_number<>'' then
       (q.part_number='' or l.part_number=q.part_number) and (q.uin='' or l.details->>'uin'=q.uin) and (q.lot_number='' or l.details->>'lot_number'=q.lot_number)
      else false end)
    order by l.source_line,l.id limit 11) m
  ) c
 ), matches as materialized (
  select q.*,l.admission_date,l.uom matched_uom,l.part_number matched_sku,l.details->>'uin' matched_uin,l.details->>'lot_number' matched_lot,
   o.id existing_id,x.id existing_line_id,
   (o.id is not null and o.operation_date=q.operation_date and o.reference=q.reference and o.destination=q.destination and o.notes=q.notes
    and x.id is not null and x.observed_quantity=q.quantity and x.uom=q.uom and x.notes=q.line_notes) is true existing_identical,
   (select count(*) from public.ftz_book_operation_lines a where a.organization_id=p_organization_id and a.operation_id=o.id) existing_count,
   exists(select 1 from public.ftz_book_events e where e.organization_id=p_organization_id and e.line_id=l.id and e.kind='OUT' and e.reference='Withdrawal '||q.operation_number) legacy_event,
   count(*) over(partition by q.operation_number,q.line_id) repeated_line,
   count(*) over(partition by q.operation_number) group_size,
   first_value(jsonb_build_array(q.operation_date,q.reference,q.destination,q.notes)) over(partition by q.operation_number order by q.row_index) first_header
  from candidates q
  left join public.ftz_book_lines l on l.organization_id=p_organization_id and l.id=q.line_id
  left join public.ftz_book_operations o on o.organization_id=p_organization_id and o.operation_type='WITHDRAWAL' and o.operation_number=q.operation_number
  left join public.ftz_book_operation_lines x on x.organization_id=p_organization_id and x.operation_id=o.id and x.line_id=q.line_id
 ), checked as materialized (
  select m.*,case
    when length(operation_number) not between 1 and 200 or length(admission_number) not between 1 and 200 or length(source_line)>200
      or length(part_number)>300 or length(uin)>300 or length(lot_number)>300 or length(reference)>300 or length(destination)>300 or length(notes)>4000 or length(line_notes)>2000
      then 'Missing identity or field exceeds length'
    when operation_date is null or operation_date>(now() at time zone 'America/New_York')::date then 'Invalid or future withdrawal date'
    when quantity is null or quantity<=0 or quantity>1000000000000 then 'Invalid positive withdrawal quantity'
    when uom !~ '^[A-Z0-9][A-Z0-9 ._-]{0,15}$' then 'Inventory UOM required'
    when candidate_count=0 then 'No active admission line matches; check admission and merchandise identifiers'
    when candidate_count>1 then 'Multiple active lines match; supply the exact admission line'
    when matched_line_id<>'' and matched_line_id<>line_id::text then 'Matched line changed since review; recheck file'
    when operation_date<admission_date then 'Withdrawal date precedes admission'
    when uom<>matched_uom then 'UOM differs from the admission; no automatic conversion'
    when (part_number<>'' and part_number is distinct from matched_sku) or (uin<>'' and uin is distinct from matched_uin) or (lot_number<>'' and lot_number is distinct from matched_lot) then 'Merchandise identifiers differ from admission line'
    when repeated_line>1 then 'Same withdrawal and admission line repeated; consolidate explicitly'
    when jsonb_build_array(operation_date,reference,destination,notes)<>first_header then 'Withdrawal rows have inconsistent date or header details'
    when existing_id is not null and (not existing_identical or existing_count<>group_size) then 'Existing withdrawal differs or is incomplete; review the whole transaction'
    when existing_id is null and legacy_event then 'An existing ledger movement uses this withdrawal reference; review it first'
   end issue
  from matches m
 ), group_check as materialized (
  select c.*,bool_or(issue is not null) over(partition by operation_number) group_has_issue from checked c
 ), intended as materialized (
  select line_id,operation_date,quantity from group_check where issue is null and not group_has_issue and existing_id is null
 ), affected as materialized (select distinct line_id from intended),
 daily as (
  select line_id,event_date,sum(existing_delta) old_delta,sum(new_delta) new_delta from (
   select e.line_id,e.event_date,case when e.kind='ADJUST_IN' then e.quantity when e.kind in ('OUT','ADJUST_OUT') then -e.quantity else 0 end existing_delta,0::numeric new_delta
    from public.ftz_book_events e join affected a on a.line_id=e.line_id where e.organization_id=p_organization_id
   union all select line_id,operation_date,0,-quantity from intended
  ) events group by line_id,event_date
 ), timeline as (
  select d.*,l.quantity+sum(old_delta+new_delta) over(partition by d.line_id order by event_date rows unbounded preceding) projected,l.quantity admitted
  from daily d join public.ftz_book_lines l on l.organization_id=p_organization_id and l.id=d.line_id
 ), balances as (
  select line_id,max(admitted)+sum(old_delta) current_balance,-sum(new_delta) new_withdrawals,max(admitted)+sum(old_delta+new_delta) projected_balance,min(projected) lowest_balance,min(event_date) filter(where projected<0) first_negative_date
  from timeline group by line_id
 ), classified as (
  select q.row_index,q.operation_number,q.admission_number,q.source_line,q.line_id,q.options,q.quantity::text quantity,q.matched_uom uom,q.matched_sku part_number,
   case when q.issue is not null then 'INVALID' when q.group_has_issue then 'CONFLICT' when q.existing_id is not null then 'IDENTICAL'
    when b.lowest_balance<0 then 'BALANCE_CONFLICT' else 'NEW' end status,
   coalesce(q.issue,case when q.group_has_issue then 'Another line of this transaction needs review' when q.existing_id is null and b.lowest_balance<0 then 'Projected balance is negative on '||b.first_negative_date::text end,'') issue,
   case when q.existing_id is null then b.current_balance::text end current_balance,
   case when q.existing_id is null then b.new_withdrawals::text end batch_withdrawals,
   case when q.existing_id is null then b.projected_balance::text end projected_balance,
   case when q.existing_id is null then b.lowest_balance::text end lowest_balance
  from group_check q left join balances b on b.line_id=q.line_id
 )
 select jsonb_build_object('new',count(*) filter(where status='NEW'),'identical',count(*) filter(where status='IDENTICAL'),'problems',count(*) filter(where status not in ('NEW','IDENTICAL')),
  'transactions',count(distinct operation_number) filter(where status='NEW'),'rows',jsonb_agg(to_jsonb(classified) order by row_index)) into result from classified;
 return result;
end $$;
revoke all on function public.nodara_ftz_book_withdrawal_preview(uuid,jsonb) from public,anon;
grant execute on function public.nodara_ftz_book_withdrawal_preview(uuid,jsonb) to authenticated;

-- Only this internal privileged writer can set import provenance; the existing authorized posting
-- function generates all operations, immutable line snapshots and events. No direct client writes.
create function nodara_private.ftz_book_import_withdrawals(p_organization_id uuid,p_rows jsonb,p_source_file text default '')
returns jsonb language plpgsql security definer set search_path='' as $$
declare preview jsonb; item record; i uuid; oid uuid; created integer:=0; added integer:=0; results jsonb:='[]';
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 1000 or length(p_rows::text)>5000000 then raise exception 'Import 1–1,000 withdrawal lines';end if;
 if length(coalesce(p_source_file,''))>300 then raise exception 'Source file name exceeds 300 characters';end if;
 if exists(select 1 from jsonb_array_elements(p_rows) r where not coalesce(pg_input_is_valid(r->>'matched_line_id','uuid'),false)) then raise exception 'Review and confirm the matched admission lines before importing';end if;
 perform pg_advisory_xact_lock(hashtextextended('ftz-book:'||p_organization_id::text,0));
 -- Lock in the same order as manual withdrawals; concurrent direct ledger events also take line locks.
 for i in select distinct (r->>'matched_line_id')::uuid from jsonb_array_elements(p_rows) r order by 1 loop
  perform pg_advisory_xact_lock(hashtextextended(i::text,0));
 end loop;
 preview:=public.nodara_ftz_book_withdrawal_preview(p_organization_id,p_rows);
 if (preview->>'problems')::int>0 then raise exception 'Withdrawal import no longer passes review; recheck matches and balances';end if;
 for item in
  select btrim(r->>'operation_number') number,(r->>'operation_date')::date op_date,btrim(coalesce(r->>'reference','')) reference,
   btrim(coalesce(r->>'destination','')) destination,btrim(coalesce(r->>'notes','')) notes,
   jsonb_agg(jsonb_build_object('line_id',r->>'matched_line_id','quantity',r->>'quantity','notes',btrim(coalesce(r->>'line_notes','')))) lines
  from jsonb_array_elements(p_rows) with ordinality x(r,ord)
  join jsonb_array_elements(preview->'rows') q on (q->>'row_index')::bigint=ord and q->>'status'='NEW'
  group by 1,2,3,4,5 order by 2,1
 loop
  oid:=nodara_private.ftz_book_post_operation(p_organization_id,'WITHDRAWAL',item.number,item.op_date,item.reference,item.destination,item.notes,item.lines,null);
  update public.ftz_book_operations set source_file=coalesce(p_source_file,'') where organization_id=p_organization_id and id=oid;
  created:=created+1;added:=added+jsonb_array_length(item.lines);
  results:=results||jsonb_build_array(jsonb_build_object('id',oid,'operation_number',item.number));
 end loop;
 return jsonb_build_object('transactions',created,'added',added,'skipped',(preview->>'identical')::int,'operations',results);
end $$;
revoke all on function nodara_private.ftz_book_import_withdrawals(uuid,jsonb,text) from public,anon;
grant execute on function nodara_private.ftz_book_import_withdrawals(uuid,jsonb,text) to authenticated;
create function public.nodara_ftz_book_import_withdrawals(p_organization_id uuid,p_rows jsonb,p_source_file text default '')
returns jsonb language sql security invoker set search_path='' as $$ select nodara_private.ftz_book_import_withdrawals(p_organization_id,p_rows,p_source_file) $$;
revoke all on function public.nodara_ftz_book_import_withdrawals(uuid,jsonb,text) from public,anon;
grant execute on function public.nodara_ftz_book_import_withdrawals(uuid,jsonb,text) to authenticated;
