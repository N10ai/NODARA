create or replace function public.nodara_to_delete_drafts(p_org uuid,p_ids uuid[],p_confirmation text) returns integer language plpgsql security invoker set search_path='' as $$
declare t public.transport_orders; n integer:=0;
begin
 if auth.uid() is null or not public.is_org_member(p_org) then raise exception 'Workspace access denied';end if;
 if coalesce(cardinality(p_ids),0)=0 or cardinality(p_ids)>100 or p_confirmation is distinct from 'DELETE '||cardinality(p_ids)::text then raise exception 'Enter the exact deletion confirmation';end if;
 for t in select * from public.transport_orders where organization_id=p_org and id=any(p_ids) order by id for update loop
  n:=n+1;
  if upper(t.status) not in ('DRAFT','REQUESTED','CANCELLED') or t.actual_pickup_at is not null or t.actual_delivery_at is not null then raise exception '% has execution history; retain the record',t.order_number;end if;
  if exists(select 1 from public.transport_receiving_links where organization_id=p_org and transport_order_id=t.id)
  or exists(select 1 from public.operational_links where organization_id=p_org and ((source_type='TRANSPORT_ORDER' and source_id=t.id) or (target_type='TRANSPORT_ORDER' and target_id=t.id)))
  or exists(select 1 from public.cargo_assignments where organization_id=p_org and transaction_type='TRANSPORT_ORDER' and transaction_id=t.id)
  or exists(select 1 from public.evidence_coverage where organization_id=p_org and target_type='TRANSPORT_ORDER' and target_id=t.id)
  or exists(select 1 from public.document_links where organization_id=p_org and ((context_type='TRANSPORT_ORDER' and context_id=t.id) or transaction_id=t.id))
  or exists(select 1 from public.operation_reports where organization_id=p_org and context_type='TRANSPORT_ORDER' and context_id=t.id)
  or exists(select 1 from public.service_requests where organization_id=p_org and target_type='TRANSPORT_ORDER' and target_id=t.id)
  or exists(select 1 from public.vendor_qualification_overrides where organization_id=p_org and context_type='TRANSPORT_ORDER' and context_id=t.id)
  then raise exception '% has linked cargo, documents or operations. Retain it or cancel it without erasing history.',t.order_number;end if;
 end loop;
 if n<>cardinality(p_ids) then raise exception 'Some selected orders are unavailable';end if;
 delete from public.transport_order_cargo where organization_id=p_org and transport_order_id=any(p_ids);
 delete from public.transport_order_references where organization_id=p_org and transport_order_id=any(p_ids);
 delete from public.transport_orders where organization_id=p_org and id=any(p_ids);
 get diagnostics n=row_count;return n;
end $$;
revoke all on function public.nodara_to_delete_drafts(uuid,uuid[],text) from public,anon;
grant execute on function public.nodara_to_delete_drafts(uuid,uuid[],text) to authenticated;do $$ declare o uuid;u uuid;i uuid:=gen_random_uuid();j uuid:=gen_random_uuid();failed boolean; n integer;begin select organization_id,user_id into o,u from public.organization_members where role::text in ('owner','admin') limit 1; if o is null then raise exception 'No test member';end if;begin perform set_config('request.jwt.claim.sub',u::text,true);execute 'set local role authenticated';perform public.nodara_to_save(o,i,null,'{"order_type":"PICKUP"}','[{"quantity":2}]','[{"reference_type":"PO","reference_value":"test"}]');perform public.nodara_to_save(o,j,null,'{"order_type":"PICKUP"}','[]','[]');perform public.nodara_to_transition(o,j,'PICKED_UP',true);failed:=false;begin perform public.nodara_to_delete_drafts(o,array[i,j],'DELETE 2');exception when others then failed:=true;end;if not failed or not exists(select 1 from public.transport_orders where id=i) then raise exception 'Unsafe deletion';end if;n:=public.nodara_to_delete_drafts(o,array[i],'DELETE 1');if n<>1 then raise exception 'Draft deletion returned %',n;end if;if exists(select 1 from public.transport_order_cargo where transport_order_id=i) or exists(select 1 from public.transport_orders where id=i) then raise exception 'Draft cleanup failed';end if;raise exception using errcode='PZ001';exception when sqlstate 'PZ001' then null;end;end $$;