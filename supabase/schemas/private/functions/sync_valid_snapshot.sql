create or replace function private.sync_valid_snapshot (manga jsonb, localized boolean default false)
  returns boolean
  language plpgsql
  immutable
  set search_path to ''
  as $function$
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
$function$;

revoke all on function "private"."sync_valid_snapshot" (jsonb, boolean) from PUBLIC;
