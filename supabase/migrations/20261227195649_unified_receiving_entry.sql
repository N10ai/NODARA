-- Single transactional entry point for warehouse receiving; no duplicate open TO receipt.
create or replace function public.nodara_start_receiving(
 p_organization_id uuid, p_request_id uuid,
 p_reference_type text default null, p_reference_value text default null,
 p_transport_order_id uuid default null, p_ftz_admission_id uuid default null,
 p_expected_snapshot jsonb default '{}'::jsonb
) returns jsonb language plpgsql security invoker set search_path='' as $$
declare
 v_user uuid:=auth.uid(); v_job uuid; v_wr uuid; v_wr_no text; v_job_no text;
 v_existing_count integer; v_customer uuid; v_order_no text; v_status text;
begin
 if v_user is null or p_organization_id is null or not public.is_org_member(p_organization_id) then
   raise exception 'Workspace access denied' using errcode='42501';
 end if;
 if p_request_id is null then raise exception 'Request ID required'; end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_organization_id::text||':wr-request:'||p_request_id::text,0));
 select id,receipt_number,job_id into v_wr,v_wr_no,v_job from public.warehouse_receipts
 where organization_id=p_organization_id and expected_snapshot->>'receiving_request_id'=p_request_id::text limit 1;
 if v_wr is not null then return jsonb_build_object('warehouse_receipt_id',v_wr,'receipt_number',v_wr_no,'job_id',v_job,'existing',true); end if;
 if p_transport_order_id is not null then
   perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_organization_id::text||':wr-transport:'||p_transport_order_id::text,0));
   select order_number,customer_id,status::text into v_order_no,v_customer,v_status from public.transport_orders
   where id=p_transport_order_id and organization_id=p_organization_id;
   if not found or upper(coalesce(v_status,''))='CANCELLED' then raise exception 'Transport order is unavailable'; end if;
   select count(*) into v_existing_count from public.warehouse_receipts w
   where w.organization_id=p_organization_id and w.completed_at is null
   and w.status::text not in ('completed','cancelled')
   and ((w.expected_source_type='TRANSPORT_ORDER' and w.expected_source_id=p_transport_order_id)
        or exists(select 1 from public.transport_receiving_links l where l.organization_id=p_organization_id
          and l.transport_order_id=p_transport_order_id and l.warehouse_receipt_id=w.id and l.status='RECEIVING'));
   if v_existing_count>1 then raise exception 'More than one open receipt exists for this transport. Choose the existing WR in the register.'; end if;
   if v_existing_count=1 then
     select w.id,w.receipt_number,w.job_id into v_wr,v_wr_no,v_job from public.warehouse_receipts w
     where w.organization_id=p_organization_id and w.completed_at is null and w.status::text not in ('completed','cancelled')
     and ((w.expected_source_type='TRANSPORT_ORDER' and w.expected_source_id=p_transport_order_id)
          or exists(select 1 from public.transport_receiving_links l where l.organization_id=p_organization_id
            and l.transport_order_id=p_transport_order_id and l.warehouse_receipt_id=w.id and l.status='RECEIVING'));
     if not exists(select 1 from public.transport_receiving_links l where l.transport_order_id=p_transport_order_id and l.warehouse_receipt_id=v_wr and l.status='RECEIVING') then
       perform public.nodara_link_transport_receipt(p_transport_order_id,v_wr);
     end if;
     if p_ftz_admission_id is not null then perform public.nodara_link_ftz_receipt(p_ftz_admission_id,v_wr); end if;
     return jsonb_build_object('warehouse_receipt_id',v_wr,'receipt_number',v_wr_no,'job_id',v_job,'existing',true);
   end if;
 end if;
 v_job_no:='J-'||to_char(clock_timestamp(),'YYMMDD-HH24MISS')||'-'||substr(replace(gen_random_uuid()::text,'-',''),1,4);
 insert into public.jobs(organization_id,job_number,customer_id,description,created_by,status,reference)
 values(p_organization_id,v_job_no,v_customer,'Warehouse arrival',v_user,'open',nullif(trim(coalesce(v_order_no,p_reference_value)),'')) returning id into v_job;
 insert into public.warehouse_receipts(organization_id,job_id,receipt_number,status,started_at,completed_at,received_by,identification_status,processing_status,expected_source_type,expected_source_id,expected_snapshot)
 values(p_organization_id,v_job,'','receiving',null,null,v_user,'unidentified','pending',case when p_transport_order_id is not null then 'TRANSPORT_ORDER' end,p_transport_order_id,
 coalesce(p_expected_snapshot,'{}'::jsonb)||jsonb_build_object('receiving_request_id',p_request_id))
 returning id,receipt_number into v_wr,v_wr_no;
 if nullif(trim(coalesce(v_order_no,p_reference_value)),'') is not null then
 insert into public.shipment_references(organization_id,warehouse_receipt_id,reference_type,reference_value,is_primary,source)
 values(p_organization_id,v_wr,case when p_transport_order_id is not null then 'TRANSPORT_ORDER' else coalesce(nullif(trim(p_reference_type),''),'REFERENCE') end,trim(coalesce(v_order_no,p_reference_value)),true,'arrival');
 end if;
 if p_transport_order_id is not null then perform public.nodara_link_transport_receipt(p_transport_order_id,v_wr); end if;
 if p_ftz_admission_id is not null then perform public.nodara_link_ftz_receipt(p_ftz_admission_id,v_wr); end if;
 return jsonb_build_object('warehouse_receipt_id',v_wr,'receipt_number',v_wr_no,'job_id',v_job,'existing',false);
end $$;
revoke all on function public.nodara_start_receiving(uuid,uuid,text,text,uuid,uuid,jsonb) from public,anon;
grant execute on function public.nodara_start_receiving(uuid,uuid,text,text,uuid,uuid,jsonb) to authenticated;
