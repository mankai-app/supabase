create or replace function private.sync_key_hash (plugin_id text, item_id text)
  returns bytea
  language sql
  immutable strict
  set search_path to ''
  as $function$
  select
    extensions.digest(octet_length(plugin_id)::text || ':' || plugin_id || item_id, 'sha256');
$function$;

create or replace function private.sync_key_hash (plugin_id text, item_id text, hour bigint)
  returns bytea
  language sql
  immutable strict
  set search_path to ''
  as $function$
  select
    case when hour < 0 then
      private.sync_key_hash (plugin_id, item_id)
    else
      extensions.digest(octet_length(plugin_id)::text || ':' || plugin_id || octet_length(item_id)::text || ':' || item_id || hour::text, 'sha256')
    end;
$function$;

revoke all on function "private"."sync_key_hash" (text, text) from PUBLIC;

revoke all on function "private"."sync_key_hash" (text, text, bigint) from PUBLIC;
