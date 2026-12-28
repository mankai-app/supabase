-- Add readingTime sync entity, delta add merging, and independent clear markers.
alter table private.sync_accounts
  add column reading_time_clear_datetime bigint check (reading_time_clear_datetime between 0 and 9007199254740991),
  add column reading_time_clear_revision bigint,
  add check ((reading_time_clear_datetime is null) = (reading_time_clear_revision is null)),
  add check (reading_time_clear_revision > 0
    and reading_time_clear_revision <= revision);

alter table private.sync_items
  drop constraint sync_items_pkey,
  drop constraint sync_items_type_check,
  drop constraint sync_items_check,
  add column hour bigint not null default -1,
  add primary key (user_id, type, key_hash, hour),
  add constraint sync_items_type_check check (type in ('plugin', 'browsableplugin', 'collection', 'savedManga', 'progress', 'readingTime')),
  add constraint sync_items_check CHECK (case type
  when 'collection' then
    plugin_id = '' and char_length(item_id) between 1 and 512 and hour = -1
  when 'plugin' then
    char_length(plugin_id) between 1 and 512 and item_id = '' and hour = -1
  when 'browsableplugin' then
    char_length(plugin_id) between 1 and 512 and item_id = '' and hour = -1
  when 'readingTime' then
    char_length(plugin_id) between 1 and 512 and char_length(item_id) between 1 and 512 and hour between 0 and 9007199254740991
  else
    char_length(plugin_id) between 1 and 512 and char_length(item_id) between 1 and 512 and hour = -1
  end);

create or replace function private.sync_valid_mutation (value jsonb)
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
  if not coalesce(private.sync_string (value -> 'operationId', 128) and private.sync_integer (value -> 'datetime') and kind in ('plugin', 'browsableplugin', 'collection', 'savedManga', 'progress', 'readingTime'), false) then
    return false;
  end if;
  if action = 'clear' then
    return kind in ('progress', 'readingTime')
      and private.sync_object (value, array['operationId', 'type', 'action', 'datetime']);
  end if;
  if action is null or action not in ('upsert', 'delete', 'add') or (action = 'add' and kind <> 'readingTime') then
    return false;
  end if;
  if not private.sync_object (value, array['operationId', 'type', 'action', 'datetime', 'key'] || case when action in ('upsert', 'add') then
      array['payload']
    else
      '{}'::text[]
    end) then
    return false;
  end if;
  if kind = 'readingTime' then
    if not private.sync_object (key, array['pluginId', 'mangaId', 'hour']) or not private.sync_string (key -> 'pluginId', 512) or not private.sync_string (key -> 'mangaId', 512) or not private.sync_integer (key -> 'hour') then
      return false;
    end if;
  else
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
    return private.sync_object (payload, '{}'::text[], array['name', 'icon', 'color', 'isPrivate'])
    and (not (payload ? 'name')
      or private.sync_string (payload -> 'name', 1024, 0))
    and (not (payload ? 'icon')
      or private.sync_string (payload -> 'icon', 16384, 0))
    and (not (payload ? 'color')
      or private.sync_string (payload -> 'color', 64, 0))
    and (not (payload ? 'isPrivate')
      or jsonb_typeof(payload -> 'isPrivate') = 'boolean');
  when 'savedManga' then
    return private.sync_object (payload, array['updates', 'latestChapter'], array['collectionId'])
    and jsonb_typeof(payload -> 'updates') = 'boolean'
    and private.sync_valid_chapter (payload -> 'latestChapter')
    and (not (payload ? 'collectionId')
      or payload -> 'collectionId' = 'null'::jsonb
      or private.sync_string (payload -> 'collectionId', 512));
  when 'readingTime' then
    return private.sync_object (payload, array['duration'])
    and private.sync_integer (payload -> 'duration');
  else
    return private.sync_object (payload, array['chapterId', 'chapterTitle', 'page'])
    and private.sync_string (payload -> 'chapterId', 512)
    and (payload -> 'chapterTitle' = 'null'::jsonb
      or private.sync_string (payload -> 'chapterTitle', 1024, 0))
    and private.sync_integer (payload -> 'page');
  end case;
end;
$$;

create or replace function private.sync_change (item private.sync_items)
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
      when item.type = 'readingTime' then
        jsonb_build_object('pluginId', item.plugin_id, 'mangaId', item.item_id, 'hour', item.hour)
      else
        jsonb_build_object('pluginId', item.plugin_id, 'mangaId', item.item_id)
      end, 'datetime', item.datetime, 'revision', item.revision::text) || case when item.deleted then
      '{}'::jsonb
    else
      jsonb_build_object('payload', item.payload)
    end;
$$;

