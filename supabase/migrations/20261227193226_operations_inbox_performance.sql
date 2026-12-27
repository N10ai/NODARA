-- Additive read API. No message contents are changed or deleted.
-- SECURITY INVOKER intentionally preserves operations_messages RLS.
create or replace function public.nodara_inbox_message_index(p_org uuid, p_ids uuid[] default null)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', m.id, 'subject', m.subject, 'sender', m.sender,
    'body', left(m.body, 240), 'source', m.source,
    'received_at', m.received_at, 'reviewed_at', m.reviewed_at,
    'deleted_at', m.deleted_at, 'mailbox_connection_id', m.mailbox_connection_id,
    'source_thread_id', m.source_thread_id
  ) order by m.received_at desc, m.id), '[]'::jsonb)
  from public.operations_messages m
  where m.organization_id = p_org and (p_ids is null or m.id = any(p_ids));
$$;
create or replace function public.nodara_inbox_unreviewed_count(p_org uuid)
returns bigint language sql stable security invoker set search_path = '' as $$
  select count(distinct case when mailbox_connection_id is not null and source_thread_id is not null
    then mailbox_connection_id::text || ':' || source_thread_id else id::text end)
  from public.operations_messages
  where organization_id = p_org and deleted_at is null and reviewed_at is null;
$$;
create or replace function public.nodara_inbox_search_message_ids(p_org uuid,p_query text,p_trash boolean default false)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select coalesce(jsonb_agg(m.id), '[]'::jsonb)
  from public.operations_messages m
  where m.organization_id = p_org and ((p_trash and m.deleted_at is not null)
    or (not p_trash and m.deleted_at is null and m.reviewed_at is null))
    and length(p_query) between 1 and 500
    and strpos(lower(m.subject || ' ' || m.sender || ' ' || m.body), lower(p_query)) > 0;
$$;
revoke all on function public.nodara_inbox_message_index(uuid,uuid[]), public.nodara_inbox_unreviewed_count(uuid), public.nodara_inbox_search_message_ids(uuid,text,boolean) from public, anon;
grant execute on function public.nodara_inbox_message_index(uuid,uuid[]), public.nodara_inbox_unreviewed_count(uuid), public.nodara_inbox_search_message_ids(uuid,text,boolean) to authenticated,service_role;
create index if not exists operations_messages_unreviewed_org_idx on public.operations_messages(organization_id,received_at desc,id) where deleted_at is null and reviewed_at is null;
create index if not exists operations_request_messages_org_idx on public.operations_request_messages(organization_id);
