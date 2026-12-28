-- Explicit receiving/release events; no historical balance is rewritten.
create unique index if not exists cargo_inventory_received_once_idx on public.cargo_events(organization_id,cargo_object_id,transaction_id) where event_type='INVENTORY_RECEIVED';

create or replace function public.nodara_post_receipt_stock(p_wr_id uuid)
returns integer language plpgsql security invoker set search_path='' as $$
declare w public.warehouse_receipts%rowtype;c record;n integer:=0;posted uuid;
begin
 select * into w from public.warehouse_receipts where id=p_wr_id for update;
 if w.id is null or auth.uid() is null or not public.is_org_member(w.organization_id) then raise exception 'Receipt access denied' using errcode='42501';end if;
 if w.completed_at is distinct from now() or w.status::text<>'completed' then raise exception 'Post inventory only during receipt completion';end if;
 for c in select cu.id,cu.inventory_item_id,cu.quantity,cu.uom,cu.lot_number,cu.warehouse_location_id,cu.status::text status,cu.metadata,i.base_uom,i.owner_entity_id,i.entity_id,j.customer_id
  from public.cargo_units cu join public.jobs j on j.id=cu.job_id and j.organization_id=cu.organization_id
  left join public.inventory_items i on i.id=cu.inventory_item_id and i.organization_id=cu.organization_id
  where cu.organization_id=w.organization_id and cu.job_id=w.job_id and cu.metadata->>'inventory_control_level'='INVENTORY'
  and cu.processing_status='processed' and cu.quantity>0 and coalesce(cu.metadata->>'editor_draft','false')<>'true'
  order by cu.id
 loop
  if c.quantity::text in ('NaN','Infinity','-Infinity') then raise exception 'Inventory quantity must be finite';end if;
  if c.inventory_item_id is not null and (c.base_uom is null or upper(trim(c.base_uom))<>upper(trim(c.uom)) or (coalesce(c.owner_entity_id,c.entity_id) is not null and coalesce(c.owner_entity_id,c.entity_id) is distinct from c.customer_id)) then raise exception 'Inventory master or unit does not match this receipt';end if;
  if exists(select 1 from public.nodara_inventory_positions(w.organization_id,c.customer_id,null,null,c.id) p where p.stock_role='INVENTORY' and p.stock_state='REVIEW' and p.review_reason in ('Invalid containment chain','Overlapping stock-control levels')) then raise exception 'Correct overlapping or invalid inventory-control levels before receipt completion';end if;
  posted:=null;
  insert into public.cargo_events(organization_id,cargo_object_id,event_type,transaction_type,transaction_id,quantity,performed_by,notes,metadata)
  values(w.organization_id,c.id,'INVENTORY_RECEIVED','WAREHOUSE_RECEIPT',w.id,c.quantity,auth.uid(),w.receipt_number,jsonb_build_object('uom',c.uom,'quantity_before',0,'quantity_after',c.quantity,'location_id',c.warehouse_location_id))
  on conflict (organization_id,cargo_object_id,transaction_id) where event_type='INVENTORY_RECEIVED' do nothing returning id into posted;
  if posted is not null then
   if c.inventory_item_id is not null then
    insert into public.inventory_balances(organization_id,inventory_item_id,warehouse_location_id,lot_number,quantity_base,quantity_reserved)
    values(w.organization_id,c.inventory_item_id,c.warehouse_location_id,c.lot_number,c.quantity,0)
    on conflict(organization_id,inventory_item_id,warehouse_location_id,lot_number) do update set quantity_base=public.inventory_balances.quantity_base+excluded.quantity_base,updated_at=now();
   end if;
   n:=n+1;
  end if;
 end loop;
 return n;
end $$;
revoke all on function public.nodara_post_receipt_stock(uuid) from public,anon;
grant execute on function public.nodara_post_receipt_stock(uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.nodara_complete_receiving(p_wr_id uuid, p_transport_quantity numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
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
 if exists(select 1 from public.warehouse_visits where warehouse_receipt_id=w.id and direction='inbound' and time_in is not null and driver_id_verified is distinct from true) then
 raise exception 'Verify the checked-in driver ID before completion';end if;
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
 perform public.nodara_post_receipt_stock(w.id);
 insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id) values(w.organization_id,w.job_id,w.id,'STEP_COMPLETED',jsonb_build_object('step_key','complete','transport_quantity',p_transport_quantity,'transport_state',v_status),auth.uid());
 return jsonb_build_object('completed',true,'transport_state',v_status);
end $function$;


