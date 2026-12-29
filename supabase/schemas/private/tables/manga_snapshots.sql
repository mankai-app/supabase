create table "private"."manga_snapshots" (
  "plugin_id" text not null,
  "manga_id" text not null
);

alter table "private"."manga_snapshots" enable row level security;

alter table "private"."manga_snapshots"
  add column "key_hash" bytea generated always as (private.sync_key_hash (plugin_id, manga_id)) stored not null;

alter table "private"."manga_snapshots"
  add column "data" jsonb not null;

alter table "private"."manga_snapshots"
  add column "user_id" uuid not null;

alter table "private"."manga_snapshots"
  add constraint "manga_snapshots_check" check (((jsonb_typeof(data) = 'object'::text) and (data ? 'id'::text) and ((data -> 'id'::text) = to_jsonb (manga_id))));

alter table "private"."manga_snapshots"
  add constraint "manga_snapshots_user_id_fkey" foreign key (user_id) references auth.users (id) on delete cascade;

alter table "private"."manga_snapshots"
  add constraint "manga_snapshots_pkey" primary key (user_id, key_hash);
