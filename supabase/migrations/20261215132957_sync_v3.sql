-- Sync state belongs to a Supabase Auth user.
-- Only the sync RPC may write it: direct CRUD would bypass conflict resolution and revision allocation.
create schema if not exists private;

create schema if not exists extensions;

create extension if not exists pgcrypto with schema extensions;

create table private.sync_accounts (
  user_id uuid primary key references auth.users (id) on delete cascade,
  revision bigint not null default 0 check (revision >= 0),
  cursor_secret bytea not null default extensions.gen_random_bytes(32) check (octet_length(cursor_secret) = 32),
  progress_clear_datetime bigint check (progress_clear_datetime between 0 and 9007199254740991),
  progress_clear_revision bigint,
  check ((progress_clear_datetime is null) = (progress_clear_revision is null)),
  check (progress_clear_revision > 0 and progress_clear_revision <= revision)
);

-- Hash the IDs with a length prefix to fit PostgreSQL's index size limit.
create function private.sync_key_hash (plugin_id text, item_id text)
  returns bytea
  language sql
  immutable strict
  set search_path = ''
  as $$
  select
    extensions.digest(octet_length(plugin_id)::text || ':' || plugin_id || item_id, 'sha256');
$$;

-- Each entity has one current row or tombstone. Collections use item_id for their
-- ID and an empty plugin_id. Plugin types use an empty item_id.
create table private.sync_items (
  user_id uuid not null references private.sync_accounts (user_id) on delete cascade,
  type text not null check (type in ('plugin', 'browsableplugin', 'collection', 'savedManga', 'progress')),
  plugin_id text not null,
  item_id text not null,
  key_hash bytea generated always as (private.sync_key_hash (plugin_id, item_id)) stored,
  revision bigint not null check (revision > 0),
  datetime bigint not null check (datetime between 0 and 9007199254740991),
  deleted boolean not null,
  payload jsonb,
  primary key (user_id, type, key_hash),
  unique (user_id, revision), CHECK (case type
  when 'collection' then
    plugin_id = '' and char_length(item_id) between 1 and 512
  when 'plugin' then
    char_length(plugin_id) between 1 and 512 and item_id = ''
  when 'browsableplugin' then
    char_length(plugin_id) between 1 and 512 and item_id = ''
  else
    char_length(plugin_id) between 1 and 512 and char_length(item_id) between 1 and 512
  end),
  check ((deleted and payload is null) or (not deleted and jsonb_typeof(payload) = 'object' and payload is not null))
);

-- Snapshots are shared across accounts and have no sync revisions.
create table private.manga_snapshots (
  plugin_id text not null,
  manga_id text not null,
  key_hash bytea generated always as (private.sync_key_hash (plugin_id, manga_id)) stored primary key,
  data jsonb not null check (jsonb_typeof(data) = 'object' and data ? 'id' and data -> 'id' = to_jsonb (manga_id))
);

alter table private.sync_accounts enable row level security;

alter table private.sync_items enable row level security;

alter table private.manga_snapshots enable row level security;

revoke all on schema private from public, anon, authenticated, service_role;

revoke all on private.sync_accounts, private.sync_items, private.manga_snapshots from public, anon, authenticated, service_role;

create function private.sync_object (value jsonb, required text[], optional text[] default '{}')
  returns boolean
  language sql
  immutable
  set search_path = ''
  as $$
  select
    case when jsonb_typeof(value) = 'object' then
      value ?& required
      and value - (required || optional) = '{}'::jsonb
    else
      false
    end;
$$;

-- TypeBox measures string lengths in UTF-16 code units.
create function private.sync_string (value jsonb, max_length integer, min_length integer default 1)
  returns boolean
  language sql
  immutable
  set search_path = ''
  as $$
  select
    coalesce(jsonb_typeof(value) = 'string'
      and char_length(value #>> '{}') + regexp_count (value #>> '{}', ('[' || chr(65536) || '-' || chr(1114111) || ']')
        collate pg_catalog."C") between min_length and max_length, false);
