-- Exact release-order planning and atomic preparation; reuse the canonical inventory and custody ledger.
create or replace function public.nodara_cr_match_demand(d jsonb,p jsonb)
returns boolean language sql immutable security invoker set search_path='' as $$
select
 (coalesce(d->>'item','')='' or upper(btrim(d->>'item')) in (upper(btrim(p->>'sku')),upper(btrim(p->>'part_number'))))
 and (coalesce(d->>'sku','')='' or upper(btrim(d->>'sku'))=upper(btrim(p->>'sku')))
 and (coalesce(d->>'part_number','')='' or upper(btrim(d->>'part_number'))=upper(btrim(p->>'part_number')))
 and (coalesce(d->>'wr','')='' or upper(btrim(d->>'wr'))=upper(btrim(p->>'receipt_number')))
 and (coalesce(d->>'lot','')='' or upper(btrim(d->>'lot'))=upper(btrim(p->>'lot_number')))
 and (coalesce(d->>'serial','')='' or upper(btrim(d->>'serial'))=upper(btrim(p->>'serial_number')))
 and (coalesce(d->>'handling','')='' or upper(btrim(d->>'handling'))=any(array(select jsonb_array_elements_text(coalesce(p->'handling_codes','[]')))))
 and upper(btrim(d->>'uom'))=upper(btrim(p->>'uom'))
$$;
revoke all on function public.nodara_cr_match_demand(jsonb,jsonb) from public,anon;
grant execute on function public.nodara_cr_match_demand(jsonb,jsonb) to authenticated;