create or replace function private.sync (request jsonb)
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
  target_hour bigint;
  stored_payload jsonb;
  timestamp_ms bigint;
  effective_datetime bigint;
  merged_duration bigint;
  existing jsonb;
  wins boolean;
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
        if kind = 'progress' and account.progress_clear_revision is not null then
          existing := jsonb_build_object('type', 'progress', 'action', 'clear', 'datetime', account.progress_clear_datetime, 'revision', account.progress_clear_revision::text);
        elsif kind = 'readingTime'
            and account.reading_time_clear_revision is not null then
            existing := jsonb_build_object('type', 'readingTime', 'action', 'clear', 'datetime', account.reading_time_clear_datetime, 'revision', account.reading_time_clear_revision::text);
        end if;
      else
        target_plugin := coalesce(mutation #>> '{key,pluginId}', '');
        target_item := coalesce(mutation #>> '{key,id}', mutation #>> '{key,mangaId}', '');
        target_hour := case when kind = 'readingTime' then
          (mutation #>> '{key,hour}')::numeric::bigint
        else
          -1
        end;
        select
          *
        into
          item
        from
          private.sync_items
        where
          user_id = owner_id
          and type = kind
          and key_hash = private.sync_key_hash (target_plugin, target_item)
          and hour = target_hour;
        if found then
          existing := private.sync_change (item);
        end if;
        -- A retained clear marker also covers keys that never existed.
        if kind = 'progress' and account.progress_clear_revision is not null and (existing is null or item.datetime <= account.progress_clear_datetime) then
          existing := jsonb_build_object('type', 'progress', 'action', 'delete', 'key', mutation -> 'key', 'datetime', account.progress_clear_datetime, 'revision', account.progress_clear_revision::text);
        elsif kind = 'readingTime'
            and account.reading_time_clear_revision is not null
            and (existing is null
              or item.datetime <= account.reading_time_clear_datetime) then
            existing := jsonb_build_object('type', 'readingTime', 'action', 'delete', 'key', jsonb_build_object('pluginId', target_plugin, 'mangaId', target_item, 'hour', target_hour), 'datetime', account.reading_time_clear_datetime, 'revision', account.reading_time_clear_revision::text);
        end if;
      end if;
      -- Delta adds must be newer than any readingTime clear,
      -- otherwise they always apply to live rows and must be newer than tombstones.
      -- Normal mutations use datetime LWW; ties favor deletes.
      -- Operation IDs correlate responses only and do not affect merging.
      if action = 'add' then
        wins := (account.reading_time_clear_datetime is null
          or timestamp_ms > account.reading_time_clear_datetime)
          and (existing is null
            or existing ->> 'action' = 'upsert'
            or timestamp_ms > (existing ->> 'datetime')::bigint);
      else
        wins := existing is null
          or timestamp_ms > (existing ->> 'datetime')::bigint
          or (timestamp_ms = (existing ->> 'datetime')::bigint
            and action = 'delete'
            and existing ->> 'action' = 'upsert');
      end if;
      if not wins then
        results := results || jsonb_build_array(jsonb_build_object('operationId', operation_id, 'status', 'ignored', 'revision', existing ->> 'revision') || case when action = 'clear' then
            '{}'::jsonb
          else
            jsonb_build_object('current', existing)
          end);
        continue;
      end if;
      account.revision := account.revision + 1;
      if action = 'clear' then
        if kind = 'progress' then
          account.progress_clear_datetime := timestamp_ms;
          account.progress_clear_revision := account.revision;
          delete from private.sync_items
          where user_id = owner_id
            and type = 'progress'
            and datetime <= timestamp_ms;
        else
          account.reading_time_clear_datetime := timestamp_ms;
          account.reading_time_clear_revision := account.revision;
          delete from private.sync_items
          where user_id = owner_id
            and type = 'readingTime'
            and datetime <= timestamp_ms;
        end if;
      else
        effective_datetime := timestamp_ms;
        stored_payload := mutation -> 'payload';
        if kind = 'savedManga' and action = 'upsert' and not (stored_payload ? 'collectionId') then
          stored_payload := stored_payload || '{"collectionId":null}'::jsonb;
        elsif kind = 'readingTime' then
          if action = 'delete' then
            stored_payload := null;
          elsif action = 'add'
              and existing is not null
              and existing ->> 'action' = 'upsert' then
              effective_datetime := greatest ((existing ->> 'datetime')::bigint, timestamp_ms);
            merged_duration := least (9007199254740991::bigint, (existing #>> '{payload,duration}')::numeric::bigint + (stored_payload ->> 'duration')::numeric::bigint);
            stored_payload := jsonb_build_object('duration', merged_duration);
          else
            stored_payload := jsonb_build_object('duration', (stored_payload ->> 'duration')::numeric::bigint);
          end if;
        end if;
        insert into private.sync_items (user_id, type, plugin_id, item_id, hour, revision, datetime, deleted, payload)
          values (owner_id, kind, target_plugin, target_item, target_hour, account.revision, effective_datetime, action = 'delete', stored_payload)
        on conflict (user_id, type, key_hash, hour)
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
    progress_clear_revision = account.progress_clear_revision,
    reading_time_clear_datetime = account.reading_time_clear_datetime,
    reading_time_clear_revision = account.reading_time_clear_revision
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
      account.progress_clear_revision > after_revision
    union all
    select
      account.reading_time_clear_revision,
      jsonb_build_object('type', 'readingTime', 'action', 'clear', 'datetime', account.reading_time_clear_datetime, 'revision', account.reading_time_clear_revision::text)
    where
      account.reading_time_clear_revision > after_revision) entries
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
