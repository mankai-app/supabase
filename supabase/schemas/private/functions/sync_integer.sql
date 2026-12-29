create or replace function private.sync_integer (value jsonb)
  returns boolean
  language sql
  immutable
  set search_path to ''
  as $function$
  select
    case when jsonb_typeof(value) = 'number' then
      (value #>> '{}')::numeric between 0 and 9007199254740991
      and trunc((value #>> '{}')::numeric) = (value #>> '{}')::numeric
    else
      false
    end;
$function$;

revoke all on function "private"."sync_integer" (jsonb) from PUBLIC;