create or replace function public.nodara_cr_plan_order(p_id uuid,p_demands jsonb,p_strategy text default 'FIFO',p_regime text default 'GENERAL')
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare r public.cargo_releases%rowtype; d jsonb; p jsonb; pool jsonb; demands jsonb:='[]'; results jsonb:='[]'; allocations jsonb:='[]'; used jsonb:='{}'; detail jsonb; requested numeric; remaining numeric; free_qty numeric; take_qty numeric; at_qty numeric; cnt int; idx int:=0; shortages int:=0; ambiguous int:=0; result jsonb; key text; v_strategy text:=upper(p_strategy); v_regime text:=upper(p_regime); total_candidates int;
begin
 select * into r from public.cargo_releases where id=p_id;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Cargo release access denied';end if;
 if r.status in ('RELEASED','CANCELLED') or r.confirmed_at is not null or r.signed_at is not null or exists(select 1 from public.cargo_release_lines where cargo_release_id=r.id and staged_at is not null) then raise exception 'Reopen preparation before planning allocations';end if;
 if r.customer_id is null then raise exception 'Select a saved customer first';end if;
 if v_strategy not in ('FIFO','FEFO') or v_regime not in ('GENERAL','FTZ') then raise exception 'Select FIFO or FEFO and a stock regime';end if;
 if exists(select 1 from public.cargo_release_lines vl join lateral public.nodara_inventory_positions(r.organization_id,r.customer_id,null,null,vl.cargo_unit_id) vp on true where vl.cargo_release_id=r.id and ((v_regime='GENERAL' and vp.regulatory_state<>'GENERAL') or (v_regime='FTZ' and vp.regulatory_state<>'FTZ_POSTED'))) then raise exception 'This release already contains a different stock regime. Use a separate release.';end if;
 if jsonb_typeof(p_demands) is distinct from 'array' or jsonb_array_length(p_demands) not between 1 and 250 or octet_length(p_demands::text)>200000 then raise exception 'Provide 1 to 250 order lines';end if;
 for d in select value from jsonb_array_elements(p_demands) loop
  if jsonb_typeof(d)<>'object' then raise exception 'Invalid order row';end if;
  idx:=idx+1;
  if coalesce(d->>'quantity','') !~ '^[0-9]+(\.[0-9]{1,6})?$' then raise exception 'Row %: enter a positive quantity (max six decimals)',idx;end if;
  requested:=(d->>'quantity')::numeric;
  if requested<=0 or requested>1000000000 then raise exception 'Row %: positive quantity required',idx;end if;
  d:=jsonb_build_object('item',btrim(coalesce(d->>'item','')),'sku',btrim(coalesce(d->>'sku','')),'part_number',btrim(coalesce(d->>'part_number','')),'wr',btrim(coalesce(d->>'wr','')),'lot',btrim(coalesce(d->>'lot','')),'serial',btrim(coalesce(d->>'serial','')),'handling',btrim(coalesce(d->>'handling','')),'uom',upper(btrim(coalesce(d->>'uom',''))),'quantity',requested,'reference',left(btrim(coalesce(d->>'reference','')),200));
  if length(concat(d->>'item',d->>'sku',d->>'part_number',d->>'wr',d->>'lot',d->>'serial',d->>'handling'))=0 or coalesce(d->>'uom','') !~ '^[A-Z0-9][A-Z0-9 ._/-]{0,29}$' then raise exception 'Row %: enter an exact stock identifier and UOM',idx;end if;
  demands:=demands||jsonb_build_array(d);
 end loop;
 -- One position scan for the customer, then exact matching against SKU/part and any optional references. 
 -- All nested handling-unit codes are collected, not only the outer pallet.
 with recursive positions as materialized (
   select pos.*,coalesce(c.track_individually,false) tracked,
     case when v_regime='FTZ' and pos.stock_state='REGULATORY' then greatest(0,least(pos.quantity,coalesce(pos.ftz_posted_quantity,0))-pos.reserved) when v_regime='GENERAL' then pos.available else 0 end as free
   from public.nodara_inventory_positions(r.organization_id,r.customer_id,null,null,null) pos
   join public.cargo_units c on c.id=pos.cargo_id and c.organization_id=r.organization_id
   where (v_regime='GENERAL' and pos.regulatory_state='GENERAL') or (v_regime='FTZ' and pos.regulatory_state='FTZ_POSTED')
 ), ac as (
   select posrow.cargo_id leaf,c.id,c.parent_id,c.job_id,c.uin,c.handling_unit_code,array[c.id] path from positions posrow join public.cargo_units c on c.id=posrow.cargo_id and c.organization_id=r.organization_id
   union all
   select a.leaf,c.id,c.parent_id,c.job_id,c.uin,c.handling_unit_code,a.path||c.id from ac a join public.cargo_units c on c.id=a.parent_id and c.organization_id=r.organization_id and c.job_id=a.job_id where cardinality(a.path)<32 and not c.id=any(a.path)
 ), codes as (
   select leaf,jsonb_agg(distinct code) filter(where code is not null and code<>'') as vals
   from ac cross join lateral (values(upper(btrim(uin))), (upper(btrim(handling_unit_code))), (upper(id::text))) t(code) group by leaf
 ), candidates as (
   select posrow.cargo_id, posrow.received_at,posrow.expires_on,
   to_jsonb(posrow)||jsonb_build_object('handling_codes',coalesce(c.vals,'[]')) j from positions posrow join codes c on c.leaf=posrow.cargo_id
 ), matched as (
   select * from candidates c where exists(select 1 from jsonb_array_elements(demands) m(dem) where public.nodara_cr_match_demand(m.dem,c.j))
   order by case when v_strategy='FEFO' then expires_on end asc nulls last,received_at asc nulls last,cargo_id limit 10001
 ) select count(*),coalesce(jsonb_agg(j order by case when v_strategy='FEFO' then expires_on end asc nulls last,received_at asc nulls last,cargo_id),'[]') into total_candidates,pool from matched;
 if total_candidates>10000 then raise exception 'Order matches too many stock positions. Add exact WR, lot or handling-unit filters.';end if;
 idx:=0;
 for d in select value from jsonb_array_elements(demands) loop
  idx:=idx+1;requested:=(d->>'quantity')::numeric;remaining:=requested;detail:='[]';
  -- Only one distinct product may fulfill a demand line: e.g., a pallet with mixed SKUs needs separate lines.
  select count(distinct coalesce(nullif(pj->>'inventory_item_id',''),'legacy:'||upper(btrim(coalesce(nullif(pj->>'sku',''),nullif(pj->>'part_number',''),nullif(pj->>'description',''),pj->>'cargo_id'))))) into cnt
  from jsonb_array_elements(pool) a(pj) where public.nodara_cr_match_demand(d,pj);
  if cnt>1 then
   ambiguous:=ambiguous+1;
   results:=results||jsonb_build_array(jsonb_build_object('row',idx,'demand',d,'status','AMBIGUOUS','planned',0,'shortage',requested,'positions','[]'::jsonb));
   continue;
  end if;
  for p in select value from jsonb_array_elements(pool) loop
   if remaining<=0 then exit;end if;
   if not coalesce(public.nodara_cr_match_demand(d,p),false) then continue;end if;
   key:=p->>'cargo_id';at_qty:=coalesce((used->>key)::numeric,0);free_qty:=greatest(0,(p->>'free')::numeric-at_qty);take_qty:=least(remaining,free_qty);
   -- Serial / individually tracked stock uses integral quantities.
   if coalesce((p->>'tracked')::boolean,false) or nullif(p->>'serial_number','') is not null then take_qty:=floor(take_qty);end if;
   if take_qty<=0 then continue;end if;
   used:=jsonb_set(used,array[key],to_jsonb(at_qty+take_qty),true);
   remaining:=remaining-take_qty;
   detail:=detail||jsonb_build_array(jsonb_build_object('cargo_id',key,'quantity',take_qty,'uom',p->>'uom','receipt_number',p->>'receipt_number','handling_unit',p->>'handling_unit','lot',p->>'lot_number','serial',p->>'serial_number','location',p->>'location_code','received_at',p->>'received_at','expires_on',p->>'expires_on','admission',p->>'admission_reference','identity',p->>'ftz_identity'));
  end loop;
  if remaining>0 then shortages:=shortages+1;end if;
  results:=results||jsonb_build_array(jsonb_build_object('row',idx,'demand',d,'status',case when remaining=0 then 'READY' when remaining=requested then 'NOT_AVAILABLE' else 'SHORTAGE' end,'planned',requested-remaining,'shortage',remaining,'positions',detail));
 end loop;
 select coalesce(jsonb_agg(jsonb_build_object('cargo_unit_id',e.key,'quantity',e.value,'uom',p1->>'uom','mode','add') order by e.key),'[]') into allocations
 from jsonb_each(used) e join lateral (select x from jsonb_array_elements(pool) q(x) where x->>'cargo_id'=e.key limit 1) pp(p1) on true;
 if jsonb_array_length(allocations)>500 then raise exception 'Order exceeds 500 distinct stock positions; split into smaller releases';end if;
 result:=jsonb_build_object('release',r.id,'customer',r.customer_id,'strategy',v_strategy,'regime',v_regime,'rows',results,'allocations',allocations,'short_rows',shortages,'ambiguous_rows',ambiguous);
 return result||jsonb_build_object('token',md5(result::text));
