create or replace function private.sync_valid_chapter (chapter jsonb, snapshot boolean default false)
  returns boolean
  language plpgsql
  immutable
  set search_path to ''
  as $function$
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
$function$;

revoke all on function "private"."sync_valid_chapter" (jsonb, boolean) from PUBLIC;
