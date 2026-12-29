create or replace function private.sync_change (item private.sync_items)
  returns jsonb
  language sql
  immutable
  set search_path to ''
  as $function$
  select
    jsonb_build_object('type', item.type, 'action', case when item.deleted then
        'delete'
      else
        'upsert'
      end, 'key', case when item.type = 'collection' then
        jsonb_build_object('id', item.item_id)
      when item.type in ('plugin', 'browsableplugin') then
        jsonb_build_object('pluginId', item.plugin_id)
      when item.type = 'readingTime' then
        jsonb_build_object('pluginId', item.plugin_id, 'mangaId', item.item_id, 'hour', item.hour)
      else
        jsonb_build_object('pluginId', item.plugin_id, 'mangaId', item.item_id)
      end, 'datetime', item.datetime, 'revision', item.revision::text) || case when item.deleted then
      '{}'::jsonb
    else
      jsonb_build_object('payload', item.payload)
    end;
$function$;

revoke all on function "private"."sync_change" (private.sync_items) from PUBLIC;