end $$;
revoke all on function public.nodara_cr_plan_order(uuid,jsonb,text,text) from public,anon;
grant execute on function public.nodara_cr_plan_order(uuid,jsonb,text,text) to authenticated;

create or replace function public.nodara_cr_apply_order(p_id uuid,p_request uuid,p_demands jsonb,p_strategy text,p_regime text,p_token text,p_allow_partial boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases; v jsonb; prior jsonb; fingerprint text;
begin
 if p_request is null or p_token is null then raise exception 'Request and reviewed plan are required';end if;
 select * into r from public.cargo_releases where id=p_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Cargo release access denied';end if;
 fingerprint:=md5(coalesce(p_demands::text,'')||coalesce(p_strategy,'')||coalesce(p_regime,'')||p_token||coalesce(p_allow_partial::text,''));
 select metadata into prior from public.cargo_release_activity where cargo_release_id=r.id and organization_id=r.organization_id and event_type='ORDER_ALLOCATED' and metadata->>'request_id'=p_request::text limit 1;
 if found then if prior->>'fingerprint'<>fingerprint then raise exception 'Request ID has already been used for another plan';end if;return prior||jsonb_build_object('retried',true);end if;
 perform public.nodara_cr_lock_open(r.id);perform public.nodara_cr_assert_preparation(r.id);
 v:=public.nodara_cr_plan_order(r.id,p_demands,p_strategy,p_regime);
 if v->>'token' is distinct from p_token then raise exception 'Stock or the plan changed. Recalculate and review before allocating.';end if;
 if (v->>'ambiguous_rows')::int>0 then raise exception 'Resolve ambiguous product matches before allocating';end if;
 if (v->>'short_rows')::int>0 and not coalesce(p_allow_partial,false) then raise exception 'Review shortages and explicitly authorize a partial allocation';end if;
 if jsonb_array_length(v->'allocations')=0 then raise exception 'No eligible stock to allocate';end if;
 perform public.nodara_cr_allocate_batch(r.id,v->'allocations');
 prior:=jsonb_build_object('request_id',p_request,'fingerprint',fingerprint,'strategy',p_strategy,'regime',p_regime,'short_rows',v->'short_rows','plan',v-'token','partial_authorized',coalesce(p_allow_partial,false),'positions',jsonb_array_length(v->'allocations'));
 perform public.nodara_cr_event(r.id,'ORDER_ALLOCATED','Customer release instructions allocated',prior);
 return prior;
end $$;
revoke all on function public.nodara_cr_apply_order(uuid,uuid,jsonb,text,text,text,boolean) from public,anon;
grant execute on function public.nodara_cr_apply_order(uuid,uuid,jsonb,text,text,text,boolean) to authenticated;

-- Atomic physical repack of the entire reserved quantity of one unpicked general stock line.
create or replace function public.nodara_cr_repack_line(p_release uuid,p_line uuid,p_request uuid,p_package text,p_note text,p_weight numeric default null,p_length numeric default null,p_width numeric default null,p_height numeric default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases; l public.cargo_release_lines; c public.cargo_units; p record; v jsonb; prior jsonb; fingerprint text; package text:=upper(btrim(p_package));
begin
 select * into r from public.cargo_releases where id=p_release for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Cargo release access denied';end if;
 if p_request is null or p_line is null or package not in ('PALLET','BOX','CARTON','CRATE','BAG','DRUM','BUNDLE','OTHER') or nullif(btrim(p_note),'') is null then raise exception 'Choose the new packaging and document the actual work performed';end if;
 if exists(select 1 from unnest(array[p_weight,p_length,p_width,p_height]) x where x is not null and (x<=0 or x>1000000000 or x::text in ('NaN','Infinity','-Infinity'))) then raise exception 'Measurements must be positive or blank';end if;
 fingerprint:=md5(jsonb_build_array(p_line,package,p_note,p_weight,p_length,p_width,p_height)::text);
 select metadata into prior from public.cargo_release_activity where cargo_release_id=r.id and organization_id=r.organization_id and event_type='REPACKED' and metadata->>'request_id'=p_request::text limit 1;
 if found then if prior->>'fingerprint'<>fingerprint then raise exception 'Request ID has already been used';end if;return prior||jsonb_build_object('retried',true);end if;
 perform public.nodara_cr_lock_open(r.id);perform public.nodara_cr_assert_preparation(r.id);
 select * into l from public.cargo_release_lines where id=p_line and cargo_release_id=r.id and organization_id=r.organization_id for update;
 if not found or coalesce(l.picked_quantity,0)>0 or l.pick_exception is not null or exists(select 1 from public.cargo_release_pick_events where cargo_release_line_id=l.id) then raise exception 'Repack requires an unpicked allocation without pick history or exception';end if;
 select * into c from public.cargo_units where id=l.cargo_unit_id and organization_id=r.organization_id for update;
 if not found or c.inventory_item_id is null or c.track_individually or nullif(btrim(c.serial_number),'') is not null then raise exception 'Repack requires a non-serialized inventory-linked cargo level';end if;
 select * into p from public.nodara_inventory_positions(r.organization_id,r.customer_id,null,null,c.id);
 if not found or p.regulatory_state<>'GENERAL' or p.stock_state not in ('AVAILABLE','PARTIAL','ALLOCATED') then raise exception 'Regulatory, hold or stock review required. Repack is limited to eligible general stock.';end if;
 if exists(select 1 from public.cargo_release_lines x join public.cargo_releases y on y.id=x.cargo_release_id where x.cargo_unit_id=c.id and x.id<>l.id and y.status not in ('RELEASED','CANCELLED','CANCELED','VOID','COMPLETED','CLOSED','DELETED')) then raise exception 'Another open release reserves this source; repack cannot change shared reservations';end if;
 perform public.remove_cargo_release_line_allocation(l.id);
 v:=public.inventory_repack(c.id,l.requested_quantity,package,p.location_id,p_weight,p_length,p_width,p_height,'CR '||r.release_number||': '||left(btrim(p_note),2000));
 perform public.nodara_cr_allocate_batch(r.id,jsonb_build_array(jsonb_build_object('cargo_unit_id',v->>'new_child_id','quantity',l.requested_quantity,'uom',l.uom,'mode','add')));
 prior:=v||jsonb_build_object('request_id',p_request,'fingerprint',fingerprint,'old_line',l.id,'package',package,'note',left(btrim(p_note),2000),'uom',l.uom);
 perform public.nodara_cr_event(r.id,'REPACKED','Repacked allocated stock and reserved new handling unit',prior);
 return prior;
end $$;
revoke all on function public.nodara_cr_repack_line(uuid,uuid,uuid,text,text,numeric,numeric,numeric,numeric) from public,anon;
grant execute on function public.nodara_cr_repack_line(uuid,uuid,uuid,text,text,numeric,numeric,numeric,numeric) to authenticated;

-- Linked return draft for general cargo only: a new WR, never a destructive reversal or immediate stock increment.
create or replace function public.nodara_cr_start_return(p_release uuid,p_request uuid,p_lines jsonb,p_reason text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases; l public.cargo_release_lines; x jsonb; expected jsonb:='[]'; q numeric; prior_qty numeric; v jsonb; w uuid; j uuid; old jsonb; f text; w_status text;
begin
 select * into r from public.cargo_releases where id=p_release for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Cargo release access denied';end if;
 if r.status<>'RELEASED' or r.confirmed_at is null then raise exception 'Complete the physical release first';end if;
 if r.customer_id is null or p_request is null or nullif(btrim(p_reason),'') is null or jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 250 then raise exception 'Return reason, customer and 1–250 release lines are required';end if;
 -- Regulatory returns require their own approved admission or entry; never restore general stock.
 if exists(select 1 from public.ftz_dispositions d where d.cargo_release_id=r.id and d.status in ('AUTHORIZED','POSTED')) or exists(select 1 from public.cargo_release_lines rl join public.cargo_units c on c.id=rl.cargo_unit_id join public.ftz_inventory_identity_cargo ic on ic.cargo_object_id=coalesce(c.cargo_object_id,c.id) where rl.cargo_release_id=r.id and ic.organization_id=r.organization_id) then raise exception 'FTZ/regulated returns require a separately verified regulatory receiving workflow';end if;
 f:=md5(p_lines::text||btrim(p_reason));
 select metadata into old from public.cargo_release_activity where cargo_release_id=r.id and organization_id=r.organization_id and event_type='RETURN_STARTED' and metadata->>'request_id'=p_request::text limit 1;
 if found then if old->>'fingerprint'<>f then raise exception 'Request ID already used';end if;return old||jsonb_build_object('retried',true);end if;
 if exists(select 1 from jsonb_array_elements(p_lines) s(row) group by row->>'line_id' having count(*)>1) then raise exception 'Duplicate return lines';end if;
 for x in select value from jsonb_array_elements(p_lines) order by value->>'line_id' loop
  select * into l from public.cargo_release_lines where id=(x->>'line_id')::uuid and cargo_release_id=r.id and organization_id=r.organization_id;
  if not found or coalesce(x->>'quantity','') !~ '^[0-9]+(\.[0-9]{1,6})?$' then raise exception 'Invalid return quantity or release line';end if;
  q:=(x->>'quantity')::numeric;
  -- Existing non-cancelled return WRs reserve the authorized expected quantity; a deleted draft no longer blocks.
  select coalesce(sum((z->>'quantity')::numeric),0) into prior_qty from public.warehouse_receipts wr cross join lateral jsonb_array_elements(coalesce(wr.expected_snapshot->'return_lines','[]')) z
  where wr.organization_id=r.organization_id and wr.expected_source_type='CARGO_RELEASE_RETURN' and wr.expected_source_id=r.id and wr.status::text<>'cancelled' and z->>'release_line_id'=l.id::text;
  if q<=0 or prior_qty+q>l.requested_quantity then raise exception 'Return quantity exceeds the released quantity not already assigned to a return receipt';end if;
  expected:=expected||jsonb_build_array(jsonb_build_object('release_line_id',l.id,'sku',coalesce(l.sku,''),'part_number',coalesce(l.part_number,''),'description',coalesce((select c.description from public.cargo_units c where c.id=l.cargo_unit_id and c.organization_id=r.organization_id),'Returned cargo'),'lot',coalesce(l.lot_number,''),'serial',coalesce(l.serial_number,''),'quantity',q,'uom',l.uom,'note','Original release '||r.release_number));
 end loop;
 v:=public.nodara_start_receiving(r.organization_id,p_request,'CARGO_RELEASE',r.release_number,null,null,jsonb_build_object('source','CARGO_RELEASE_RETURN','source_release_id',r.id,'reference',r.release_number,'return_lines',expected,'return_reason',left(btrim(p_reason),2000)));
 w:=(v->>'warehouse_receipt_id')::uuid;j:=(v->>'job_id')::uuid;
 if coalesce((v->>'existing')::boolean,false) then raise exception 'Receiving request ID already exists';end if;
 update public.jobs set customer_id=r.customer_id,description='Return against '||r.release_number where id=j and organization_id=r.organization_id;
 update public.warehouse_receipts set expected_source_type='CARGO_RELEASE_RETURN',expected_source_id=r.id where id=w and organization_id=r.organization_id;
 -- Pre-fill a verification draft only. Warehouse must count and inspect actual returns separately.
 perform public.nodara_ops_save_report('WR',w,gen_random_uuid(),null,'VERIFICATION','Return verification · '||r.release_number,jsonb_build_object('mode','MANUAL','expected',expected,'actual','[]'::jsonb,'groups',jsonb_build_array('item'),'expected_label','Original release '||r.release_number,'notes',left(btrim(p_reason),2000),'sources','[]'::jsonb,'evidence','[]'::jsonb),false,false);
 old:=jsonb_build_object('request_id',p_request,'fingerprint',f,'warehouse_receipt_id',w,'receipt_number',v->>'receipt_number','reason',left(btrim(p_reason),2000),'lines',expected);
 perform public.nodara_cr_event(r.id,'RETURN_STARTED','Linked return warehouse receipt created; no stock restored',old);
 return old;
end $$;
revoke all on function public.nodara_cr_start_return(uuid,uuid,jsonb,text) from public,anon;
grant execute on function public.nodara_cr_start_return(uuid,uuid,jsonb,text) to authenticated;

-- Resolve physical location and nested package identifiers in one read, even when a child inherits its location.
create or replace function public.nodara_cr_line_context(p_id uuid)
returns table(line_id uuid,location_code text,handling_path text,handling_code text,serialized boolean,inventory_linked boolean,handling_codes text[])
language sql stable security invoker set search_path='' as $$
with recursive eligible as (
 select l.id,l.cargo_unit_id,l.release_source_warehouse_location_id,r.organization_id,r.status
 from public.cargo_release_lines l join public.cargo_releases r on r.id=l.cargo_release_id and r.organization_id=l.organization_id
 where r.id=p_id and auth.uid() is not null and public.nodara_is_org_member(r.organization_id)
), ancestors as (
 select l.id line_id,c.id,c.parent_id,c.job_id,c.organization_id,c.warehouse_location_id,c.current_location_id,c.handling_unit_code,c.uin,c.package_type,c.serial_number,c.track_individually,c.inventory_item_id,0 depth,array[c.id] path
 from eligible l join public.cargo_units c on c.id=l.cargo_unit_id and c.organization_id=l.organization_id
 union all
 select a.line_id,c.id,c.parent_id,c.job_id,c.organization_id,c.warehouse_location_id,c.current_location_id,c.handling_unit_code,c.uin,c.package_type,c.serial_number,c.track_individually,c.inventory_item_id,a.depth+1,a.path||c.id
 from ancestors a join public.cargo_units c on c.id=a.parent_id and c.organization_id=a.organization_id and c.job_id=a.job_id
 where a.depth<31 and not c.id=any(a.path)
), rolled as (
 select a.line_id,(array_agg(coalesce(a.warehouse_location_id,a.current_location_id) order by a.depth) filter(where coalesce(a.warehouse_location_id,a.current_location_id) is not null))[1] loc,
 string_agg(coalesce(nullif(a.handling_unit_code,''),nullif(a.uin,''),a.package_type), ' / ' order by a.depth desc) handling_path,
 (array_agg(coalesce(nullif(a.handling_unit_code,''),nullif(a.uin,'')) order by a.depth) filter(where coalesce(nullif(a.handling_unit_code,''),nullif(a.uin,'')) is not null))[1] handling_code,
 coalesce(bool_or(coalesce(a.track_individually,false) or nullif(a.serial_number,'') is not null) filter(where depth=0),false) serialized,
 coalesce(bool_or(a.inventory_item_id is not null) filter(where depth=0),false) inventory_linked,
 array_remove(array_agg(upper(nullif(btrim(a.handling_unit_code),''))),null)||array_remove(array_agg(upper(nullif(btrim(a.uin),''))),null) handling_codes
 from ancestors a group by a.line_id
)
select e.id,l.code,t.handling_path,t.handling_code,coalesce(t.serialized,false),coalesce(t.inventory_linked,false),coalesce(t.handling_codes,array[]::text[])
from eligible e left join rolled t on t.line_id=e.id
left join public.warehouse_locations l on l.organization_id=e.organization_id and l.id=coalesce(case when e.status='RELEASED' then e.release_source_warehouse_location_id end,t.loc)
$$;
revoke all on function public.nodara_cr_line_context(uuid) from public,anon;
grant execute on function public.nodara_cr_line_context(uuid) to authenticated;

-- One confirmed handling-unit scan can record several ordinary inventory picks atomically.
create or replace function public.nodara_cr_pick_handling(p_release uuid,p_request uuid,p_scan text,p_lines jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases; x jsonb; l uuid; q numeric; prior jsonb; f text;
begin
 select * into r from public.cargo_releases where id=p_release for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Cargo release access denied';end if;
 if p_request is null or nullif(btrim(p_scan),'') is null or jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 250 then raise exception 'Scan a handling unit and select one or more actual picks';end if;
 f:=md5(p_lines::text||upper(btrim(p_scan)));
 select metadata into prior from public.cargo_release_activity where cargo_release_id=r.id and organization_id=r.organization_id and event_type='HANDLING_PICK' and metadata->>'request_id'=p_request::text limit 1;
 if found then if prior->>'fingerprint'<>f then raise exception 'Request already used';end if;return prior||jsonb_build_object('retried',true);end if;
 perform public.nodara_cr_lock_open(r.id);perform public.nodara_cr_assert_preparation(r.id);
 if exists(select 1 from jsonb_array_elements(p_lines) j(v) group by v->>'line_id' having count(*)>1) then raise exception 'Duplicate pick lines';end if;
 for x in select value from jsonb_array_elements(p_lines) order by value->>'line_id' loop
  l:=(x->>'line_id')::uuid;q:=(x->>'quantity')::numeric;
  if not exists(select 1 from public.nodara_cr_line_context(r.id) c where c.line_id=l and not c.serialized and upper(btrim(p_scan))=any(c.handling_codes)) then raise exception 'Scan does not match the allocated handling unit or requires individual serial verification';end if;
  perform public.nodara_cr_pick(l,q,'SCAN',btrim(p_scan),null);
 end loop;
 prior:=jsonb_build_object('request_id',p_request,'fingerprint',f,'scan',p_scan,'lines',p_lines);
 perform public.nodara_cr_event(r.id,'HANDLING_PICK','Verified handling-unit picks recorded',prior);
 return prior;
end $$;
revoke all on function public.nodara_cr_pick_handling(uuid,uuid,text,jsonb) from public,anon;
grant execute on function public.nodara_cr_pick_handling(uuid,uuid,text,jsonb) to authenticated;
