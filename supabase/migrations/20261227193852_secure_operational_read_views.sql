-- Business-only views must enforce the underlying organization's RLS.
alter view public.ftz_admission_grid set (security_invoker = true);
alter view public.ftz_inventory_balance set (security_invoker = true);
alter view public.warehouse_receiving_visibility set (security_invoker = true);
revoke all on public.ftz_admission_grid, public.ftz_inventory_balance, public.warehouse_receiving_visibility from public, anon;
grant select on public.ftz_admission_grid, public.ftz_inventory_balance, public.warehouse_receiving_visibility to authenticated;
