create or replace function private.sync_string (value jsonb, max_length integer, min_length integer default 1)
  returns boolean
  language sql
  immutable
  set search_path to ''
  as $function$
  select
    coalesce(jsonb_typeof(value) = 'string'
      and char_length(value #>> '{}') + regexp_count (value #>> '{}', ('[' || chr(65536) || '-' || chr(1114111) || ']')
        collate pg_catalog."C") between min_length and max_length, false);
$function$;

revoke all on function "private"."sync_string" (jsonb, integer, integer) from PUBLIC;
