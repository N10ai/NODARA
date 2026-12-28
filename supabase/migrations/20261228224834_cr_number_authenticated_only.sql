-- Number previews are for authenticated workspace members only.
revoke execute on function public.next_cargo_release_number(uuid) from public,anon;
grant execute on function public.next_cargo_release_number(uuid) to authenticated;
