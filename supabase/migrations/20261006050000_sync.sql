-- All persistent state belongs to a Supabase Auth user.
-- Only the sync RPC may write it: direct CRUD would bypass conflict resolution and revision allocation.
create schema if not exists private;
create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

create table private.sync_accounts (
  user_id uuid primary key references auth.users(id) on delete cascade,
  revision bigint not null default 0 check (revision >= 0),
  cursor_secret bytea not null default extensions.gen_random_bytes(32)
    check (octet_length(cursor_secret) = 32),
  progress_clear_datetime bigint check (progress_clear_datetime between 0 and 9007199254740991),
  progress_clear_revision bigint,
  check ((progress_clear_datetime is null) = (progress_clear_revision is null)),
  check (progress_clear_revision > 0 and progress_clear_revision <= revision)
);

-- One current row (or deletion tombstone) per entity, rather than a change log.
-- The empty manga_id is reserved for plugins, manga IDs must otherwise be nonempty.
create table private.sync_items (
  user_id uuid not null references private.sync_accounts(user_id) on delete cascade,
  type text not null check (type in ('plugin', 'library', 'progress')),
  source_id text not null check (char_length(source_id) between 1 and 512),
  manga_id text not null,
  revision bigint not null check (revision > 0),
  datetime bigint not null check (datetime between 0 and 9007199254740991),
  deleted boolean not null,
  payload jsonb,
  primary key (user_id, type, source_id, manga_id),
  unique (user_id, revision),
  check ((type = 'plugin' and manga_id = '') or
         (type <> 'plugin' and char_length(manga_id) between 1 and 512)),
  check ((deleted and payload is null) or
         (not deleted and jsonb_typeof(payload) = 'object' and payload is not null))
);

alter table private.sync_accounts enable row level security;
alter table private.sync_items enable row level security;
revoke all on schema private from public, anon, authenticated, service_role;
revoke all on private.sync_accounts, private.sync_items from public, anon, authenticated, service_role;

create function private.sync_object(value jsonb, required text[], optional text[] default '{}')
returns boolean language sql immutable set search_path = '' as $$
  select case when jsonb_typeof(value) = 'object' then
    value ?& required and value - (required || optional) = '{}'::jsonb
  else false end;
$$;

