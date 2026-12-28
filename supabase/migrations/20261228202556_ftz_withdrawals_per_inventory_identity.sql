-- Capture exact outbound authorization lines, then deplete the same posted identity.
create or replace function public.nodara_authorize_ftz_cargo_release(p_release_id uuid,p_disposition_type text,p_reference_number text,p_destination text default null,p_notes text default null)
returns uuid language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases%rowtype;v_id uuid;v_num text;n int;x record;
begin
 select * into r from public.cargo_releases where id=p_release_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Cargo Release access denied';end if;
 if upper(r.status) in ('RELEASED','COMPLETED','CLOSED','CANCELLED','CANCELED','VOID') then raise exception 'Closed releases cannot be authorized again';end if;
 if upper(coalesce(p_disposition_type,'')) not in ('CONSUMPTION_ENTRY','TRANSFER','EXPORT') then raise exception 'Use a dedicated authorized workflow for destruction or other disposition';end if;
 if nullif(btrim(p_reference_number),'') is null then raise exception 'Verified regulatory authorization reference is required';end if;
 if upper(p_disposition_type) in ('TRANSFER','EXPORT') and nullif(btrim(p_destination),'') is null then raise exception 'Enter the authorized destination';end if;
 select count(*) into n from public.cargo_release_lines l join public.cargo_units c on c.id=l.cargo_unit_id join public.ftz_inventory_identity_cargo ic on ic.cargo_object_id=c.cargo_object_id where l.cargo_release_id=r.id and l.organization_id=r.organization_id;
 if n=0 then raise exception 'No posted FTZ cargo is allocated to this release';end if;
 if exists(select 1 from public.cargo_release_lines l join public.cargo_units c on c.id=l.cargo_unit_id join lateral public.nodara_inventory_positions(r.organization_id,null,null,null,c.id) p on true where l.cargo_release_id=r.id and p.regulatory_state<>'GENERAL' and (p.regulatory_state<>'FTZ_POSTED' or p.stock_state<>'REGULATORY' or upper(trim(coalesce(l.uom,c.uom)))<>upper(trim(c.uom)) or l.requested_quantity<=0)) then raise exception 'Regulatory cargo is not eligible for this authorization';end if;
 if upper(p_disposition_type)='CONSUMPTION_ENTRY' and exists(select 1 from public.cargo_release_lines l join public.cargo_units c on c.id=l.cargo_unit_id join public.ftz_inventory_identity_cargo ic on ic.cargo_object_id=c.cargo_object_id join public.ftz_inventory_identities i on i.id=ic.inventory_identity_id join public.ftz_admissions a on a.id=i.admission_id where l.cargo_release_id=r.id and a.requested_ftz_status='ZR') then raise exception 'Zone-restricted merchandise requires its applicable authorized disposition; ordinary consumption is blocked';end if;
 -- One disposition record per regulatory identity, tied to the same outbound CR/reference.
 update public.ftz_dispositions d set status='CANCELLED',updated_at=now()
 where d.cargo_release_id=r.id and d.organization_id=r.organization_id and d.status='AUTHORIZED' and not exists(
  select 1 from public.cargo_release_lines l join public.cargo_units c on c.id=l.cargo_unit_id join public.ftz_inventory_identity_cargo ic on ic.cargo_object_id=c.cargo_object_id where l.cargo_release_id=r.id and ic.inventory_identity_id=d.inventory_identity_id
 );
 for x in select distinct i.id identity_id,i.admission_id from public.cargo_release_lines l join public.cargo_units c on c.id=l.cargo_unit_id join public.ftz_inventory_identity_cargo ic on ic.cargo_object_id=c.cargo_object_id and ic.organization_id=r.organization_id join public.ftz_inventory_identities i on i.id=ic.inventory_identity_id where l.cargo_release_id=r.id order by i.id loop
  select id into v_id from public.ftz_dispositions where cargo_release_id=r.id and organization_id=r.organization_id and inventory_identity_id=x.identity_id and status not in ('VOID','CANCELLED') order by created_at desc limit 1 for update;
  if v_id is null then
   v_num:='FTZ-'||to_char(now(),'YYMMDD-HH24MISS')||'-'||upper(substr(gen_random_uuid()::text,1,6));
   insert into public.ftz_dispositions(organization_id,cargo_release_id,inventory_identity_id,admission_id,disposition_number,disposition_type,status,destination,reference_number,notes,created_by)
   values(r.organization_id,r.id,x.identity_id,x.admission_id,v_num,upper(p_disposition_type),'AUTHORIZED',nullif(btrim(p_destination),''),btrim(p_reference_number),p_notes,auth.uid()) returning id into v_id;
  else
   if exists(select 1 from public.ftz_dispositions where id=v_id and (status='POSTED' or posted_at is not null)) then raise exception 'Posted FTZ disposition cannot be changed';end if;
   update public.ftz_dispositions set disposition_type=upper(p_disposition_type),status='AUTHORIZED',destination=nullif(btrim(p_destination),''),reference_number=btrim(p_reference_number),notes=p_notes,updated_at=now() where id=v_id;
   delete from public.ftz_disposition_lines where disposition_id=v_id and organization_id=r.organization_id;
  end if;
  insert into public.ftz_disposition_lines(organization_id,disposition_id,cargo_release_line_id,cargo_object_id,quantity,uom,created_by)
  select r.organization_id,v_id,l.id,c.cargo_object_id,l.requested_quantity,upper(trim(coalesce(l.uom,c.uom))),auth.uid()
  from public.cargo_release_lines l join public.cargo_units c on c.id=l.cargo_unit_id and c.organization_id=r.organization_id
  where l.cargo_release_id=r.id and exists(select 1 from public.ftz_inventory_identity_cargo ic where ic.organization_id=r.organization_id and ic.cargo_object_id=c.cargo_object_id and ic.inventory_identity_id=x.identity_id);
  perform public.nodara_ftz_record_event(x.admission_id,'WITHDRAWAL_AUTHORIZATION_RECORDED','Withdrawal authorization recorded',p_reference_number,'CARGO_RELEASE',r.id,jsonb_build_object('disposition_id',v_id,'type',p_disposition_type,'destination',p_destination,'approved_lines',(select jsonb_agg(jsonb_build_object('cargo_object_id',dl.cargo_object_id,'quantity',dl.quantity,'uom',dl.uom)) from public.ftz_disposition_lines dl where dl.disposition_id=v_id)));
 end loop;
 return v_id;
