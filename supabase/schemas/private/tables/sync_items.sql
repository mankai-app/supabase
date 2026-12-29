create table "private"."sync_items" (
  "user_id" uuid not null,
  "type" text not null,
  "plugin_id" text not null,
  "item_id" text not null,
  "revision" bigint not null,
  "datetime" bigint not null,
  "deleted" boolean not null,
  "payload" jsonb,
  "hour" bigint not null default '-1'::integer,
  constraint "sync_items_check1" check (((deleted and (payload is null)) or ((not deleted) and (jsonb_typeof(payload) = 'object'::text) and (payload is not null)))),
  constraint "sync_items_check" CHECK (case type
  when 'collection'::text then
    ((plugin_id = ''::text) and ((char_length(item_id) >= 1) and (char_length(item_id) <= 512)) and (hour = '-1'::integer))
  when 'plugin'::text then
    (((char_length(plugin_id) >= 1) and (char_length(plugin_id) <= 512)) and (item_id = ''::text) and (hour = '-1'::integer))
  when 'browsableplugin'::text then
    (((char_length(plugin_id) >= 1) and (char_length(plugin_id) <= 512)) and (item_id = ''::text) and (hour = '-1'::integer))
  when 'readingTime'::text then
    (((char_length(plugin_id) >= 1) and (char_length(plugin_id) <= 512)) and ((char_length(item_id) >= 1) and (char_length(item_id) <= 512)) and ((hour >= 0) and (hour <= '9007199254740991'::bigint)))
  else
    (((char_length(plugin_id) >= 1) and (char_length(plugin_id) <= 512)) and ((char_length(item_id) >= 1) and (char_length(item_id) <= 512)) and (hour = '-1'::integer))
  end),
  constraint "sync_items_datetime_check" check (((datetime >= 0) and (datetime <= '9007199254740991'::bigint))),
  constraint "sync_items_revision_check" check ((revision > 0)),
  constraint "sync_items_type_check" check ((type = any (array['plugin'::text, 'browsableplugin'::text, 'collection'::text, 'savedManga'::text, 'progress'::text, 'readingTime'::text]))),
  constraint "sync_items_user_id_fkey" foreign key (user_id) references private.sync_accounts (user_id) on delete cascade,
  constraint "sync_items_user_id_revision_key" unique (user_id, revision)
);

alter table "private"."sync_items" enable row level security;

alter table "private"."sync_items"
  add column "key_hash" bytea generated always as (private.sync_key_hash (plugin_id, item_id, hour)) stored not null;

alter table "private"."sync_items"
  add constraint "sync_items_pkey" primary key (user_id, TYPE, key_hash);
