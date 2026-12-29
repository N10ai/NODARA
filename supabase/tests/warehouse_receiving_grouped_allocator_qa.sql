begin;
do $qa$
declare o uuid;a uuid;cust uuid;loc uuid:=gen_random_uuid();j uuid:=gen_random_uuid();w uuid:=gen_random_uuid();p uuid:=gen_random_uuid();c uuid:=gen_random_uuid();c2 uuid:=gen_random_uuid();j2 uuid:=gen_random_uuid();w2 uuid:=gen_random_uuid();c3 uuid:=gen_random_uuid();bond uuid:=gen_random_uuid();prod uuid:=gen_random_uuid();cr uuid; doc uuid:=gen_random_uuid(); k text:='QA-WH-'||substr(gen_random_uuid()::text,1,8);res jsonb;blocked boolean;
begin
 select m.organization_id,m.user_id,e.id into o,a,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id order by m.created_at limit 1;
 perform set_config('request.jwt.claim.sub',a::text,true);execute 'set local role authenticated';
 insert into public.warehouse_locations(id,organization_id,code,type,active,picking_enabled) values(loc,o,k,'BIN',true,true);
 insert into public.inventory_items(id,organization_id,owner_entity_id,part_number,base_uom) values(prod,o,cust,k,'EA');
 insert into public.jobs(id,organization_id,job_number,customer_id) values(j,o,k,cust),(j2,o,k||'-2',cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number,received_at,status) values(w,o,j,k,now(),'receiving'),(w2,o,j2,k||'-2',now(),'receiving');
 insert into public.cargo_units(id,organization_id,job_id,package_type,quantity,uom,status,processing_status,metadata) values(p,o,j,'PALLET',1,'PLT','received','processed','{"inventory_control_level":"PACKAGING"}');
 insert into public.cargo_units(id,organization_id,job_id,parent_id,inventory_item_id,package_type,quantity,uom,status,processing_status,metadata) values(c,o,j,p,prod,'PIECE',25,'EA','received','processed','{"inventory_control_level":"INVENTORY"}'),(c2,o,j,p,prod,'PIECE',25,'EA','received','processed','{"inventory_control_level":"INVENTORY"}');
 insert into public.cargo_units(id,organization_id,job_id,inventory_item_id,package_type,quantity,uom,status,processing_status,metadata,warehouse_location_id) values(c3,o,j2,prod,'PIECE',60,'EA','received','processed','{"inventory_control_level":"INVENTORY"}',loc);
 insert into public.cargo_units(id,organization_id,job_id,package_type,quantity,uom,status,processing_status,metadata,warehouse_location_id) values(bond,o,j2,'BOX',1,'BOX','received','processed','{"inventory_control_level":"INVENTORY","wr_details":{"regulatory":{"regime":"BONDED","bond_entry":"QA"}}}',loc);
 cr:=public.nodara_cr_create_draft(o,gen_random_uuid(),cust,k);
 perform public.move_cargo_location_atomic(c,loc,'PUTAWAY','WAREHOUSE_RECEIPT',w,null);
 if (select count(*) from public.cr_express_receipts where cargo_unit_id in(c,c2) and release_id is null)<>2 then raise exception 'Putaway did not post physical stock';end if;
 if (select quantity_base from public.inventory_balances where inventory_item_id=prod and warehouse_location_id=loc)<>50 or (select status::text from public.warehouse_receipts where id=w)<>'receiving' then raise exception 'Inventory or receipt state incorrect';end if;
 res:=public.nodara_cr_allocator_browser(p_id=>cr,p_customer=>cust,p_wr=>k,p_limit=>1);
 if jsonb_array_length(res->'groups')<>1 or jsonb_array_length(res->'rows')<>0 or (res->>'total')::int<>2 then raise exception 'Group pagination wrong: %',res;end if;
 res:=public.nodara_cr_allocator_browser(p_id=>cr,p_customer=>cust,p_wr=>k,p_group=>w::text,p_limit=>1);
 if jsonb_array_length(res->'rows')<>1 or (res->>'total')::int<>2 then raise exception 'Expanded WR paging wrong: %',res;end if;
 res:=public.nodara_cr_allocator_browser(p_id=>cr,p_customer=>cust,p_wr=>k,p_group=>w2::text,p_part=>k,p_limit=>10);
 if (res->'rows'->0->>'allocatable')::numeric<>60 or (res->'rows'->0->>'located_ready')::boolean is distinct from true then raise exception 'Existing located open stock not reservable: %',res;end if;
 perform public.nodara_cr_allocate_batch(cr,jsonb_build_array(jsonb_build_object('cargo_unit_id',c3,'quantity',12,'uom','EA'),jsonb_build_object('cargo_unit_id',c,'quantity',10,'uom','EA')));
 if (select quantity_base from public.inventory_balances where inventory_item_id=prod and warehouse_location_id=loc)<>110 then raise exception 'Legacy located stock not posted once';end if;
 if (select available from public.nodara_inventory_positions(o,cust,null,null,c3))<>48 then raise exception 'Partial availability incorrect';end if;
 blocked:=false;begin perform public.nodara_cr_allocate_batch(cr,jsonb_build_array(jsonb_build_object('cargo_unit_id',bond,'quantity',1,'uom','BOX')));exception when others then blocked:=true;end;if not blocked then raise exception 'Bonded bypass accepted';end if;
 -- A cargo photo is stored at both item and receipt level, including a stable item snapshot.
 insert into public.documents(id,organization_id,cargo_unit_id,warehouse_receipt_id,document_type,category,storage_path,file_name) values(doc,o,c,w,'PHOTO','PHOTO',o::text||'/qa/test.jpg','test.jpg');
 if not exists(select 1 from public.documents where id=doc and cargo_unit_id=c and warehouse_receipt_id=w and metadata#>>'{evidence_snapshot,cargo_unit_id}'=c::text) then raise exception 'Cargo photo not linked';end if;
 update public.warehouse_receipts set status='completed',completed_at=now() where id=w;perform public.nodara_post_receipt_stock(w);
 if (select quantity_base from public.inventory_balances where inventory_item_id=prod and warehouse_location_id=loc)<>110 then raise exception 'Completion posted stock twice';end if;
end $qa$;
rollback;
select 'PASS: receipt-group pagination; lazy partial allocation; physical putaway posting; regulatory guard; photo item linkage; idempotent receipt completion' result;
