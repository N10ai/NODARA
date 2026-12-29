begin;
do $qa$
declare o uuid;a uuid;cust uuid;loc uuid:=gen_random_uuid();loc2 uuid:=gen_random_uuid();j uuid:=gen_random_uuid();w uuid:=gen_random_uuid();p uuid:=gen_random_uuid();b uuid:=gen_random_uuid();c uuid:=gen_random_uuid();prod uuid:=gen_random_uuid();bad uuid; k text:='QA-HU-'||substr(gen_random_uuid()::text,1,8);blocked boolean;
begin
 select m.organization_id,m.user_id,e.id into o,a,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id order by m.created_at limit 1;
 perform set_config('request.jwt.claim.sub',a::text,true);execute 'set local role authenticated';
 insert into public.warehouse_locations(id,organization_id,code,type,active,picking_enabled) values(loc,o,k,'BIN',true,true),(loc2,o,k||'-2','BIN',true,true);
 insert into public.inventory_items(id,organization_id,owner_entity_id,part_number,base_uom) values(prod,o,cust,k,'EA');
 insert into public.jobs(id,organization_id,job_number,customer_id) values(j,o,k,cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number,received_at,status) values(w,o,j,k,now(),'receiving');
 insert into public.cargo_units(id,organization_id,job_id,package_type,quantity,uom,status,processing_status,metadata) values(p,o,j,'PALLET',1,'PLT','received','processed','{"inventory_control_level":"PACKAGING"}');
 insert into public.cargo_units(id,organization_id,job_id,parent_id,package_type,quantity,uom,status,processing_status,metadata) values(b,o,j,p,'BOX',10,'BOX','received','processed','{"inventory_control_level":"PACKAGING"}');
 insert into public.cargo_units(id,organization_id,job_id,parent_id,inventory_item_id,package_type,quantity,uom,status,processing_status,metadata) values(c,o,j,b,prod,'PIECE',250,'EA','received','processed','{}');
 if (select metadata->>'inventory_control_level' from public.cargo_units where id=c)<>'INVENTORY' then raise exception 'Saved master did not select inventory role';end if;
 perform public.move_cargo_location_atomic(c,loc,'PUTAWAY','WAREHOUSE_RECEIPT',w,null);
 if (select count(*) from public.cargo_units where id in(p,b,c) and warehouse_location_id=loc)<>3 then raise exception 'Nested putaway did not move the whole tree';end if;
 if (select location_id from public.nodara_inventory_positions(o,cust,null,null,c)) is distinct from loc then raise exception 'Inventory read did not inherit root';end if;
 blocked:=false;begin update public.cargo_units set warehouse_location_id=loc2 where id=c;exception when others then blocked:=true;end;if not blocked then raise exception 'Child independently moved';end if;
 blocked:=false;begin update public.cargo_units set warehouse_location_id=loc2 where id=p;exception when others then blocked:=true;end;if not blocked then raise exception 'Root directly moved without descendants';end if;
 blocked:=false;begin update public.cargo_units set metadata='{"inventory_control_level":"INVENTORY"}' where id=b;exception when others then blocked:=true;end;if not blocked then raise exception 'Double-counted packaging accepted';end if;
 blocked:=false;begin update public.cargo_units set metadata='{"inventory_control_level":"PACKAGING"}' where id=c;exception when others then blocked:=true;end;if not blocked then raise exception 'Master-linked packaging accepted';end if;
 blocked:=false;begin update public.cargo_units set uom='BOX' where id=c;exception when others then blocked:=true;end;if not blocked then raise exception 'Mismatched master UOM accepted';end if;
 blocked:=false;begin update public.inventory_items set base_uom='BOX' where id=prod;exception when others then blocked:=true;end;if not blocked then raise exception 'Used master base unit changed';end if;
 blocked:=false;begin update public.cargo_units set parent_id=c where id=p;exception when others then blocked:=true;end;if not blocked then raise exception 'Containment cycle accepted';end if;
 -- New receipt posts the inherited location, even for a newly created child with a NULL raw key.
 bad:=gen_random_uuid();
 insert into public.cargo_units(id,organization_id,job_id,parent_id,inventory_item_id,package_type,quantity,uom,status,processing_status,metadata) values(bad,o,j,b,prod,'PIECE',25,'EA','received','processed','{"inventory_control_level":"INVENTORY"}');
 update public.warehouse_receipts set status='completed',completed_at=now() where id=w;
 perform public.nodara_post_receipt_stock(w);
 if (select quantity_base from public.inventory_balances where inventory_item_id=prod and warehouse_location_id=loc)<>275 then raise exception 'Receipt stock not posted at inherited location';end if;
 perform public.inventory_move(c,loc2,'QA',null);
 if (select count(*) from public.cargo_units where id in(p,b,c,bad) and warehouse_location_id=loc2)<>4 then raise exception 'Posted cargo did not move with its parent';end if;
 if (select quantity_base from public.inventory_balances where inventory_item_id=prod and warehouse_location_id=loc2)<>275 or exists(select 1 from public.inventory_balances where inventory_item_id=prod and warehouse_location_id=loc and quantity_base>0) then raise exception 'Stock balances not conserved';end if;
end $qa$;
rollback;
select 'PASS: nested putaway, inherited read, role/master/owner constraints, cycle protection, posting and posted root movement' result;
