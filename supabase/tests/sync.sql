-- Run with psql against a LOCAL migrated Supabase database. All fixtures and
-- fault-injection DDL are rolled back, including the test Auth users.
\set ON_ERROR_STOP on
begin;
insert into auth.users (id) values
  ('00000000-0000-4000-8000-000000000001'),
  ('00000000-0000-4000-8000-000000000002'),
  ('00000000-0000-4000-8000-000000000003'),
  ('00000000-0000-4000-8000-000000000004');

create function pg_temp.assert_true(condition boolean, label text)
returns void language plpgsql as $$
begin
  if condition is distinct from true then raise exception 'FAILED: %', label; end if;
end;
$$;
create function pg_temp.progress(id text, timestamp_ms bigint, manga text default 'manga')
returns jsonb language sql as $$
  select jsonb_build_object('operationId', id, 'type', 'progress', 'action', 'upsert',
    'datetime', timestamp_ms, 'key', jsonb_build_object('sourceId', 'source', 'mangaId', manga),
    'payload', jsonb_build_object('chapterId', 'chapter', 'chapterTitle', null, 'page', timestamp_ms));
$$;
create function pg_temp.pull(mutations jsonb default '[]', cursor text default null, page_limit integer default 100)
returns jsonb language sql security invoker as $$
  select public.sync(jsonb_build_object('cursor', cursor, 'mutations', mutations, 'limit', page_limit));
$$;

select pg_temp.assert_true(not has_table_privilege('authenticated', 'private.sync_items', 'INSERT'), 'no direct item writes');
select pg_temp.assert_true(not has_table_privilege('authenticated', 'private.sync_accounts', 'SELECT'), 'cursor secrets are private');
select pg_temp.assert_true(not has_function_privilege('anon', 'public.sync(jsonb)', 'EXECUTE'), 'anonymous RPC forbidden');
select pg_temp.assert_true(has_function_privilege('authenticated', 'public.sync(jsonb)', 'EXECUTE'), 'signed-in users can sync');
select pg_temp.assert_true(not has_function_privilege('authenticated', 'private.sync_valid_mutation(jsonb)', 'EXECUTE'), 'helpers are private');
select pg_temp.assert_true((select bool_and(relrowsecurity) from pg_class where oid in
  ('private.sync_items'::regclass, 'private.sync_accounts'::regclass)), 'RLS enabled');

set local role authenticated;
select set_config('request.jwt.claim.sub', '', true);
do $$ begin
  begin
    perform pg_temp.pull();
    raise exception 'Missing identity was accepted';
  exception when invalid_authorization_specification then null;
  end;
end $$;

select set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000001', true);
do $$
declare
  response jsonb;
  cursor text;
  deletion jsonb := jsonb_build_object('operationId', 'delete', 'type', 'progress', 'action', 'delete',
    'datetime', 10, 'key', jsonb_build_object('sourceId', 'source', 'mangaId', 'manga'));
