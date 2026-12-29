create or replace function private.fetch_manga_snapshots (keys jsonb)
  returns jsonb
  language plpgsql
  stable
  security definer
  set search_path to ''
  as $function$
declare
  owner_id uuid := auth.uid ();
begin
  if owner_id is null then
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
      join private.manga_snapshots snapshot on snapshot.key_hash = private.sync_key_hash (entry.value ->> 'pluginId', entry.value ->> 'mangaId')
    where
      snapshot.user_id = owner_id);
end;
$function$;

revoke all on function "private"."fetch_manga_snapshots" (jsonb) from PUBLIC;

grant execute on function "private"."fetch_manga_snapshots" (jsonb) to "authenticated";