$$;

create function private.sync_integer (value jsonb)
  returns boolean
  language sql
  immutable
  set search_path = ''
  as $$
  select
    case when jsonb_typeof(value) = 'number' then
      (value #>> '{}')::numeric between 0 and 9007199254740991
      and trunc((value #>> '{}')::numeric) = (value #>> '{}')::numeric
    else
      false
    end;
$$;

create function private.sync_valid_chapter (chapter jsonb, snapshot boolean default false)
  returns boolean
  language plpgsql
  immutable
  set search_path = ''
  as $$
declare
  localizations jsonb := chapter -> 'localizations';
  optional text[] := array['title', 'locked'];
begin
  if snapshot then
    optional := optional || array['localizations'];
  end if;
  if not private.sync_object (chapter, array['id'], optional) or not private.sync_string (chapter -> 'id', 512) or (chapter ? 'title' and not private.sync_string (chapter -> 'title', 1024, 0)) or (chapter ? 'locked' and jsonb_typeof(chapter -> 'locked') <> 'boolean') then
    return false;
  end if;
  if localizations is null then
    return true;
  end if;
  if jsonb_typeof(localizations) <> 'object' then
    return false;
  end if;
  return not exists (
    select
    from
      jsonb_each(localizations) entry
    where
      not private.sync_object (entry.value, '{}'::text[], array['title'])
      or (entry.value ? 'title'
        and jsonb_typeof(entry.value -> 'title') <> 'string'));
end;
$$;

-- Validate each mutation independently so a malformed entry leaves its neighbors eligible.
create function private.sync_valid_mutation (value jsonb)
  returns boolean
  language plpgsql
  immutable
  set search_path = ''
  as $$
declare
  kind text := value ->> 'type';
  action text := value ->> 'action';
  key jsonb := value -> 'key';
  payload jsonb := value -> 'payload';
  key_fields text[];
begin
  if not coalesce(private.sync_string (value -> 'operationId', 128) and private.sync_integer (value -> 'datetime') and kind in ('plugin', 'browsableplugin', 'collection', 'savedManga', 'progress'), false) then
    return false;
  end if;
  if action = 'clear' then
    return kind = 'progress'
      and private.sync_object (value, array['operationId', 'type', 'action', 'datetime']);
  end if;
  if action is null or action not in ('upsert', 'delete') then
    return false;
  end if;
  if not private.sync_object (value, array['operationId', 'type', 'action', 'datetime', 'key'] || case when action = 'upsert' then
      array['payload']
    else
      '{}'::text[]
    end) then
    return false;
  end if;
  key_fields := case when kind = 'collection' then
    array['id']
  when kind in ('plugin', 'browsableplugin') then
    array['pluginId']
  else
    array['pluginId', 'mangaId']
  end;
  if not private.sync_object (key, key_fields) or exists (
    select
    from
      unnest(key_fields) as field (name)
  where
    not private.sync_string (key -> field.name, 512)) then
    return false;
  end if;
  if action = 'delete' then
    return true;
  end if;
  case kind
  when 'plugin' then
    return private.sync_object (payload, array['url', 'type'])
    and private.sync_string (payload -> 'type', 64, 0)
    and private.sync_string (payload -> 'url', 16384)
    and (payload ->> 'url') ~ '^[A-Za-z][A-Za-z0-9+.-]*:[^[:space:]]*$';
  when 'browsableplugin' then
    return private.sync_object (payload, array['data', 'type'])
    and private.sync_string (payload -> 'type', 64, 0)
    and private.sync_string (payload -> 'data', 16384, 0);
  when 'collection' then
    return private.sync_object (payload, array['name', 'icon'])
    and private.sync_string (payload -> 'name', 1024, 0)
    and private.sync_string (payload -> 'icon', 16384, 0);
  when 'savedManga' then
    return private.sync_object (payload, array['updates', 'latestChapter'], array['collectionId'])
    and jsonb_typeof(payload -> 'updates') = 'boolean'
    and private.sync_valid_chapter (payload -> 'latestChapter')
    and (not (payload ? 'collectionId')
      or payload -> 'collectionId' = 'null'::jsonb
      or private.sync_string (payload -> 'collectionId', 512));
  else
    return private.sync_object (payload, array['chapterId', 'chapterTitle', 'page'])
    and private.sync_string (payload -> 'chapterId', 512)
    and (payload -> 'chapterTitle' = 'null'::jsonb
      or private.sync_string (payload -> 'chapterTitle', 1024, 0))
    and private.sync_integer (payload -> 'page');
  end case;
end;
$$;

create function private.sync_change (item private.sync_items)
  returns jsonb
  language sql
  immutable
  set search_path = ''
  as $$
  select
    jsonb_build_object('type', item.type, 'action', case when item.deleted then
        'delete'
      else
        'upsert'
      end, 'key', case when item.type = 'collection' then
        jsonb_build_object('id', item.item_id)
      when item.type in ('plugin', 'browsableplugin') then
        jsonb_build_object('pluginId', item.plugin_id)
      else
        jsonb_build_object('pluginId', item.plugin_id, 'mangaId', item.item_id)
      end, 'datetime', item.datetime, 'revision', item.revision::text) || case when item.deleted then
      '{}'::jsonb
    else
      jsonb_build_object('payload', item.payload)
    end;
$$;

-- Privileged writes stay in a non-exposed schema.
-- The user is ALWAYS taken from auth.uid(), never from a request field.
-- Per-account locking serializes syncs.
create function private.sync (request jsonb)
  returns jsonb
  language plpgsql
  security definer
  set search_path = ''
  as $$
declare
  owner_id uuid := auth.uid ();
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
  target_plugin text;
  target_item text;
  stored_payload jsonb;
  timestamp_ms bigint;
  existing jsonb;
  results jsonb := '[]'::jsonb;
  pending jsonb;
  changes jsonb;
  more boolean;
begin
  if owner_id is null then
    raise exception
      using errcode = '28000', message = 'Unauthorized';
  end if;
  if not private.sync_object (request, array['cursor', 'mutations'], array['limit']) then
    raise exception
      using errcode = '22023', message = 'Invalid sync request';
  end if;
  if jsonb_typeof(request -> 'cursor')
    not in ('null', 'string') or (jsonb_typeof(request -> 'cursor') = 'string' and not private.sync_string (request -> 'cursor', 2048, 0)) or jsonb_typeof(request -> 'mutations') <> 'array' then
    raise exception
      using errcode = '22023', message = 'Invalid sync request';
  end if;
  if jsonb_array_length(request -> 'mutations') > 1000 then
    raise exception
      using errcode = '22023', message = 'Too many mutations; maximum is 1000';
  end if;
  if request ? 'limit' then
    if not private.sync_integer (request -> 'limit') then
      raise exception
        using errcode = '22023', message = 'Invalid sync limit';
    end if;
    if (request ->> 'limit')::numeric not between 1 and 100 then
      raise exception
        using errcode = '22023', message = 'Invalid sync limit';
    end if;
    page_limit := (request ->> 'limit')::numeric::integer;
  end if;
  insert into private.sync_accounts (user_id)
    values (owner_id)
  on conflict
    do nothing;
  select
    *
  into
    account
  from
    private.sync_accounts
  where
    user_id = owner_id
  for update;
  cursor := request ->> 'cursor';
  if cursor is not null then
    if cursor !~ '^(0|[1-9][0-9]{0,18})\.[0-9a-f]{64}$' then
      raise exception
        using errcode = '22023', message = 'Invalid cursor; bootstrap with cursor: null';
    end if;
    cursor_value := split_part(cursor, '.', 1);
    expected_signature := encode(extensions.hmac(convert_to('sync:v3:' || owner_id::text || ':' || cursor_value, 'UTF8'), account.cursor_secret, 'sha256'), 'hex');
    if split_part(cursor, '.', 2) <> expected_signature or cursor_value::numeric > account.revision then
      raise exception
        using errcode = '22023', message = 'Invalid cursor; bootstrap with cursor: null';
    end if;
    after_revision := cursor_value::bigint;
  end if;
  for mutation in
  select
    value
  from
    jsonb_array_elements(request -> 'mutations')
    loop
      operation_id := case when private.sync_string (mutation -> 'operationId', 128) then
        mutation ->> 'operationId'
      else
        null
      end;
      if not private.sync_valid_mutation (mutation) then
        results := results || jsonb_build_array(jsonb_build_object('operationId', operation_id, 'status', 'invalid'));
        continue;
      end if;
      kind := mutation ->> 'type';
      action := mutation ->> 'action';
      timestamp_ms := (mutation ->> 'datetime')::numeric::bigint;
      existing := null;
      if action = 'clear' then
        if account.progress_clear_revision is not null then
          existing := jsonb_build_object('type', 'progress', 'action', 'clear', 'datetime', account.progress_clear_datetime, 'revision', account.progress_clear_revision::text);
        end if;
      else
        target_plugin := coalesce(mutation #>> '{key,pluginId}', '');
        target_item := coalesce(mutation #>> '{key,id}', mutation #>> '{key,mangaId}', '');
        select
          *
        into
          item
        from
          private.sync_items
        where
          user_id = owner_id
          and type = kind
          and key_hash = private.sync_key_hash (target_plugin, target_item);
        if found then
          existing := private.sync_change (item);
        end if;
        -- A retained clear marker also covers progress keys that never existed.
        if kind = 'progress' and account.progress_clear_revision is not null and (existing is null or item.datetime <= account.progress_clear_datetime) then
          existing := jsonb_build_object('type', 'progress', 'action', 'delete', 'key', mutation -> 'key', 'datetime', account.progress_clear_datetime, 'revision', account.progress_clear_revision::text);
        end if;
      end if;
      -- Newer timestamps win, equal timestamps favor a deletion over an upsert.
      -- Operation IDs correlate responses only and do not affect merging.
      if existing is not null and not (timestamp_ms > (existing ->> 'datetime')::bigint or (timestamp_ms = (existing ->> 'datetime')::bigint and action = 'delete' and existing ->> 'action' = 'upsert')) then
        results := results || jsonb_build_array(jsonb_build_object('operationId', operation_id, 'status', 'ignored', 'revision', existing ->> 'revision') || case when action = 'clear' then
            '{}'::jsonb
          else
            jsonb_build_object('current', existing)
          end);
        continue;
      end if;
      account.revision := account.revision + 1;
      if action = 'clear' then
        account.progress_clear_datetime := timestamp_ms;
        account.progress_clear_revision := account.revision;
        delete from private.sync_items
        where user_id = owner_id
          and type = 'progress'
          and datetime <= timestamp_ms;
      else
        stored_payload := mutation -> 'payload';
        if kind = 'savedManga' and action = 'upsert' and not (stored_payload ? 'collectionId') then
          stored_payload := stored_payload || '{"collectionId":null}'::jsonb;
        end if;
        insert into private.sync_items (user_id, type, plugin_id, item_id, revision, datetime, deleted, payload)
          values (owner_id, kind, target_plugin, target_item, account.revision, timestamp_ms, action = 'delete', stored_payload)
        on conflict (user_id, type, key_hash)
          do update set
            revision = excluded.revision,
            datetime = excluded.datetime,
            deleted = excluded.deleted,
            payload = excluded.payload;
      end if;
      results := results || jsonb_build_array(jsonb_build_object('operationId', operation_id, 'status', 'applied', 'revision', account.revision::text));
    end loop;
  update
    private.sync_accounts
  set
    revision = account.revision,
    progress_clear_datetime = account.progress_clear_datetime,
    progress_clear_revision = account.progress_clear_revision
  where
    user_id = owner_id;
  -- Live pagination coalesces edits to the current state; limit+1 detects more without loading the full account.
  -- Upload receipts never advance the cursor.
  select
    coalesce(jsonb_agg(page.change order by page.revision), '[]'::jsonb)
  into
    pending
  from (
    select
      entries.revision,
      entries.change
    from ((
        select
          i.revision,
          private.sync_change (i) as change
        from
          private.sync_items i
        where
          i.user_id = owner_id
          and i.revision > after_revision
        order by
          i.revision
        limit page_limit + 1)
    union all
    select
      account.progress_clear_revision,
      jsonb_build_object('type', 'progress', 'action', 'clear', 'datetime', account.progress_clear_datetime, 'revision', account.progress_clear_revision::text)
    where
      account.progress_clear_revision > after_revision) entries
  order by
    entries.revision
  limit page_limit + 1) page;
  more := jsonb_array_length(pending) > page_limit;
  select
    coalesce(jsonb_agg(value order by ordinality), '[]'::jsonb)
  into
    changes
  from
    jsonb_array_elements(pending)
  with ordinality
where
  ordinality <= page_limit;
  next_revision := case when jsonb_array_length(changes) = 0 then
    account.revision
  else
    (changes -> - 1 ->> 'revision')::bigint
  end;
  expected_signature := encode(extensions.hmac(convert_to('sync:v3:' || owner_id::text || ':' || next_revision::text, 'UTF8'), account.cursor_secret, 'sha256'), 'hex');
  return jsonb_build_object('results', results, 'changes', changes, 'nextCursor', next_revision::text || '.' || expected_signature, 'hasMore', more);
end;
$$;

create function private.sync_valid_snapshot (manga jsonb, localized boolean default false)
  returns boolean
  language plpgsql
  immutable
  set search_path = ''
  as $$
declare
  required text[] := '{}'::text[];
  optional text[] := array['title', 'cover', 'status', 'latestChapter', 'meta'];
  localizations jsonb := manga -> 'localizations';
begin
  if not localized then
    required := array['id'];
    optional := optional || array['localizations'];
  end if;
  if not private.sync_object (manga, required, optional) or (not localized and not private.sync_string (manga -> 'id', 512)) or (manga ? 'status' and manga -> 'status' not in ('0'::jsonb, '1'::jsonb, '2'::jsonb)) or (manga ? 'latestChapter' and not private.sync_valid_chapter (manga -> 'latestChapter', true)) or exists (
select
from
  unnest(array['title', 'cover', 'meta']) as field (name)
where
  manga ? field.name and jsonb_typeof(manga -> field.name) <> 'string') then
    return false;
  end if;
  if localizations is null then
    return true;
  end if;
  if jsonb_typeof(localizations) <> 'object' then
    return false;
  end if;
  return not exists (
    select
    from
      jsonb_each(localizations) entry
    where
      not private.sync_valid_snapshot (entry.value, true));
end;
$$;

create function private.update_manga_snapshots (snapshots jsonb)
  returns void
  language plpgsql
  security definer
  set search_path = ''
  as $$
begin
  if auth.uid () is null then
    raise exception
      using errcode = '28000', message = 'Unauthorized';
  end if;
  if jsonb_typeof(snapshots) is distinct from 'array' then
    raise exception
      using errcode = '22023', message = 'Invalid snapshot update';
  end if;
  if jsonb_array_length(snapshots) > 1000 or exists (
    select
    from
      jsonb_array_elements(snapshots) entry (value)
    where
      not private.sync_object (entry.value, array['pluginId', 'manga']) or not private.sync_string (entry.value -> 'pluginId', 512) or not private.sync_valid_snapshot (entry.value -> 'manga')) then
    raise exception
      using errcode = '22023', message = 'Invalid snapshot update';
  end if;
  -- When a batch repeats a key, store the final value.
  insert into private.manga_snapshots (plugin_id, manga_id, data)
  select distinct on (plugin_id, manga_id)
    entry.value ->> 'pluginId' as plugin_id,
    entry.value #>> '{manga,id}' as manga_id,
    entry.value -> 'manga'
  from
    jsonb_array_elements(snapshots)
  with ordinality as entry (value, position)
order by
  plugin_id, manga_id, entry.position desc
on conflict (key_hash)
  do update set
    data = excluded.data;
end;
$$;

create function private.fetch_manga_snapshots (keys jsonb)
  returns jsonb
  language plpgsql
  stable
  security definer
  set search_path = ''
  as $$
begin
  if auth.uid () is null then
    raise exception
      using errcode = '28000', message = 'Unauthorized';
  end if;
  if jsonb_typeof(keys) is distinct from 'array' then
    raise exception
      using errcode = '22023', message = 'Invalid snapshot fetch';
  end if;
  if jsonb_array_length(keys) > 1000 or exists (
    select
    from
      jsonb_array_elements(keys) entry (value)
    where
      not private.sync_object (entry.value, array['pluginId', 'mangaId']) or not private.sync_string (entry.value -> 'pluginId', 512) or not private.sync_string (entry.value -> 'mangaId', 512)) then
    raise exception
      using errcode = '22023', message = 'Invalid snapshot fetch';
  end if;
  return (
    select
      coalesce(jsonb_agg(jsonb_build_object('pluginId', snapshot.plugin_id, 'manga', snapshot.data)
        order by entry.position), '[]'::jsonb)
    from
      jsonb_array_elements(keys)
      with ordinality as entry (value, position)
      join private.manga_snapshots snapshot on snapshot.key_hash = private.sync_key_hash (entry.value ->> 'pluginId', entry.value ->> 'mangaId'));
end;
$$;

-- Public invoker wrappers expose the authenticated RPCs through PostgREST.
create function public.sync (request jsonb)
  returns jsonb
  language sql
  security invoker
  set search_path = ''
  as $$
  select
    private.sync (request);
$$;

create function public.update_manga_snapshots (snapshots jsonb)
  returns void
  language sql
  security invoker
  set search_path = ''
  as $$
  select
    private.update_manga_snapshots (snapshots);
$$;

create function public.fetch_manga_snapshots (keys jsonb)
  returns jsonb
  language sql
  stable
  security invoker
  set search_path = ''
  as $$
  select
    private.fetch_manga_snapshots (keys);
$$;

revoke all on function private.sync_key_hash (text, text) from public, anon, authenticated, service_role;

revoke all on function private.sync_object (jsonb, text[], text[]) from public, anon, authenticated, service_role;

revoke all on function private.sync_string (jsonb, integer, integer) from public, anon, authenticated, service_role;

revoke all on function private.sync_integer (jsonb) from public, anon, authenticated, service_role;

revoke all on function private.sync_valid_chapter (jsonb, boolean) from public, anon, authenticated, service_role;

revoke all on function private.sync_valid_mutation (jsonb) from public, anon, authenticated, service_role;

revoke all on function private.sync_valid_snapshot (jsonb, boolean) from public, anon, authenticated, service_role;

revoke all on function private.sync_change (private.sync_items) from public, anon, authenticated, service_role;

revoke all on function private.sync (jsonb), public.sync (jsonb) from public, anon, authenticated, service_role;

revoke all on function private.update_manga_snapshots (jsonb), public.update_manga_snapshots (jsonb) from public, anon, authenticated, service_role;

revoke all on function private.fetch_manga_snapshots (jsonb), public.fetch_manga_snapshots (jsonb) from public, anon, authenticated, service_role;

grant usage on schema private to authenticated;

grant execute on function private.sync (jsonb), public.sync (jsonb) to authenticated;

grant execute on function private.update_manga_snapshots (jsonb), public.update_manga_snapshots (jsonb) to authenticated;

grant execute on function private.fetch_manga_snapshots (jsonb), public.fetch_manga_snapshots (jsonb) to authenticated;
