-- Correct the stale operational_links column and match the existing WR journey type.
create or replace function public.nodara_link_transport_receipt(p_transport_order_id uuid,p_warehouse_receipt_id uuid)
returns uuid language plpgsql security invoker set search_path='' as $$
declare t public.transport_orders%rowtype; w public.warehouse_receipts%rowtype; lid uuid;
begin
 select * into t from public.transport_orders where id=p_transport_order_id;
 select * into w from public.warehouse_receipts where id=p_warehouse_receipt_id;
 if t.id is null or w.id is null or t.organization_id<>w.organization_id or not public.is_org_member(w.organization_id) then
 raise exception 'Transport Order / WR workspace mismatch' using errcode='42501'; end if;
 insert into public.transport_receiving_links(organization_id,transport_order_id,warehouse_receipt_id,expected_quantity,uom,status)
 values(t.organization_id,t.id,w.id,t.pieces,'PCS','RECEIVING')
 on conflict(transport_order_id,warehouse_receipt_id) do update set status='RECEIVING',updated_at=now() returning id into lid;
 insert into public.operational_links(organization_id,source_type,source_id,target_type,target_id,relationship,active,metadata)
 values(t.organization_id,'TRANSPORT_ORDER',t.id,'WR',w.id,'RECEIVES_INTO',true,jsonb_build_object('source','WAREHOUSE_RECEIVING'))
 on conflict(organization_id,source_type,source_id,target_type,target_id,relationship) do update set active=true,updated_at=now();
 return lid;
end $$;
revoke all on function public.nodara_link_transport_receipt(uuid,uuid) from public,anon;
grant execute on function public.nodara_link_transport_receipt(uuid,uuid) to authenticated;
