-- Legacy snapshots have no owner. Clear them before enforcing account ownership.
truncate table private.manga_snapshots;

alter table private.manga_snapshots
  drop constraint manga_snapshots_pkey,
  add column user_id uuid not null references auth.users (id) on delete cascade,
  add primary key (user_id, key_hash);

create or replace function private.update_manga_snapshots (snapshots jsonb)
  returns void
  language plpgsql
  security definer
  set search_path = ''
  as $$
declare
  owner_id uuid := auth.uid ();
begin
  if owner_id is null then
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
  insert into private.manga_snapshots (user_id, plugin_id, manga_id, data)
  select distinct on (plugin_id, manga_id)
    owner_id,
    entry.value ->> 'pluginId' as plugin_id,
    entry.value #>> '{manga,id}' as manga_id,
    entry.value -> 'manga'
  from
    jsonb_array_elements(snapshots)
  with ordinality as entry (value, position)
order by
  plugin_id, manga_id, entry.position desc
on conflict (user_id, key_hash)
  do update set
    data = excluded.data;
end;
$$;

create or replace function private.fetch_manga_snapshots (keys jsonb)
  returns jsonb
  language plpgsql
  stable
  security definer
  set search_path = ''
  as $$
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
$$;
