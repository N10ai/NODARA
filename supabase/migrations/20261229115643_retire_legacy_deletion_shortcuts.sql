-- Prevent obsolete shortcuts from bypassing reviewed deletion and preserve audit immutability.
revoke execute on function public.reset_delete_cargo_releases(uuid[]) from public,anon,authenticated;
revoke execute on function public.delete_warehouse_receipt(uuid) from public,anon,authenticated;
revoke delete on public.warehouse_receipts from anon,authenticated;
revoke insert,update,delete on public.wr_deletion_history from anon,authenticated;
