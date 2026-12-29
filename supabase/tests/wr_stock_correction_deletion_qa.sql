
begin;
do $qa$
declare o uuid;a uuid;cust uuid;loc uuid:=gen_random_uuid();j uuid:=gen_random_uuid();w uuid:=gen_random_uuid();p uuid:=gen_random_uuid();c uuid:=gen_random_uuid();c2 uuid:=gen_random_uuid();j2 uuid:=gen_random_uuid();w2 uuid:=gen_random_uuid();c3 uuid:=gen_random_uuid();bond uuid:=gen_random_uuid();prod uuid:=gen_random_uuid();cr uuid; doc uuid:=gen_random_uuid(); k text:='QA-WH-'||substr(gen_random_uuid()::text,1,8);res jsonb;plan jsonb;blocked boolean;
begin
 select m.organization_id,m.user_id,e.id into o,a,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id order by m.created_at limit 1;
 perform set_config('request.jwt.claim.sub',a::text,true);execute 'set local role authenticated';
 insert into public.warehouse_locations(id,organization_id,code,type,active,picking_enabled) values(loc,o,k,'BIN',true,true);
 insert into public.inventory_items(id,organization_id,owner_entity_id,part_number,base_uom) values(prod,o,cust,k,'EA');
 insert into public.jobs(id,organization_id,job_number,customer_id) values(j,o,k,cust),(j2,o,k||'-2',cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number,received_at,status) values(w,o,j,k,now(),'receiving'),(w2,o,j2,k||'-2',now(),'receiving');
 insert into public.cargo_units(id,organization_id,job_id,package_type,quantity,uom,status,processing_status,metadata) values(p,o,j,'PALLET',1,'PLT','received','processed','{"inventory_control_level":"PACKAGING"}');
 insert into public.cargo_units(id,organization_id,job_id,parent_id,inventory_item_id,package_type,quantity,uom,status,processing_status,metadata) values(c,o,j,p,prod,'PIECE',25,'EA','received','processed','{"inventory_control_level":"INVENTORY"}'),(c2,o,j,p,prod,'PIECE',25,'EA','received','processed','{"inventory_control_level":"INVENTORY"}');
 insert into public.cargo_units(id,organization_id,job_id,inventory_item_id,package_type,quantity,uom,status,processing_status,metadata,warehouse_location_id) values(c3,o,j2,prod,'PIECE',60,'EA','received','processed','{"inventory_control_level":"INVENTORY"}',null);
 insert into public.cargo_units(id,organization_id,job_id,package_type,quantity,uom,status,processing_status,metadata,warehouse_location_id) values(bond,o,j2,'BOX',1,'BOX','received','processed','{"inventory_control_level":"INVENTORY","wr_details":{"regulatory":{"regime":"BONDED","bond_entry":"QA"}}}',loc);

 perform public.move_cargo_location_atomic(c,loc,'PUTAWAY','WAREHOUSE_RECEIPT',w,null);
 perform public.move_cargo_location_atomic(c3,loc,'PUTAWAY','WAREHOUSE_RECEIPT',w2,null);
 if (select quantity_base from public.inventory_balances where inventory_item_id=prod and warehouse_location_id=loc)<>110 then raise exception 'Fixture stock not posted';end if;
 plan:=public.nodara_wr_delete_with_correction_checked(w);
 if not (plan->>'stock_correction_required')::boolean or jsonb_array_length(plan->'blockers')>0 then raise exception 'Correction plan failed %',plan;end if;
 blocked:=false;begin perform public.nodara_wr_delete_with_correction_checked(w,plan->>'receipt_number',plan,'QA no stock consent',false);exception when others then blocked:=true;end;if not blocked then raise exception 'Correction accepted without confirmation';end if;
 res:=public.nodara_wr_delete_with_correction_checked(w,plan->>'receipt_number',plan,'QA entered in error',true);
 if not (res->>'deleted')::boolean or exists(select 1 from public.warehouse_receipts where id=w) or exists(select 1 from public.cargo_units where job_id=j) then raise exception 'WR correction deletion failed';end if;
 if (select quantity_base from public.inventory_balances where inventory_item_id=prod and warehouse_location_id=loc)<>60 or not exists(select 1 from public.cargo_units where id=c3 and quantity=60) then raise exception 'WR reversal altered unrelated stock';end if;
 if not exists(select 1 from public.wr_deletion_history where warehouse_receipt_id=w and impact->>'stock_confirmed'='true' and jsonb_array_length(impact#>'{snapshot,adjustments}')=2) then raise exception 'WR correction audit missing';end if;
 plan:=public.nodara_wr_delete_with_correction_checked(w2);
 if jsonb_array_length(plan->'blockers')=0 then raise exception 'Bonded receipt deletion not blocked';end if;
end $qa$;
rollback;
select 'PASS: exact receipt reversal, shared SKU balance preservation, missing consent, and bonded block' result;

