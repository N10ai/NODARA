-- Eliminate legacy unpaired regulatory ledger paths and prevent client edits to withdrawal evidence.
revoke execute on function public.nodara_post_ftz_disposition(uuid),public.nodara_create_ftz_disposition(uuid,text,text,text,text),public.nodara_add_ftz_disposition_line(uuid,uuid,numeric,text),public.nodara_ftz_inventory_adjust(uuid,uuid,numeric,text,text) from public,anon,authenticated;
revoke insert,update,delete on public.ftz_dispositions,public.ftz_disposition_lines from public,anon,authenticated;
revoke execute on function public.nodara_ftz_audit_admission(),public.nodara_ftz_audit_identity() from public,anon,authenticated;
create or replace function public.nodara_ftz_posted_identity_guard()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
 if exists(select 1 from public.ftz_inventory_ledger where inventory_identity_id=old.id) then raise exception 'Posted inventory identity is immutable; use a reviewed regulatory correction';end if;
 if tg_op='DELETE' then return old;else return new;end if;
end $$;
create trigger nodara_ftz_posted_identity_guard before update or delete on public.ftz_inventory_identities for each row execute function public.nodara_ftz_posted_identity_guard();
create or replace function public.nodara_ftz_release_control(p_release_id uuid)
returns table(is_ftz boolean,authorization_id uuid,authorization_status text,disposition_type text,reference_number text,identity_numbers text[])
language sql stable security invoker set search_path='' as $$
 with r as (select id,organization_id from public.cargo_releases where id=p_release_id and auth.uid() is not null and public.nodara_is_org_member(organization_id)),
 x as (select distinct i.id,i.identity_number from r join public.cargo_release_lines l on l.cargo_release_id=r.id and l.organization_id=r.organization_id join public.cargo_units cu on cu.id=l.cargo_unit_id and cu.organization_id=r.organization_id join public.ftz_inventory_identity_cargo ic on ic.cargo_object_id=cu.cargo_object_id and ic.organization_id=r.organization_id join public.ftz_inventory_identities i on i.id=ic.inventory_identity_id and i.organization_id=r.organization_id),
 a as (select d.* from r join public.ftz_dispositions d on d.cargo_release_id=r.id and d.organization_id=r.organization_id where d.status not in ('VOID','CANCELLED') order by d.created_at desc limit 1)
 select exists(select 1 from x),a.id,a.status,a.disposition_type,a.reference_number,coalesce((select array_agg(identity_number order by identity_number) from x),array[]::text[]) from r left join a on true
$$;
revoke all on function public.nodara_ftz_release_control(uuid) from public,anon;
grant execute on function public.nodara_ftz_release_control(uuid) to authenticated;