begin
  response := pg_temp.pull(jsonb_build_array(pg_temp.progress('same', 10), pg_temp.progress('same', 10)));
  perform pg_temp.assert_true(response #>> '{results,0,status}' = 'applied' and
    response #>> '{results,1,status}' = 'ignored', 'duplicate ignored within batch');
  perform pg_temp.assert_true(response #>> '{results,1,revision}' = '1', 'duplicates do not allocate revisions');
  cursor := response ->> 'nextCursor';
  response := pg_temp.pull(jsonb_build_array(pg_temp.progress('different', 9), pg_temp.progress('equal', 10)), cursor);
  perform pg_temp.assert_true(response #>> '{results,0,status}' = 'ignored' and
    response #>> '{results,1,status}' = 'ignored', 'older and equal writes ignored');
  perform pg_temp.assert_true(response -> 'changes' = '[]'::jsonb and response ->> 'nextCursor' = cursor, 'retry cursor stable');
  response := pg_temp.pull(jsonb_build_array(deletion, deletion, pg_temp.progress('tie', 10)), cursor);
  perform pg_temp.assert_true(response #>> '{results,0,status}' = 'applied' and
    response #>> '{results,1,status}' = 'ignored' and response #>> '{results,2,status}' = 'ignored', 'deletes win ties');
  perform pg_temp.assert_true(response #>> '{changes,0,action}' = 'delete' and
    not (response #> '{changes,0}' ? 'payload'), 'deletion tombstone has no payload');
  response := pg_temp.pull(jsonb_build_array(pg_temp.progress('same', 11)));
  perform pg_temp.assert_true(response #>> '{results,0,revision}' = '3' and
    response #>> '{changes,0,action}' = 'upsert', 'newer upsert restores and reused ID is accepted');
  perform pg_temp.assert_true(not (response #> '{changes,0}' ? 'operationId'), 'operation IDs not stored in changes');
  begin
    perform pg_temp.pull(jsonb_build_array(pg_temp.progress('tampered', 99)), cursor || 'tamper');
    raise exception 'Tampered cursor accepted';
  exception when invalid_parameter_value then null; end;
  perform pg_temp.assert_true(pg_temp.pull() #>> '{changes,0,datetime}' = '11', 'cursor rejection precedes writes');
  perform set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000002', true);
  perform pg_temp.assert_true(pg_temp.pull() -> 'changes' = '[]'::jsonb, 'accounts are isolated');
  begin
    perform pg_temp.pull(jsonb_build_array(pg_temp.progress('cross-account', 99)), cursor);
    raise exception 'Cross-account cursor accepted';
  exception when invalid_parameter_value then null; end;
  perform pg_temp.assert_true(pg_temp.pull() -> 'changes' = '[]'::jsonb, 'foreign cursor causes no writes');
end $$;

-- Progress clear, stale unseen keys, request ordering, and independent entities.
select set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000002', true);
do $$
declare
  response jsonb;
  clear jsonb := '{"operationId":"clear","type":"progress","action":"clear","datetime":10}';
  plugin jsonb := '{"operationId":"plugin","type":"plugin","action":"upsert","datetime":1,"key":{"sourceId":"source"},"payload":{"url":"https://example.com/plugin"}}';
  library jsonb := '{"operationId":"library","type":"library","action":"upsert","datetime":1,"key":{"sourceId":"source","mangaId":"manga"},"payload":{"updates":true,"latestChapter":{"id":"chapter","title":"Chapter one","locked":false}}}';
begin
  response := pg_temp.pull(jsonb_build_array(plugin, library, pg_temp.progress('old', 5), pg_temp.progress('future', 20, 'future'), clear,
    pg_temp.progress('late', 8, 'unseen'), pg_temp.progress('restore', 11)));
  perform pg_temp.assert_true(response #>> '{results,5,status}' = 'ignored' and
    response #>> '{results,5,current,action}' = 'delete', 'clear rejects old progress for unseen keys');
  perform pg_temp.assert_true(response #>> '{results,6,status}' = 'applied', 'newer progress after clear restores');
  perform pg_temp.assert_true(jsonb_array_length(response -> 'changes') = 5, 'clear removes obsolete progress and preserves newer rows');
  perform pg_temp.assert_true(response #>> '{changes,1,payload,latestChapter,title}' = 'Chapter one', 'library metadata round trips');
  response := pg_temp.pull(jsonb_build_array(clear));
  perform pg_temp.assert_true(response #>> '{results,0,status}' = 'ignored' and
    not (response #> '{results,0}' ? 'current'), 'repeated clear ignored');
  response := pg_temp.pull(jsonb_build_array((plugin || '{"operationId":"remove-plugin","action":"delete","datetime":30}'::jsonb) - 'payload'));
  perform pg_temp.assert_true(jsonb_array_length(response -> 'changes') = 5 and
    response #>> '{changes,0,type}' = 'library', 'plugin deletion retains library and progress');
end $$;

-- Live pagination must never skip undelivered rows after uploads.
select set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000003', true);
do $$
declare response jsonb; cursor text;
begin
  response := pg_temp.pull(jsonb_build_array(pg_temp.progress('one', 1, 'one'), pg_temp.progress('two', 2, 'two'), pg_temp.progress('three', 3, 'three')), null, 1);
  perform pg_temp.assert_true(response #>> '{changes,0,revision}' = '1' and (response ->> 'hasMore')::boolean, 'first page bounded');
  cursor := response ->> 'nextCursor';
  response := pg_temp.pull(jsonb_build_array(pg_temp.progress('two-new', 20, 'two'), pg_temp.progress('four', 4, 'four')), cursor, 1);
  perform pg_temp.assert_true(response #>> '{changes,0,revision}' = '3', 'undelivered update coalesces');
  response := pg_temp.pull('[]', response ->> 'nextCursor', 1);
  perform pg_temp.assert_true(response #>> '{changes,0,revision}' = '4' and
    response #>> '{changes,0,payload,page}' = '20', 'updated current state delivered');
  response := pg_temp.pull('[]', response ->> 'nextCursor', 1);
  perform pg_temp.assert_true(response #>> '{changes,0,revision}' = '5' and not (response ->> 'hasMore')::boolean, 'later write joins live pagination');
  response := pg_temp.pull(jsonb_build_array(pg_temp.progress('one-new', 30, 'one')), response ->> 'nextCursor', 1);
  perform pg_temp.assert_true(response #>> '{changes,0,revision}' = '6', 'delivered row revisited after update');
  response := pg_temp.pull('[]', response ->> 'nextCursor');
  perform pg_temp.assert_true(response -> 'changes' = '[]'::jsonb, 'end of pagination');
  response := pg_temp.pull('[]', null, 1);
  response := pg_temp.pull('[{"operationId":"clear","type":"progress","action":"clear","datetime":25}]', response ->> 'nextCursor', 1);
  perform pg_temp.assert_true(response #>> '{changes,0,revision}' = '6' and (response ->> 'hasMore')::boolean, 'clear preserves newer progress between pages');
  response := pg_temp.pull('[]', response ->> 'nextCursor', 1);
  perform pg_temp.assert_true(response #>> '{changes,0,action}' = 'clear' and not (response ->> 'hasMore')::boolean, 'clear marker delivered after preserved progress');
end $$;

-- Invalid entries are independent and numeric boundaries stay lossless.
select set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000004', true);
do $$
declare response jsonb; invalid jsonb; valid jsonb := pg_temp.progress('valid', 0); entry jsonb;
begin
  invalid := jsonb_build_array(null, true, '[]'::jsonb, '{}'::jsonb,
    valid || '{"datetime":-1}', valid || '{"datetime":0.5}', valid || '{"datetime":9007199254740992}',
    valid || '{"datetime":"123"}', valid || '{"datetime":null}', valid || '{"type":"unknown"}',
    valid || '{"extra":true}', valid || '{"payload":{"chapterId":"chapter","chapterTitle":null,"page":-1}}',
    valid || '{"payload":{"chapterId":"chapter","chapterTitle":null,"page":0.5}}',
    valid || '{"payload":{"chapterId":"chapter","page":0}}',
    valid || '{"key":{"sourceId":"","mangaId":"manga"}}',
    '{"operationId":"bad-clear","type":"progress","action":"clear","datetime":0,"key":{}}',
    '{"operationId":"bad-url","type":"plugin","action":"upsert","datetime":0,"key":{"sourceId":"source"},"payload":{"url":"invalid"}}',
    '{"operationId":"bad-library","type":"library","action":"upsert","datetime":0,"key":{"sourceId":"source","mangaId":"manga"},"payload":{"updates":true,"latestChapter":{"id":"c","title":null}}}',
    '{"operationId":"bad-library","type":"library","action":"upsert","datetime":0,"key":{"sourceId":"source","mangaId":"manga"},"payload":{"updates":true,"latestChapter":{"id":"c","locked":"false"}}}');
  response := pg_temp.pull(invalid || jsonb_build_array(valid));
  for entry in select value from jsonb_array_elements(response -> 'results') with ordinality
    where ordinality <= jsonb_array_length(invalid) loop
    perform pg_temp.assert_true(entry ->> 'status' = 'invalid', 'invalid entry rejected: ' || entry::text);
  end loop;
  perform pg_temp.assert_true(response #>> '{results,-1,status}' = 'applied' and
    response #>> '{changes,0,datetime}' = '0', 'valid neighbor and epoch zero accepted');
  response := pg_temp.pull(jsonb_build_array(pg_temp.progress('maximum', 9007199254740991)), response ->> 'nextCursor');
  perform pg_temp.assert_true(response #>> '{changes,0,datetime}' = '9007199254740991' and
    response #>> '{changes,0,payload,page}' = '9007199254740991', 'safe integer maximum preserved');
  for entry in select value from jsonb_array_elements('[{},null,[],{"cursor":null,"mutations":[],"limit":0},{"cursor":null,"mutations":[],"limit":101},{"cursor":null,"mutations":[],"limit":1.5},{"cursor":null,"mutations":{}},{"cursor":null,"mutations":[],"userId":"other"}]') loop
    begin
      perform public.sync(entry);
      raise exception 'Invalid envelope accepted: %', entry;
    exception when invalid_parameter_value then null; end;
  end loop;
  begin
    perform pg_temp.pull((select jsonb_agg(null::jsonb) from generate_series(1,1001)));
    raise exception 'Oversized batch accepted';
  exception when invalid_parameter_value then null; end;
end $$;

-- Fault injection verifies that both item writes and revisions roll back.
reset role;
create function pg_temp.fail_sync_write() returns trigger language plpgsql as $$
begin
  if new.source_id = 'fail' then raise exception 'Injected write failure'; end if;
  return new;
end;
$$;
create trigger sync_test_failure before insert or update on private.sync_items
for each row execute function pg_temp.fail_sync_write();
set local role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000001', true);
do $$ declare before_state jsonb; after_state jsonb; begin
  before_state := pg_temp.pull();
  begin
    perform pg_temp.pull(jsonb_build_array(pg_temp.progress('would-write', 100),
      pg_temp.progress('fail', 101) || '{"key":{"sourceId":"fail","mangaId":"manga"}}'));
    raise exception 'Injected failure did not run';
  exception when raise_exception then
    if sqlerrm <> 'Injected write failure' then raise; end if;
  end;
  after_state := pg_temp.pull();
  perform pg_temp.assert_true(before_state = after_state, 'entire batch and revision rolled back');
end $$;
reset role;
drop trigger sync_test_failure on private.sync_items;

-- A full-sized mixed batch exercises all entity types and multiple pull pages.
set local role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000003', true);
do $$
declare response jsonb; mutations jsonb; count_items integer := 0; begin
  select jsonb_agg(case n % 3
    when 0 then jsonb_build_object('operationId', n::text, 'type', 'plugin', 'action', 'upsert', 'datetime', 1000+n,
      'key', jsonb_build_object('sourceId', 'bulk-' || n), 'payload', jsonb_build_object('url', 'https://example.com/' || n))
    when 1 then jsonb_build_object('operationId', n::text, 'type', 'library', 'action', 'upsert', 'datetime', 1000+n,
      'key', jsonb_build_object('sourceId', 'bulk-' || n, 'mangaId', 'manga'),
      'payload', jsonb_build_object('updates', true, 'latestChapter', jsonb_build_object('id', n::text)))
    else pg_temp.progress(n::text, 1000+n, 'bulk-' || n) end order by n) into mutations from generate_series(1,1000) n;
  response := pg_temp.pull(mutations);
  perform pg_temp.assert_true(jsonb_array_length(response -> 'results') = 1000, '1000 mutations accepted');
  perform pg_temp.assert_true(not exists(select 1 from jsonb_array_elements(response -> 'results') r
    where r ->> 'status' <> 'applied'), 'all bulk entries applied');
  loop
    count_items := count_items + jsonb_array_length(response -> 'changes');
    exit when not (response ->> 'hasMore')::boolean;
    response := pg_temp.pull('[]', response ->> 'nextCursor');
  end loop;
  perform pg_temp.assert_true(count_items = 1002, 'bulk pagination delivers all rows and clear marker');
end $$;
reset role;

-- Auth deletion cascades into account state and entity rows.
delete from auth.users where id = '00000000-0000-4000-8000-000000000001';
select pg_temp.assert_true(not exists(select 1 from private.sync_accounts where user_id =
  '00000000-0000-4000-8000-000000000001'), 'Auth deletion removes account state');
select pg_temp.assert_true(not exists(select 1 from private.sync_items where user_id =
  '00000000-0000-4000-8000-000000000001'), 'Auth deletion removes items');
rollback;
\echo All sync database checks passed.