end $$;
revoke all on function public.nodara_authorize_ftz_cargo_release(uuid,text,text,text,text) from public,anon;
grant execute on function public.nodara_authorize_ftz_cargo_release(uuid,text,text,text,text) to authenticated;

create unique index if not exists nodara_ftz_unique_withdrawal_post on public.ftz_inventory_ledger(inventory_identity_id,cargo_object_id,reference_id,uom) where event_type='WITHDRAWAL_POST';
create or replace function public.nodara_post_ftz_cargo_release(p_release_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases%rowtype;d public.ftz_dispositions%rowtype;x record;v_count int:=0;b numeric;snap jsonb;
begin
 select * into r from public.cargo_releases where id=p_release_id and status='RELEASED' for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Released Cargo Release access denied';end if;
 if not exists(select 1 from public.ftz_dispositions where cargo_release_id=r.id and organization_id=r.organization_id and status='AUTHORIZED') then
  if exists(select 1 from public.ftz_dispositions where cargo_release_id=r.id and organization_id=r.organization_id and status='POSTED') then return jsonb_build_object('release_id',r.id,'posted_lines',(select count(*) from public.ftz_inventory_ledger where reference_id=r.id and event_type='WITHDRAWAL_POST'),'status','POSTED','existing',true);end if;
  raise exception 'Verified FTZ withdrawal authorization required';
 end if;
 perform 1 from public.ftz_dispositions where cargo_release_id=r.id and organization_id=r.organization_id and status='AUTHORIZED' order by id for update;
 -- Every exact cargo/UOM quantity must still equal the authorized snapshot.
 if exists(
  with cl as (select l.id,c.cargo_object_id,l.requested_quantity qty,upper(trim(coalesce(l.uom,c.uom))) uom from public.cargo_release_lines l join public.cargo_units c on c.id=l.cargo_unit_id and c.organization_id=r.organization_id where l.cargo_release_id=r.id and exists(select 1 from public.ftz_inventory_identity_cargo ic where ic.cargo_object_id=c.cargo_object_id and ic.organization_id=r.organization_id)),
  dl as (select cargo_release_line_id,cargo_object_id,sum(quantity) qty,upper(trim(uom)) uom from public.ftz_disposition_lines where disposition_id in (select id from public.ftz_dispositions where cargo_release_id=r.id and organization_id=r.organization_id and status='AUTHORIZED') and organization_id=r.organization_id group by cargo_release_line_id,cargo_object_id,upper(trim(uom)))
  select 1 from cl full join dl on dl.cargo_release_line_id=cl.id and dl.cargo_object_id=cl.cargo_object_id and dl.uom=cl.uom where cl.id is null or dl.cargo_release_line_id is null or cl.qty<>dl.qty
 ) then raise exception 'Release lines changed after authorization; return to FTZ authorization before physical release';end if;
 for x in select c.id cargo_id,c.cargo_object_id,c.quantity physical_remaining,ic.inventory_identity_id,i.admission_id,i.identity_number,upper(trim(coalesce(l.uom,c.uom))) uom,sum(l.requested_quantity) qty,jsonb_agg(l.id order by l.id) line_ids
 from public.cargo_release_lines l join public.cargo_units c on c.id=l.cargo_unit_id and c.organization_id=r.organization_id join public.ftz_inventory_identity_cargo ic on ic.cargo_object_id=c.cargo_object_id and ic.organization_id=r.organization_id join public.ftz_inventory_identities i on i.id=ic.inventory_identity_id and i.organization_id=r.organization_id
 where l.cargo_release_id=r.id group by c.id,c.cargo_object_id,c.quantity,ic.inventory_identity_id,i.admission_id,i.identity_number,upper(trim(coalesce(l.uom,c.uom))) order by ic.inventory_identity_id,c.cargo_object_id loop
  select * into d from public.ftz_dispositions where cargo_release_id=r.id and organization_id=r.organization_id and status='AUTHORIZED' and inventory_identity_id=x.inventory_identity_id;
  if not found then raise exception 'Missing authorization for regulatory identity %',x.identity_number;end if;
  perform 1 from public.ftz_inventory_identities where id=x.inventory_identity_id for update;
  select coalesce(sum(quantity_delta),0) into b from public.ftz_inventory_ledger where organization_id=r.organization_id and inventory_identity_id=x.inventory_identity_id and cargo_object_id=x.cargo_object_id and upper(trim(uom))=x.uom;
  if b<x.qty or x.qty<=0 or b-x.qty is distinct from x.physical_remaining then raise exception 'FTZ ledger and physical withdrawal do not reconcile for identity %',x.identity_number;end if;
  select metadata->'control' into snap from public.ftz_inventory_ledger where admission_id=x.admission_id and inventory_identity_id=x.inventory_identity_id and cargo_object_id=x.cargo_object_id and event_type='ADMISSION_POST' order by occurred_at,id limit 1;
  if snap is null then raise exception 'Original admission classification snapshot needs review';end if;
  insert into public.ftz_inventory_ledger(organization_id,inventory_identity_id,admission_id,cargo_object_id,event_type,quantity_delta,uom,reference_type,reference_id,reference_number,reason,metadata,occurred_at,created_by)
  values(r.organization_id,x.inventory_identity_id,x.admission_id,x.cargo_object_id,'WITHDRAWAL_POST',-x.qty,x.uom,'CARGO_RELEASE',r.id,r.release_number,d.disposition_type||' · '||d.reference_number,jsonb_build_object('control',snap,'release_line_ids',x.line_ids,'ftz_disposition_id',d.id,'disposition_type',d.disposition_type,'regulatory_reference',d.reference_number,'destination',d.destination,'balance_before',b,'balance_after',b-x.qty),coalesce(r.confirmed_at,now()),auth.uid());
  v_count:=v_count+1;
  perform public.nodara_ftz_record_event(x.admission_id,'WITHDRAWAL_POSTED','FTZ stock withdrawn',x.qty||' '||x.uom||' · '||d.reference_number,'CARGO_RELEASE',r.id,jsonb_build_object('disposition_id',d.id,'identity',x.identity_number,'balance_after',b-x.qty));
 end loop;
 if v_count=0 then raise exception 'No eligible FTZ withdrawal lines';end if;
 update public.ftz_dispositions set status='POSTED',posted_at=coalesce(posted_at,now()),updated_at=now() where cargo_release_id=r.id and organization_id=r.organization_id and status='AUTHORIZED';
 return jsonb_build_object('release_id',r.id,'posted_lines',v_count,'status','POSTED');
end $$;
revoke all on function public.nodara_post_ftz_cargo_release(uuid) from public,anon;
grant execute on function public.nodara_post_ftz_cargo_release(uuid) to authenticated;

