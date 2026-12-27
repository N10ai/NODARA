-- Finalize the receipt and inbound transport tally together. Never infer pieces from pallets.
create or replace function public.nodara_complete_receiving(p_wr_id uuid,p_transport_quantity numeric default null)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare w public.warehouse_receipts%rowtype; l public.transport_receiving_links%rowtype; count_links integer; cumulative numeric; expected numeric; v_status text;
begin
 select * into w from public.warehouse_receipts where id=p_wr_id for update;
 if w.id is null or not public.is_org_member(w.organization_id) then raise exception 'Receipt access denied' using errcode='42501';end if;
 if w.completed_at is not null then return jsonb_build_object('completed',true,'existing',true);end if;
 if not exists(select 1 from public.jobs where id=w.job_id and organization_id=w.organization_id and customer_id is not null)
 or not exists(select 1 from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)='shipper' and nullif(trim(display_name),'') is not null)
 or not exists(select 1 from public.warehouse_receipt_parties where warehouse_receipt_id=w.id and lower(role)='consignee' and nullif(trim(display_name),'') is not null)
 then raise exception 'Save customer, shipper and consignee before completion';end if;
 if not exists(select 1 from public.cargo_units where job_id=w.job_id and parent_id is null)
 or exists(select 1 from public.cargo_units where job_id=w.job_id and (processing_status is distinct from 'processed' or metadata->>'editor_draft'='true'
 or (parent_id is null and coalesce(current_location_id,warehouse_location_id) is null))) then
 raise exception 'Process all cargo and assign root cargo locations before completion';end if;
 if exists(select 1 from public.warehouse_visits where warehouse_receipt_id=w.id and direction='inbound' and time_in is not null and (time_out is null or operation_completed_at is null)) then
 raise exception 'Finish unloading and release the driver before completion';end if;
 if exists(select 1 from public.operational_flags where warehouse_receipt_id=w.id and active) then raise exception 'Resolve open exceptions before completion';end if;
 if exists(select 1 from public.receiving_controls where warehouse_receipt_id=w.id and not((verified and lower(status) not in ('pending','hold')) or lower(status) in ('complete','cleared','released'))) then
 raise exception 'Resolve receiving compliance controls before completion';end if;
 select count(*) into count_links from public.transport_receiving_links where warehouse_receipt_id=w.id and status<>'CANCELLED';
 if count_links>1 then raise exception 'Multiple transport links require individual reconciliation';end if;
 if count_links=1 then
 select * into l from public.transport_receiving_links where warehouse_receipt_id=w.id and status<>'CANCELLED';
 if p_transport_quantity is null or p_transport_quantity<0 or p_transport_quantity='NaN'::numeric or p_transport_quantity='Infinity'::numeric then raise exception 'Enter confirmed transport quantity in the transport unit';end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(w.organization_id::text||':wr-transport:'||l.transport_order_id::text,0));
 select pieces into expected from public.transport_orders where id=l.transport_order_id and organization_id=w.organization_id;
 select coalesce(sum(received_quantity),0)+p_transport_quantity into cumulative from public.transport_receiving_links where transport_order_id=l.transport_order_id and id<>l.id and status<>'CANCELLED';
 v_status:=case when expected>0 and cumulative<expected then 'PARTIAL' else 'RECEIVED' end;
 update public.transport_receiving_links set received_quantity=p_transport_quantity,status=v_status,updated_at=now() where id=l.id;
 end if;
 update public.warehouse_receipts set status='completed',completed_at=now(),received_at=coalesce(received_at,now()),processing_status='completed' where id=w.id;
 insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id) values(w.organization_id,w.job_id,w.id,'STEP_COMPLETED',jsonb_build_object('step_key','complete','transport_quantity',p_transport_quantity,'transport_state',v_status),auth.uid());
 return jsonb_build_object('completed',true,'transport_state',v_status);
end $$;
revoke all on function public.nodara_complete_receiving(uuid,numeric) from public,anon;
grant execute on function public.nodara_complete_receiving(uuid,numeric) to authenticated;
