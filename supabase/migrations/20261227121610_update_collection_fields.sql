-- Allow optional collection metadata fields and add color and isPrivate.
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
  else
    return private.sync_object (payload, array['chapterId', 'chapterTitle', 'page'])
    and private.sync_string (payload -> 'chapterId', 512)
    and (payload -> 'chapterTitle' = 'null'::jsonb
      or private.sync_string (payload -> 'chapterTitle', 1024, 0))
    and private.sync_integer (payload -> 'page');
  end case;
end;
$$;
