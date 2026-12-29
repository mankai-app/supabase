create table "private"."sync_accounts" (
  "user_id" uuid not null,
  "revision" bigint not null default 0,
  "cursor_secret" bytea not null default extensions.gen_random_bytes(32),
  "progress_clear_datetime" bigint,
  "progress_clear_revision" bigint,
  "reading_time_clear_datetime" bigint,
  "reading_time_clear_revision" bigint,
  constraint "sync_accounts_check1" check (((progress_clear_revision > 0) and (progress_clear_revision <= revision))),
  constraint "sync_accounts_check2" check (((reading_time_clear_datetime is null) = (reading_time_clear_revision is null))),
  constraint "sync_accounts_check3" check (((reading_time_clear_revision > 0) and (reading_time_clear_revision <= revision))),
  constraint "sync_accounts_check" check (((progress_clear_datetime is null) = (progress_clear_revision is null))),
  constraint "sync_accounts_cursor_secret_check" check ((octet_length(cursor_secret) = 32)),
  constraint "sync_accounts_pkey" primary key (user_id),
  constraint "sync_accounts_progress_clear_datetime_check" check (((progress_clear_datetime >= 0) and (progress_clear_datetime <= '9007199254740991'::bigint))),
  constraint "sync_accounts_reading_time_clear_datetime_check" check (((reading_time_clear_datetime >= 0) and (reading_time_clear_datetime <= '9007199254740991'::bigint))),
  constraint "sync_accounts_revision_check" check ((revision >= 0)),
  constraint "sync_accounts_user_id_fkey" foreign key (user_id) references auth.users (id) on delete cascade
);

alter table "private"."sync_accounts" enable row level security;
