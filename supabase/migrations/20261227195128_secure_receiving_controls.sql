-- Receiving controls are business records, never anonymous data.
alter table public.receiving_controls enable row level security;
revoke all on table public.receiving_controls from public, anon, authenticated;
grant select, insert, update, delete on table public.receiving_controls to authenticated;
create policy receiving_controls_select_org on public.receiving_controls for select to authenticated using (public.is_org_member(organization_id));
create policy receiving_controls_insert_org on public.receiving_controls for insert to authenticated with check (public.is_org_member(organization_id)
  and exists (select 1 from public.warehouse_receipts wr
    where wr.id=receiving_controls.warehouse_receipt_id
      and wr.organization_id=receiving_controls.organization_id)
  and (cargo_unit_id is null or exists (
    select 1 from public.cargo_units cu
    join public.warehouse_receipts wr on wr.job_id=cu.job_id and wr.organization_id=cu.organization_id
    where cu.id=receiving_controls.cargo_unit_id
      and cu.organization_id=receiving_controls.organization_id
      and wr.id=receiving_controls.warehouse_receipt_id)));
create policy receiving_controls_update_org on public.receiving_controls for update to authenticated using (public.is_org_member(organization_id)) with check (public.is_org_member(organization_id)
  and exists (select 1 from public.warehouse_receipts wr
    where wr.id=receiving_controls.warehouse_receipt_id
      and wr.organization_id=receiving_controls.organization_id)
  and (cargo_unit_id is null or exists (
    select 1 from public.cargo_units cu
    join public.warehouse_receipts wr on wr.job_id=cu.job_id and wr.organization_id=cu.organization_id
    where cu.id=receiving_controls.cargo_unit_id
      and cu.organization_id=receiving_controls.organization_id
      and wr.id=receiving_controls.warehouse_receipt_id)));
create policy receiving_controls_delete_org on public.receiving_controls for delete to authenticated using (public.is_org_member(organization_id));
create index if not exists receiving_controls_org_wr_idx on public.receiving_controls(organization_id,warehouse_receipt_id);
create index if not exists receiving_controls_cargo_idx on public.receiving_controls(cargo_unit_id) where cargo_unit_id is not null;