create function private.sync_string(value jsonb, max_length integer)
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(jsonb_typeof(value) = 'string'
    and char_length(value #>> '{}') between 1 and max_length, false);
$$;

create function private.sync_integer(value jsonb)
returns boolean language sql immutable set search_path = '' as $$
  select case when jsonb_typeof(value) = 'number' then
    (value #>> '{}')::numeric between 0 and 9007199254740991
    and trunc((value #>> '{}')::numeric) = (value #>> '{}')::numeric
  else false end;
$$;

-- Per-entry validation is also enforced in SQL because the RPC is callable directly.
-- A malformed mutation must not reject the other entries in a batch.
create function private.sync_valid_mutation(value jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
declare
  kind text := value ->> 'type';
  action text := value ->> 'action';
  key jsonb := value -> 'key';
  payload jsonb := value -> 'payload';
  chapter jsonb := payload -> 'latestChapter';
begin
  if not coalesce(
    private.sync_string(value -> 'operationId', 128)
    and private.sync_integer(value -> 'datetime')
    and kind in ('plugin', 'library', 'progress'), false)
  then return false; end if;

  if action = 'clear' then
    return kind = 'progress' and private.sync_object(value,
      array['operationId', 'type', 'action', 'datetime']);
  end if;
  if action not in ('upsert', 'delete') or action is null then return false; end if;
  if not private.sync_object(value,
    array['operationId', 'type', 'action', 'datetime', 'key'] ||
    case when action = 'upsert' then array['payload'] else '{}'::text[] end)
  then return false; end if;
  if not (private.sync_object(key,
    case when kind = 'plugin' then array['sourceId'] else array['sourceId', 'mangaId'] end)
    and private.sync_string(key -> 'sourceId', 512)
    and (kind = 'plugin' or private.sync_string(key -> 'mangaId', 512)))
  then return false; end if;
  if action = 'delete' then return true; end if;

  if kind = 'plugin' then
    return coalesce(private.sync_object(payload, array['url'])
      and private.sync_string(payload -> 'url', 16384)
      and (payload ->> 'url') ~ '^[A-Za-z][A-Za-z0-9+.-]*:[^[:space:]]+$', false);
  elsif kind = 'library' then
    return coalesce(private.sync_object(payload, array['updates', 'latestChapter'])
      and jsonb_typeof(payload -> 'updates') = 'boolean'
      and private.sync_object(chapter, array['id'], array['title', 'locked'])
      and private.sync_string(chapter -> 'id', 512)
      and (not (chapter ? 'title') or jsonb_typeof(chapter -> 'title') = 'string')
      and (not (chapter ? 'locked') or jsonb_typeof(chapter -> 'locked') = 'boolean'), false);
  else
    return coalesce(private.sync_object(payload, array['chapterId', 'chapterTitle', 'page'])
      and private.sync_string(payload -> 'chapterId', 512)
      and jsonb_typeof(payload -> 'chapterTitle') in ('string', 'null')
      and private.sync_integer(payload -> 'page'), false);
  end if;
end;
$$;

create function private.sync_change(item private.sync_items)
returns jsonb language sql immutable set search_path = '' as $$
  select jsonb_build_object(
    'type', item.type,
    'action', case when item.deleted then 'delete' else 'upsert' end,
    'key', case when item.type = 'plugin' then jsonb_build_object('sourceId', item.source_id)
      else jsonb_build_object('sourceId', item.source_id, 'mangaId', item.manga_id) end,
    'datetime', item.datetime,
    'revision', item.revision::text
  ) || case when item.deleted then '{}'::jsonb else jsonb_build_object('payload', item.payload) end;
$$;

-- Privileged writes stay in a non-exposed schema.
-- The user is ALWAYS taken from auth.uid(), never from a request field.
-- Per-account locking serializes syncs.
create function private.sync(request jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  owner_id uuid := auth.uid();
  account private.sync_accounts%rowtype;
  item private.sync_items%rowtype;
  after_revision bigint := 0;
  next_revision bigint;
  page_limit integer := 100;
  cursor text;
  cursor_value text;
  expected_signature text;
  mutation jsonb;
  operation_id text;
  kind text;
  action text;
  source text;
  manga text;
  timestamp_ms bigint;
  existing jsonb;
  results jsonb := '[]'::jsonb;
  pending jsonb;
  changes jsonb;
  more boolean;
begin
  if owner_id is null then
    raise exception using errcode = '28000', message = 'Unauthorized';
  end if;
  if not private.sync_object(request, array['cursor', 'mutations'], array['limit']) then
    raise exception using errcode = '22023', message = 'Invalid sync request';
  end if;
  if jsonb_typeof(request -> 'cursor') not in ('null', 'string')
    or char_length(request ->> 'cursor') > 2048
    or jsonb_typeof(request -> 'mutations') <> 'array' then
    raise exception using errcode = '22023', message = 'Invalid sync request';
  end if;
  if jsonb_array_length(request -> 'mutations') > 1000 then
    raise exception using errcode = '22023', message = 'Too many mutations; maximum is 1000';
  end if;
  if request ? 'limit' then
    if not private.sync_integer(request -> 'limit') then
      raise exception using errcode = '22023', message = 'Invalid sync limit';
    end if;
    if (request ->> 'limit')::numeric not between 1 and 100 then
      raise exception using errcode = '22023', message = 'Invalid sync limit';
    end if;
    page_limit := (request ->> 'limit')::numeric::integer;
  end if;

  insert into private.sync_accounts (user_id) values (owner_id) on conflict do nothing;
  select * into account from private.sync_accounts where user_id = owner_id for update;

  cursor := request ->> 'cursor';
  if cursor is not null then
    if cursor !~ '^(0|[1-9][0-9]{0,18})\.[0-9a-f]{64}$' then
      raise exception using errcode = '22023', message = 'Invalid cursor; bootstrap with cursor: null';
    end if;
    cursor_value := split_part(cursor, '.', 1);
    expected_signature := encode(extensions.hmac(
      convert_to('sync:v1:' || owner_id::text || ':' || cursor_value, 'UTF8'),
      account.cursor_secret, 'sha256'), 'hex');
    if split_part(cursor, '.', 2) <> expected_signature
      or cursor_value::numeric > account.revision then
      raise exception using errcode = '22023', message = 'Invalid cursor; bootstrap with cursor: null';
    end if;
    after_revision := cursor_value::bigint;
  end if;

  for mutation in select value from jsonb_array_elements(request -> 'mutations') loop
    operation_id := case when private.sync_string(mutation -> 'operationId', 128)
      then mutation ->> 'operationId' else null end;
    if not private.sync_valid_mutation(mutation) then
      results := results || jsonb_build_array(jsonb_build_object(
        'operationId', operation_id, 'status', 'invalid'));
      continue;
    end if;

    kind := mutation ->> 'type';
    action := mutation ->> 'action';
    timestamp_ms := (mutation ->> 'datetime')::numeric::bigint;
    existing := null;
    if action = 'clear' then
      if account.progress_clear_revision is not null then
        existing := jsonb_build_object('type', 'progress', 'action', 'clear',
          'datetime', account.progress_clear_datetime, 'revision', account.progress_clear_revision::text);
      end if;
    else
      source := mutation #>> '{key,sourceId}';
      manga := case when kind = 'plugin' then '' else mutation #>> '{key,mangaId}' end;
      select * into item from private.sync_items
        where user_id = owner_id and type = kind and source_id = source and manga_id = manga;
      if found then existing := private.sync_change(item); end if;
      -- A retained clear marker also covers progress keys that never existed.
      if kind = 'progress' and account.progress_clear_revision is not null
        and (existing is null or item.datetime <= account.progress_clear_datetime) then
        existing := jsonb_build_object('type', 'progress', 'action', 'delete',
          'key', mutation -> 'key', 'datetime', account.progress_clear_datetime,
          'revision', account.progress_clear_revision::text);
      end if;
    end if;

    -- Newer timestamps win, equal timestamps favor a deletion over an upsert.
    -- Operation IDs correlate responses only and do not affect merging.
    if existing is not null and not (
      timestamp_ms > (existing ->> 'datetime')::bigint or
      (timestamp_ms = (existing ->> 'datetime')::bigint
        and action = 'delete' and existing ->> 'action' = 'upsert')) then
      results := results || jsonb_build_array(jsonb_build_object(
        'operationId', operation_id, 'status', 'ignored', 'revision', existing ->> 'revision') ||
        case when action = 'clear' then '{}'::jsonb else jsonb_build_object('current', existing) end);
      continue;
    end if;

    account.revision := account.revision + 1;
    if action = 'clear' then
      account.progress_clear_datetime := timestamp_ms;
      account.progress_clear_revision := account.revision;
      delete from private.sync_items where user_id = owner_id and type = 'progress' and datetime <= timestamp_ms;
    else
      insert into private.sync_items (user_id, type, source_id, manga_id, revision, datetime, deleted, payload)
      values (owner_id, kind, source, manga, account.revision, timestamp_ms, action = 'delete',
        case when action = 'upsert' then mutation -> 'payload' else null end)
      on conflict (user_id, type, source_id, manga_id) do update
      set revision = excluded.revision, datetime = excluded.datetime, deleted = excluded.deleted, payload = excluded.payload;
    end if;
    results := results || jsonb_build_array(jsonb_build_object(
      'operationId', operation_id, 'status', 'applied', 'revision', account.revision::text));
  end loop;

  update private.sync_accounts set revision = account.revision,
    progress_clear_datetime = account.progress_clear_datetime,
    progress_clear_revision = account.progress_clear_revision where user_id = owner_id;

  -- Live pagination coalesces edits to the current state; limit+1 detects more without loading the full account.
  -- Upload receipts never advance the cursor.
  select coalesce(jsonb_agg(page.change order by page.revision), '[]'::jsonb) into pending from (
    select entries.revision, entries.change from (
      (select i.revision, private.sync_change(i) as change from private.sync_items i
        where i.user_id = owner_id and i.revision > after_revision order by i.revision limit page_limit + 1)
      union all
      select account.progress_clear_revision, jsonb_build_object('type', 'progress', 'action', 'clear',
        'datetime', account.progress_clear_datetime, 'revision', account.progress_clear_revision::text)
        where account.progress_clear_revision > after_revision
    ) entries order by entries.revision limit page_limit + 1
  ) page;
  more := jsonb_array_length(pending) > page_limit;
  select coalesce(jsonb_agg(value order by ordinality), '[]'::jsonb) into changes
    from jsonb_array_elements(pending) with ordinality where ordinality <= page_limit;
  next_revision := case when jsonb_array_length(changes) = 0 then account.revision
    else (changes -> -1 ->> 'revision')::bigint end;
  expected_signature := encode(extensions.hmac(
    convert_to('sync:v1:' || owner_id::text || ':' || next_revision::text, 'UTF8'),
    account.cursor_secret, 'sha256'), 'hex');
  return jsonb_build_object('results', results, 'changes', changes,
    'nextCursor', next_revision::text || '.' || expected_signature, 'hasMore', more);
end;
$$;

-- This invoker wrapper is the only exposed API.
-- Its private implementation deliberately takes no user ID parameter and always enforces auth.uid().
create function public.sync(request jsonb)
returns jsonb language sql security invoker set search_path = '' as $$
  select private.sync(request);
$$;

revoke all on function private.sync_object(jsonb, text[], text[]) from public, anon, authenticated, service_role;
revoke all on function private.sync_string(jsonb, integer) from public, anon, authenticated, service_role;
revoke all on function private.sync_integer(jsonb) from public, anon, authenticated, service_role;
revoke all on function private.sync_valid_mutation(jsonb) from public, anon, authenticated, service_role;
revoke all on function private.sync_change(private.sync_items) from public, anon, authenticated, service_role;
revoke all on function private.sync(jsonb) from public, anon, authenticated, service_role;
revoke all on function public.sync(jsonb) from public, anon, authenticated, service_role;
grant usage on schema private to authenticated;
grant execute on function private.sync(jsonb), public.sync(jsonb) to authenticated;
