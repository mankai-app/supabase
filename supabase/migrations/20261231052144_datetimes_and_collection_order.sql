UPDATE private.sync_items
SET payload = payload
  || jsonb_build_object(
    'order', coalesce(nullif(payload -> 'order', 'null'::jsonb), '0'::jsonb)
  )
WHERE type = 'collection'
  AND NOT deleted
  AND (
    NOT (payload ? 'order')
    OR payload -> 'order' = 'null'::jsonb
  );

UPDATE private.sync_items
SET payload = payload
  || jsonb_build_object(
    'updatesDatetime', coalesce(nullif(payload -> 'updatesDatetime', 'null'::jsonb), to_jsonb(datetime))
  )
WHERE type = 'savedManga'
  AND NOT deleted
  AND (
    NOT (payload ? 'updatesDatetime')
    OR payload -> 'updatesDatetime' = 'null'::jsonb
  );

UPDATE private.sync_items
SET payload = payload
  || jsonb_build_object(
    'recordedDatetime', coalesce(nullif(payload -> 'recordedDatetime', 'null'::jsonb), to_jsonb(datetime))
  )
WHERE type = 'progress'
  AND NOT deleted
  AND (
    NOT (payload ? 'recordedDatetime')
    OR payload -> 'recordedDatetime' = 'null'::jsonb
  );

SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION private.sync_valid_mutation (
  value jsonb
)
  RETURNS boolean
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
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
    return private.sync_object (payload, array['order'], array['name', 'icon', 'color', 'isPrivate'])
    and (not (payload ? 'name')
      or private.sync_string (payload -> 'name', 1024, 0))
    and (not (payload ? 'icon')
      or private.sync_string (payload -> 'icon', 16384, 0))
    and (not (payload ? 'color')
      or private.sync_string (payload -> 'color', 64, 0))
    and (not (payload ? 'isPrivate')
      or jsonb_typeof(payload -> 'isPrivate') = 'boolean')
    and private.sync_integer (payload -> 'order');
  when 'savedManga' then
    return private.sync_object (payload, array['updates', 'updatesDatetime', 'latestChapter'], array['collectionId'])
    and jsonb_typeof(payload -> 'updates') = 'boolean'
    and private.sync_integer (payload -> 'updatesDatetime')
    and private.sync_valid_chapter (payload -> 'latestChapter')
    and (not (payload ? 'collectionId')
      or payload -> 'collectionId' = 'null'::jsonb
      or private.sync_string (payload -> 'collectionId', 512));
  when 'readingTime' then
    return private.sync_object (payload, array['duration'])
    and private.sync_integer (payload -> 'duration');
  else
    return private.sync_object (payload, array['chapterId', 'chapterTitle', 'chapterIndex', 'chapterCount', 'page', 'pageCount', 'recordedDatetime'])
    and private.sync_string (payload -> 'chapterId', 512)
    and (payload -> 'chapterTitle' = 'null'::jsonb
      or private.sync_string (payload -> 'chapterTitle', 1024, 0))
    and private.sync_integer (payload -> 'chapterIndex')
    and private.sync_integer (payload -> 'chapterCount')
    and private.sync_integer (payload -> 'page')
    and private.sync_integer (payload -> 'pageCount')
    and private.sync_integer (payload -> 'recordedDatetime');
  end case;
end;
$function$;
