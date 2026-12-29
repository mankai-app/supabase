create or replace function private.sync_object (value jsonb, required text[], optional text[] default '{}'::text[])
  returns boolean
  language sql
  immutable
  set search_path to ''
  as $function$
  select
    case when jsonb_typeof(value) = 'object' then
      value ?& required
      and value - (required || optional) = '{}'::jsonb
    else
      false
    end;
$function$;

revoke all on function "private"."sync_object" (jsonb, text[], text[]) from PUBLIC;
