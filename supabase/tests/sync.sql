-- Run with psql against a LOCAL migrated Supabase database. All fixtures and
-- fault-injection DDL are rolled back, including the test Auth users.
\set ON_ERROR_STOP on
begin;
insert into auth.users (id)
values
  ('00000000-0000-4000-8000-000000000001'),
  ('00000000-0000-4000-8000-000000000002'),
  ('00000000-0000-4000-8000-000000000003'),
  ('00000000-0000-4000-8000-000000000004'),
  ('00000000-0000-4000-8000-000000000005'),
  ('00000000-0000-4000-8000-000000000006'),
  ('00000000-0000-4000-8000-000000000007');
create function pg_temp.assert_true (condition boolean, label text)
  returns void
  language plpgsql
  as $$
begin
  if condition is distinct from true then
    raise exception 'FAILED: %', label;
  end if;
end;
$$;
create function pg_temp.progress (id text, timestamp_ms bigint, manga text default 'manga')
  returns jsonb
  language sql
  as $$
  select
    jsonb_build_object('operationId', id, 'type', 'progress', 'action', 'upsert', 'datetime', timestamp_ms, 'key', jsonb_build_object('pluginId', 'source', 'mangaId', manga), 'payload', jsonb_build_object('chapterId', 'chapter', 'chapterTitle', null, 'page', timestamp_ms));
$$;
create function pg_temp.pull (mutations jsonb default '[]', cursor text default null, page_limit integer default 100)
  returns jsonb
  language sql
  security invoker
  as $$
  select
    public.sync (jsonb_build_object('cursor', cursor, 'mutations', mutations, 'limit', page_limit));
$$;
select
  pg_temp.assert_true (not has_table_privilege('authenticated', 'private.sync_items', 'INSERT'), 'no direct item writes');
select
  pg_temp.assert_true (not has_table_privilege('authenticated', 'private.sync_accounts', 'SELECT'), 'cursor secrets are private');
select
  pg_temp.assert_true (not has_function_privilege('anon', 'public.sync(jsonb)', 'EXECUTE'), 'anonymous RPC forbidden');
select
  pg_temp.assert_true (has_function_privilege('authenticated', 'public.sync(jsonb)', 'EXECUTE'), 'signed-in users can sync');
select
  pg_temp.assert_true (not has_function_privilege('authenticated', 'private.sync_valid_mutation(jsonb)', 'EXECUTE'), 'helpers are private');
select
  pg_temp.assert_true ((
    select
      bool_and(relrowsecurity)
    from pg_class
    where
      oid in ('private.sync_items'::regclass, 'private.sync_accounts'::regclass, 'private.manga_snapshots'::regclass)), 'RLS enabled');
set local role authenticated;
select
  set_config('request.jwt.claim.sub', '', true);
do $$
begin
  begin
    perform
      pg_temp.pull ();
    raise exception 'Missing identity was accepted';
  exception
    when invalid_authorization_specification then
      null;
  end;
end
$$;
select
  set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000001', true);
do $$
declare
  response jsonb;
  cursor text;
  deletion jsonb := jsonb_build_object('operationId', 'delete', 'type', 'progress', 'action', 'delete', 'datetime', 10, 'key', jsonb_build_object('pluginId', 'source', 'mangaId', 'manga'));
begin
  response := pg_temp.pull (jsonb_build_array(pg_temp.progress ('same', 10), pg_temp.progress ('same', 10)));
  perform
    pg_temp.assert_true (response #>> '{results,0,status}' = 'applied'
      and response #>> '{results,1,status}' = 'ignored', 'duplicate ignored within batch');
  perform
    pg_temp.assert_true (response #>> '{results,1,revision}' = '1', 'duplicates do not allocate revisions');
  cursor := response ->> 'nextCursor';
  response := pg_temp.pull (jsonb_build_array(pg_temp.progress ('different', 9), pg_temp.progress ('equal', 10)), cursor);
  perform
    pg_temp.assert_true (response #>> '{results,0,status}' = 'ignored'
      and response #>> '{results,1,status}' = 'ignored', 'older and equal writes ignored');
  perform
    pg_temp.assert_true (response -> 'changes' = '[]'::jsonb
      and response ->> 'nextCursor' = cursor, 'retry cursor stable');
  response := pg_temp.pull (jsonb_build_array(deletion, deletion, pg_temp.progress ('tie', 10)), cursor);
  perform
    pg_temp.assert_true (response #>> '{results,0,status}' = 'applied'
      and response #>> '{results,1,status}' = 'ignored'
      and response #>> '{results,2,status}' = 'ignored', 'deletes win ties');
  perform
    pg_temp.assert_true (response #>> '{changes,0,action}' = 'delete'
      and not (response #> '{changes,0}' ? 'payload'), 'deletion tombstone has no payload');
  response := pg_temp.pull (jsonb_build_array(pg_temp.progress ('same', 11)));
  perform
    pg_temp.assert_true (response #>> '{results,0,revision}' = '3'
      and response #>> '{changes,0,action}' = 'upsert', 'newer upsert restores and reused ID is accepted');
  perform
    pg_temp.assert_true (not (response #> '{changes,0}' ? 'operationId'), 'operation IDs not stored in changes');
  begin
    perform
      pg_temp.pull (jsonb_build_array(pg_temp.progress ('tampered', 99)), cursor || 'tamper');
    raise exception 'Tampered cursor accepted';
  exception
    when invalid_parameter_value then
      null;
  end;
  perform
    pg_temp.assert_true (pg_temp.pull () #>> '{changes,0,datetime}' = '11', 'cursor rejection precedes writes');
    perform
      set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000002', true);
      perform
        pg_temp.assert_true (pg_temp.pull () -> 'changes' = '[]'::jsonb, 'accounts are isolated');
        begin
          perform
            pg_temp.pull (jsonb_build_array(pg_temp.progress ('cross-account', 99)), cursor);
            raise exception 'Cross-account cursor accepted';
        exception
          when invalid_parameter_value then
            null;
        end;
        perform
          pg_temp.assert_true (pg_temp.pull () -> 'changes' = '[]'::jsonb, 'foreign cursor causes no writes');
end
$$;
-- Progress clear, stale unseen keys, request ordering, and independent entities.
select
  set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000002', true);
do $$
declare
  response jsonb;
  clear jsonb := '{"operationId":"clear","type":"progress","action":"clear","datetime":10}';
  plugin jsonb := '{"operationId":"plugin","type":"plugin","action":"upsert","datetime":1,"key":{"pluginId":"source"},"payload":{"url":"https://example.com/plugin","type":"js"}}';
  saved_manga jsonb := '{"operationId":"saved_manga","type":"savedManga","action":"upsert","datetime":1,"key":{"pluginId":"source","mangaId":"manga"},"payload":{"updates":true,"latestChapter":{"id":"chapter","title":"Chapter one","locked":false}}}';
begin
  response := pg_temp.pull (jsonb_build_array(plugin, saved_manga, pg_temp.progress ('old', 5), pg_temp.progress ('future', 20, 'future'), clear, pg_temp.progress ('late', 8, 'unseen'), pg_temp.progress ('restore', 11)));
  perform
    pg_temp.assert_true (response #>> '{results,5,status}' = 'ignored'
      and response #>> '{results,5,current,action}' = 'delete', 'clear rejects old progress for unseen keys');
  perform
    pg_temp.assert_true (response #>> '{results,6,status}' = 'applied', 'newer progress after clear restores');
  perform
    pg_temp.assert_true (jsonb_array_length(response -> 'changes') = 5, 'clear removes obsolete progress and preserves newer rows');
  perform
    pg_temp.assert_true (response #>> '{changes,1,payload,latestChapter,title}' = 'Chapter one', 'saved manga metadata round trips');
  response := pg_temp.pull (jsonb_build_array(clear));
  perform
    pg_temp.assert_true (response #>> '{results,0,status}' = 'ignored'
      and not (response #> '{results,0}' ? 'current'), 'repeated clear ignored');
  response := pg_temp.pull (jsonb_build_array((plugin || '{"operationId":"remove-plugin","action":"delete","datetime":30}'::jsonb) - 'payload'));
  perform
    pg_temp.assert_true (jsonb_array_length(response -> 'changes') = 5
      and response #>> '{changes,0,type}' = 'savedManga', 'plugin deletion retains saved manga and progress');
end
$$;
-- Live pagination must never skip undelivered rows after uploads.
select
  set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000003', true);
do $$
declare
  response jsonb;
  cursor text;
begin
  response := pg_temp.pull (jsonb_build_array(pg_temp.progress ('one', 1, 'one'), pg_temp.progress ('two', 2, 'two'), pg_temp.progress ('three', 3, 'three')), null, 1);
  perform
    pg_temp.assert_true (response #>> '{changes,0,revision}' = '1'
      and (response ->> 'hasMore')::boolean, 'first page bounded');
  cursor := response ->> 'nextCursor';
  response := pg_temp.pull (jsonb_build_array(pg_temp.progress ('two-new', 20, 'two'), pg_temp.progress ('four', 4, 'four')), cursor, 1);
  perform
    pg_temp.assert_true (response #>> '{changes,0,revision}' = '3', 'undelivered update coalesces');
  response := pg_temp.pull ('[]', response ->> 'nextCursor', 1);
  perform
    pg_temp.assert_true (response #>> '{changes,0,revision}' = '4'
      and response #>> '{changes,0,payload,page}' = '20', 'updated current state delivered');
  response := pg_temp.pull ('[]', response ->> 'nextCursor', 1);
  perform
    pg_temp.assert_true (response #>> '{changes,0,revision}' = '5'
      and not (response ->> 'hasMore')::boolean, 'later write joins live pagination');
  response := pg_temp.pull (jsonb_build_array(pg_temp.progress ('one-new', 30, 'one')), response ->> 'nextCursor', 1);
  perform
    pg_temp.assert_true (response #>> '{changes,0,revision}' = '6', 'delivered row revisited after update');
  response := pg_temp.pull ('[]', response ->> 'nextCursor');
  perform
    pg_temp.assert_true (response -> 'changes' = '[]'::jsonb, 'end of pagination');
  response := pg_temp.pull ('[]', null, 1);
  response := pg_temp.pull ('[{"operationId":"clear","type":"progress","action":"clear","datetime":25}]', response ->> 'nextCursor', 1);
  perform
    pg_temp.assert_true (response #>> '{changes,0,revision}' = '6'
      and (response ->> 'hasMore')::boolean, 'clear preserves newer progress between pages');
  response := pg_temp.pull ('[]', response ->> 'nextCursor', 1);
  perform
    pg_temp.assert_true (response #>> '{changes,0,action}' = 'clear'
      and not (response ->> 'hasMore')::boolean, 'clear marker delivered after preserved progress');
end
$$;
-- Invalid entries are independent and numeric boundaries stay lossless.
select
  set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000004', true);
do $$
declare
  response jsonb;
  invalid jsonb;
  valid jsonb := pg_temp.progress ('valid', 0);
  entry jsonb;
begin
  invalid := jsonb_build_array(null, true, '[]'::jsonb, '{}'::jsonb, valid || '{"datetime":-1}', valid || '{"datetime":0.5}', valid || '{"datetime":9007199254740992}', valid || '{"datetime":"123"}', valid || '{"datetime":null}', valid || '{"type":"unknown"}', valid || '{"extra":true}', valid || '{"payload":{"chapterId":"chapter","chapterTitle":null,"page":-1}}', valid || '{"payload":{"chapterId":"chapter","chapterTitle":null,"page":0.5}}', valid || '{"payload":{"chapterId":"chapter","page":0}}', valid || '{"key":{"pluginId":"","mangaId":"manga"}}', '{"operationId":"bad-clear","type":"progress","action":"clear","datetime":0,"key":{}}', '{"operationId":"bad-url","type":"plugin","action":"upsert","datetime":0,"key":{"pluginId":"source"},"payload":{"url":"invalid","type":"js"}}', '{"operationId":"bad-saved_manga","type":"savedManga","action":"upsert","datetime":0,"key":{"pluginId":"source","mangaId":"manga"},"payload":{"updates":true,"latestChapter":{"id":"c","title":null}}}', '{"operationId":"bad-saved_manga","type":"savedManga","action":"upsert","datetime":0,"key":{"pluginId":"source","mangaId":"manga"},"payload":{"updates":true,"latestChapter":{"id":"c","locked":"false"}}}');
  response := pg_temp.pull (invalid || jsonb_build_array(valid));
  for entry in
  select
    value
  from
    jsonb_array_elements(response -> 'results')
  with ordinality
where
  ordinality <= jsonb_array_length(invalid)
  loop
    perform
      pg_temp.assert_true (entry ->> 'status' = 'invalid', 'invalid entry rejected: ' || entry::text);
  end loop;
  perform
    pg_temp.assert_true (response #>> '{results,-1,status}' = 'applied'
      and response #>> '{changes,0,datetime}' = '0', 'valid neighbor and epoch zero accepted');
  response := pg_temp.pull (jsonb_build_array(pg_temp.progress ('maximum', 9007199254740991)), response ->> 'nextCursor');
  perform
    pg_temp.assert_true (response #>> '{changes,0,datetime}' = '9007199254740991'
      and response #>> '{changes,0,payload,page}' = '9007199254740991', 'safe integer maximum preserved');
  for entry in
  select
    value
  from
    jsonb_array_elements('[{},null,[],{"cursor":null,"mutations":[],"limit":0},{"cursor":null,"mutations":[],"limit":101},{"cursor":null,"mutations":[],"limit":1.5},{"cursor":null,"mutations":{}},{"cursor":null,"mutations":[],"userId":"other"}]')
    loop
      begin
        perform
          public.sync (entry);
        raise exception 'Invalid envelope accepted: %', entry;
      exception
        when invalid_parameter_value then
          null;
      end;
  end loop;
  begin
    perform
      pg_temp.pull ((
        select
          jsonb_agg(null::jsonb)
        from generate_series(1, 1001)));
      raise exception 'Oversized batch accepted';
  exception
    when invalid_parameter_value then
      null;
  end;
end
$$;
-- Both plugin kinds enforce their v3 payloads and preserve it through conflicts and tombstones.
do $$
declare
  kind text;
  data_key text;
  original_data text;
  updated_data text;
  max_data text;
  mutation jsonb;
  updated jsonb;
  deletion jsonb;
  invalid jsonb;
  entry jsonb;
  response jsonb;
  cursor text;
begin
  foreach kind in array array['plugin', 'browsableplugin'] loop
    perform
      set_config('request.jwt.claim.sub', case when kind = 'plugin' then
          '00000000-0000-4000-8000-000000000005'
        else
          '00000000-0000-4000-8000-000000000006'
        end, true);
    data_key := case when kind = 'plugin' then
      'url'
    else
      'data'
    end;
    original_data := case when kind = 'plugin' then
      'https://example.com/plugin'
    else
      '{"feeds":["popular"]}'
    end;
    updated_data := case when kind = 'plugin' then
      'https://example.com/updated'
    else
      'updated data'
    end;
    max_data := case when kind = 'plugin' then
      'https://example.com/' || repeat('x', 16364)
    else
      repeat('x', 16384)
    end;
    mutation := jsonb_build_object('operationId', 'original', 'type', kind, 'action', 'upsert', 'datetime', 1, 'key', jsonb_build_object('pluginId', 'source'), 'payload', jsonb_build_object(data_key, original_data, 'type', 'js'));
    invalid := jsonb_build_array(mutation #- '{payload,type}', mutation #- array['payload', data_key], jsonb_set(mutation, array['payload', data_key], '[]'), mutation || '{"key":{"pluginId":"source","mangaId":"extra"}}', mutation || '{"key":{"sourceId":"source"}}', mutation || '{"key":{"pluginId":""}}', mutation || '{"action":"clear"}', mutation || '{"payload":null}', jsonb_set(mutation, '{payload,extra}', 'true'), jsonb_set(mutation, '{payload,type}', to_jsonb (repeat('x', 65))), jsonb_set(mutation, array['payload', data_key], to_jsonb (max_data || 'x')));
    for entry in
    select
      value
    from
      jsonb_array_elements('[null,1,true,{},[]]')
      loop
        invalid := invalid || jsonb_build_array(jsonb_set(mutation, '{payload,type}', entry));
      end loop;
    response := pg_temp.pull (invalid || jsonb_build_array(mutation));
    for entry in
    select
      value
    from
      jsonb_array_elements(response -> 'results')
  with ordinality
where
  ordinality <= jsonb_array_length(invalid)
  loop
    perform
      pg_temp.assert_true (entry ->> 'status' = 'invalid', kind || ' rejects invalid payload or key: ' || entry::text);
  end loop;
    perform
      pg_temp.assert_true (response #>> '{results,-1,status}' = 'applied'
        and response #>> '{results,-1,revision}' = '1'
        and jsonb_array_length(response -> 'changes') = 1, kind || ' invalid entries do not disrupt valid neighbors or allocate revisions');
    perform
      pg_temp.assert_true (response #> '{changes,0,key}' = mutation -> 'key'
        and response #> '{changes,0,payload}' = mutation -> 'payload', kind || ' source-only key and typed payload round trip');
    cursor := response ->> 'nextCursor';
    updated := jsonb_set(mutation || '{"operationId":"updated","datetime":2}', '{payload}', jsonb_build_object(data_key, updated_data, 'type', 'custom'));
    response := pg_temp.pull (jsonb_build_array(updated, mutation), cursor);
    perform
      pg_temp.assert_true (response #>> '{results,0,status}' = 'applied'
        and response #>> '{results,1,status}' = 'ignored'
        and response #>> '{results,1,revision}' = '2'
        and response #> '{results,1,current,payload}' = updated -> 'payload'
        and response #> '{changes,0,payload}' = updated -> 'payload', kind || ' conflict returns current typed payload');
    cursor := response ->> 'nextCursor';
    deletion := (updated || '{"operationId":"delete","action":"delete"}') - 'payload';
    response := pg_temp.pull (jsonb_build_array(deletion, updated, deletion), cursor);
    perform
      pg_temp.assert_true (response #>> '{results,0,status}' = 'applied'
        and response #>> '{results,1,status}' = 'ignored'
        and response #>> '{results,2,status}' = 'ignored'
        and response #>> '{results,1,current,action}' = 'delete'
        and response #>> '{changes,0,revision}' = '3'
        and not (response #> '{changes,0}' ? 'payload')
        and response #> '{changes,0,key}' = mutation -> 'key', kind || ' deletion wins ties and emits a source-only tombstone');
    response := pg_temp.pull (jsonb_build_array(updated || '{"datetime":3}'), response ->> 'nextCursor');
    perform
      pg_temp.assert_true (response #>> '{changes,0,action}' = 'upsert'
        and response #>> '{changes,0,revision}' = '4'
        and response #> '{changes,0,payload}' = updated -> 'payload', kind || ' newer upsert restores typed payload');
    response := pg_temp.pull (jsonb_build_array(mutation || jsonb_build_object('key', jsonb_build_object('pluginId', 'empty-type'), 'payload', jsonb_build_object(data_key, case when kind = 'plugin' then
              original_data
            else
              '' end, 'type', '')), mutation || jsonb_build_object('key', jsonb_build_object('pluginId', 'maximum-type'), 'payload', jsonb_build_object(data_key, max_data, 'type', repeat('x', 64)))));
    perform
      pg_temp.assert_true (response #>> '{results,0,status}' = 'applied'
        and response #>> '{results,1,status}' = 'applied', kind || ' string bounds accepted');
      perform
        set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000007', true);
        perform
          pg_temp.assert_true (pg_temp.pull () -> 'changes' = '[]'::jsonb, kind || ' rows are isolated by account');
            end loop;
end
$$;
-- Identical source IDs in different plugin kinds share pagination without sharing state.
select
  set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000007', true);
do $$
declare
  response jsonb;
  kind text;
  mutation jsonb;
begin
  mutation := '{"operationId":"plugin","type":"plugin","action":"upsert","datetime":1,"key":{"pluginId":"source"},"payload":{"url":"https://example.com/plugin","type":"js"}}';
  response := pg_temp.pull (jsonb_build_array(mutation, mutation || '{"operationId":"browsable","type":"browsableplugin","payload":{"data":"custom feed","type":"custom"}}', pg_temp.progress ('progress', 1), '{"operationId":"saved_manga","type":"savedManga","action":"upsert","datetime":1,"key":{"pluginId":"source","mangaId":"manga"},"payload":{"updates":true,"latestChapter":{"id":"chapter"}}}'::jsonb), null, 1);
  foreach kind in array array['plugin', 'browsableplugin', 'progress', 'savedManga'] loop
    perform
      pg_temp.assert_true (jsonb_array_length(response -> 'changes') = 1
        and response #>> '{changes,0,type}' = kind
        and (response ->> 'hasMore')::boolean = (kind <> 'savedManga'), kind || ' delivered in the global revision order');
    response := pg_temp.pull ('[]', response ->> 'nextCursor', 1);
  end loop;
  response := pg_temp.pull ('[{"operationId":"delete","type":"browsableplugin","action":"delete","datetime":2,"key":{"pluginId":"source"}}]');
  perform
    pg_temp.assert_true (jsonb_array_length(response -> 'changes') = 4
      and response #>> '{changes,0,type}' = 'plugin'
      and response #>> '{changes,0,action}' = 'upsert'
      and response #>> '{changes,-1,type}' = 'browsableplugin'
      and response #>> '{changes,-1,action}' = 'delete', 'browsable deletion preserves plugin, progress, and saved manga');
  response := pg_temp.pull ('[{"operationId":"clear","type":"progress","action":"clear","datetime":3}]');
  perform
    pg_temp.assert_true (jsonb_array_length(response -> 'changes') = 4
      and response #>> '{changes,0,type}' = 'plugin'
      and response #>> '{changes,1,type}' = 'savedManga'
      and response #>> '{changes,2,type}' = 'browsableplugin'
      and response #>> '{changes,3,action}' = 'clear', 'progress clear preserves both plugin kinds and saved manga');
end
$$;
-- Titles now have the same 1024-character bound as the upstream protocol, including empty strings.
do $$
declare
  response jsonb;
  saved_manga jsonb;
  progress jsonb;
begin
  saved_manga := '{"operationId":"title","type":"savedManga","action":"upsert","datetime":10,"key":{"pluginId":"source","mangaId":"title"},"payload":{"updates":true,"latestChapter":{"id":"chapter"}}}';
  progress := pg_temp.progress ('title', 10, 'title');
  response := pg_temp.pull (jsonb_build_array(jsonb_set(saved_manga, '{payload,latestChapter,title}', to_jsonb (repeat('x', 1025))), jsonb_set(progress, '{payload,chapterTitle}', to_jsonb (repeat('x', 1025))), jsonb_set(saved_manga, '{payload,latestChapter,title}', to_jsonb (repeat('x', 1024))), jsonb_set(progress, '{payload,chapterTitle}', to_jsonb (repeat('x', 1024)))));
  perform
    pg_temp.assert_true (response #>> '{results,0,status}' = 'invalid'
      and response #>> '{results,1,status}' = 'invalid'
      and response #>> '{results,2,status}' = 'applied'
      and response #>> '{results,3,status}' = 'applied', 'title length bounds enforced per mutation');
  response := pg_temp.pull (jsonb_build_array(jsonb_set(saved_manga || '{"datetime":11}', '{payload,latestChapter,title}', '""'), jsonb_set(progress || '{"datetime":11}', '{payload,chapterTitle}', '""')));
  perform
    pg_temp.assert_true (response #>> '{results,0,status}' = 'applied'
      and response #>> '{results,1,status}' = 'applied', 'empty titles accepted');
end
$$;
-- Collections have account-wide keys. Saved manga can refer to them and emit null when ungrouped.
do $$
declare
  response jsonb;
  collection jsonb := '{"operationId":"add-collection","type":"collection","action":"upsert","datetime":30,"key":{"id":"favorites"},"payload":{"name":"Favorites","icon":"star","color":"#ff5500","isPrivate":true}}';
  minimal_collection jsonb := '{"operationId":"minimal-collection","type":"collection","action":"upsert","datetime":30,"key":{"id":"minimal"},"payload":{}}';
  partial_collection jsonb := jsonb_build_object('operationId', 'partial-collection', 'type', 'collection', 'action', 'upsert', 'datetime', 30, 'key', jsonb_build_object('id', 'partial'), 'payload', jsonb_build_object('color', repeat('x', 64), 'isPrivate', false));
  empty_color_collection jsonb := '{"operationId":"empty-color-collection","type":"collection","action":"upsert","datetime":30,"key":{"id":"empty-color"},"payload":{"color":""}}';
  saved jsonb := '{"operationId":"favorite","type":"savedManga","action":"upsert","datetime":30,"key":{"pluginId":"source","mangaId":"favorite"},"payload":{"updates":true,"latestChapter":{"id":"chapter"},"collectionId":"favorites"}}';
  ungrouped jsonb := saved #- '{payload,collectionId}';
begin
  response := pg_temp.pull (jsonb_build_array(collection, saved, jsonb_set(ungrouped, '{key,mangaId}', '"ungrouped"'), minimal_collection, partial_collection, empty_color_collection), pg_temp.pull () ->> 'nextCursor');
  perform
    pg_temp.assert_true (response #> '{changes,0,key}' = '{"id":"favorites"}'::jsonb
      and response #> '{changes,0,payload}' = collection -> 'payload'
      and response #> '{changes,1,payload}' = saved -> 'payload'
      and response #> '{changes,2,payload,collectionId}' = 'null'::jsonb
      and response #> '{changes,3,payload}' = '{}'::jsonb
      and response #> '{changes,4,payload}' = partial_collection -> 'payload'
      and response #> '{changes,5,payload}' = empty_color_collection -> 'payload', 'collection keys, optional metadata, and saved manga memberships round trip');
  response := pg_temp.pull (jsonb_build_array(collection || '{"key":{}}', collection || '{"key":{"id":""}}', collection || '{"key":{"id":"favorites","pluginId":"source"}}', collection || '{"payload":null}', jsonb_set(collection, '{payload,extra}', 'true'), jsonb_set(collection, '{payload,name}', 'null'), jsonb_set(collection, '{payload,icon}', 'null'), jsonb_set(collection, '{payload,color}', 'null'), jsonb_set(collection, '{payload,isPrivate}', 'null'), jsonb_set(collection, '{payload,name}', to_jsonb (repeat('x', 1025))), jsonb_set(collection, '{payload,icon}', to_jsonb (repeat('x', 16385))), jsonb_set(collection, '{payload,color}', to_jsonb (repeat('x', 65))), jsonb_set(collection, '{payload,color}', to_jsonb (repeat('🌸', 33))), jsonb_set(collection, '{payload,color}', '123'), jsonb_set(collection, '{payload,isPrivate}', '"true"'), jsonb_set(collection, '{payload,isPrivate}', '1'), jsonb_set(saved, '{payload,collectionId}', '""'), jsonb_set(saved, '{payload,collectionId}', 'true'), jsonb_set(saved, '{payload,collectionId}', to_jsonb (repeat('🌸', 257)))));
  perform
    pg_temp.assert_true (not exists (
        select
        from jsonb_array_elements(response -> 'results') entry
      where
        entry ->> 'status' <> 'invalid'), 'collection keys, optional fields, membership, and string bounds are validated');
  response := pg_temp.pull (jsonb_build_array((collection || '{"action":"delete"}') - 'payload', collection, jsonb_set(ungrouped || '{"datetime":31}', '{payload,collectionId}', 'null'), ungrouped), pg_temp.pull () ->> 'nextCursor');
  perform
    pg_temp.assert_true (response #>> '{changes,0,action}' = 'delete'
      and response #> '{changes,0,key}' = collection -> 'key'
      and response #> '{results,1,current,key}' = collection -> 'key'
      and response #> '{results,3,current,payload,collectionId}' = 'null'::jsonb, 'collection tombstones and saved manga conflicts use v3 keys and payloads');
end
$$;
-- Both IDs can use the full length allowed by the protocol.
do $$
declare
  plugin_id text;
  manga_id text;
  mutation jsonb;
  snapshot jsonb;
  key jsonb;
  response jsonb;
begin
  select
    string_agg(chr(19968 + get_byte(decode(md5(n::text), 'hex'), 0) * 16 + n % 16), '' order by n),
    string_agg(chr(24576 + get_byte(decode(md5(n::text), 'hex'), 1) * 16 + n % 16), '' order by n)
  into
    plugin_id,
    manga_id
  from
    generate_series(1, 512) n;
  key := jsonb_build_object('pluginId', plugin_id, 'mangaId', manga_id);
  mutation := pg_temp.progress ('wide-keys', 100) || jsonb_build_object('key', key);
  response := pg_temp.pull (jsonb_build_array(mutation, mutation), pg_temp.pull () ->> 'nextCursor');
  perform
    pg_temp.assert_true (response #> '{changes,0,key}' = key
      and response #>> '{results,1,status}' = 'ignored', 'maximum multibyte sync keys round trip and conflict');
  snapshot := jsonb_build_object('pluginId', plugin_id, 'manga', jsonb_build_object('id', manga_id));
  perform
    public.update_manga_snapshots (jsonb_build_array(snapshot));
  perform
    pg_temp.assert_true (public.fetch_manga_snapshots (jsonb_build_array(key)) = jsonb_build_array(snapshot), 'maximum multibyte snapshot keys round trip');
end
$$;
-- Snapshot permissions match sync. Each account has its own catalog.
select
  pg_temp.assert_true (not has_function_privilege('anon', 'public.update_manga_snapshots(jsonb)', 'EXECUTE')
    and not has_function_privilege('anon', 'public.fetch_manga_snapshots(jsonb)', 'EXECUTE')
    and not has_table_privilege('authenticated', 'private.manga_snapshots', 'SELECT, INSERT'), 'snapshot access requires authenticated RPCs');
do $$
declare
  before_sync jsonb;
  catalog jsonb := '{"pluginId":"catalog","manga":{"id":"manga-1","title":"Title","cover":"/cover.jpg","status":1,"meta":"Metadata","latestChapter":{"id":"chapter-1","locked":false,"localizations":{"ja":{"title":"第一話"}}},"localizations":{"ja":{"title":"題名","status":2,"latestChapter":{"id":"chapter-2"}}}}}';
  other jsonb := '{"pluginId":"other","manga":{"id":"manga-1","title":"Other"}}';
  extra jsonb := '{"pluginId":"other","manga":{"id":"manga-2"}}';
  replacement jsonb := '{"pluginId":"catalog","manga":{"id":"manga-1","title":"Updated"}}';
  lookup jsonb := '[{"pluginId":"catalog","mangaId":"manga-2"},{"pluginId":"other","mangaId":"manga-1"},{"pluginId":"catalog","mangaId":"manga-1"},{"pluginId":"other","mangaId":"manga-1"}]';
begin
  perform
    set_config('request.jwt.claim.sub', '', true);
  begin
    perform
      public.fetch_manga_snapshots (lookup);
    raise exception 'Snapshot fetch accepted missing identity';
  exception
    when invalid_authorization_specification then
      null;
  end;
  begin
    perform
      public.update_manga_snapshots (jsonb_build_array(catalog));
      raise exception 'Snapshot update accepted missing identity';
  exception
    when invalid_authorization_specification then
      null;
  end;
  perform
    set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000007', true);
    before_sync := pg_temp.pull ();
    begin
      perform
        public.update_manga_snapshots (jsonb_build_array(catalog, jsonb_set(other, '{manga,status}', '3')));
        raise exception 'Invalid snapshot accepted';
    exception
      when invalid_parameter_value then
        null;
    end;
    perform
      pg_temp.assert_true (public.fetch_manga_snapshots (lookup) = '[]'::jsonb, 'invalid snapshot batch performs no writes');
      begin
        perform
          public.fetch_manga_snapshots ('[{"mangaId":"manga-1"}]');
          raise exception 'Invalid snapshot lookup accepted';
      exception
        when invalid_parameter_value then
          null;
      end;
      perform
        public.update_manga_snapshots (jsonb_build_array(catalog, other, extra));
        perform
          pg_temp.assert_true (public.fetch_manga_snapshots (lookup) = jsonb_build_array(other, catalog, other), 'snapshots match both key fields, skip misses, and preserve order');
          perform
            public.update_manga_snapshots (jsonb_build_array(catalog, replacement));
            perform
              pg_temp.assert_true (public.fetch_manga_snapshots (lookup) = jsonb_build_array(other, replacement, other), 'last duplicate snapshot wins');
              perform
                pg_temp.assert_true (pg_temp.pull () = before_sync, 'snapshot writes do not generate sync revisions');
                perform
                  set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000001', true);
                  perform
                    pg_temp.assert_true (public.fetch_manga_snapshots (lookup) = '[]'::jsonb, 'another account cannot read existing snapshots');
                    perform
                      public.update_manga_snapshots (jsonb_build_array(catalog));
                      perform
                        pg_temp.assert_true (public.fetch_manga_snapshots (lookup) = jsonb_build_array(catalog), 'another account can write its own snapshot for the same key');
                        perform
                          set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000007', true);
                          perform
                            pg_temp.assert_true (public.fetch_manga_snapshots (lookup) = jsonb_build_array(other, replacement, other), 'another account cannot overwrite existing snapshots');
end
$$;
-- Fault injection verifies that both item writes and revisions roll back.
reset role;
create function pg_temp.fail_sync_write ()
  returns trigger
  language plpgsql
  as $$
begin
  if new.plugin_id = 'fail' then
    raise exception 'Injected write failure';
  end if;
  return new;
end;
$$;
create trigger sync_test_failure
  before insert or update on private.sync_items for each row
  execute function pg_temp.fail_sync_write ();
set local role authenticated;
select
  set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000001', true);
do $$
declare
  before_state jsonb;
  after_state jsonb;
begin
  before_state := pg_temp.pull ();
  begin
    perform
      pg_temp.pull (jsonb_build_array(pg_temp.progress ('would-write', 100), pg_temp.progress ('fail', 101) || '{"key":{"pluginId":"fail","mangaId":"manga"}}'));
    raise exception 'Injected failure did not run';
  exception
    when raise_exception then
      if sqlerrm <> 'Injected write failure' then
        raise;
        end if;
  end;
  after_state := pg_temp.pull ();
  perform
    pg_temp.assert_true (before_state = after_state, 'entire batch and revision rolled back');
end
$$;
reset role;
drop trigger sync_test_failure on private.sync_items;
-- A full-sized mixed batch exercises all entity types and multiple pull pages.
set local role authenticated;
select
  set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-000000000003', true);
do $$
declare
  response jsonb;
  mutations jsonb;
  count_items integer := 0;
begin
  select
    jsonb_agg(
      case n % 5
      when 0 then
        jsonb_build_object('operationId', n::text, 'type', 'plugin', 'action', 'upsert', 'datetime', 1000 + n, 'key', jsonb_build_object('pluginId', 'bulk-' || n), 'payload', jsonb_build_object('url', 'https://example.com/' || n, 'type', 'js'))
      when 1 then
        jsonb_build_object('operationId', n::text, 'type', 'savedManga', 'action', 'upsert', 'datetime', 1000 + n, 'key', jsonb_build_object('pluginId', 'bulk-' || n, 'mangaId', 'manga'), 'payload', jsonb_build_object('updates', true, 'latestChapter', jsonb_build_object('id', n::text)))
      when 2 then
        jsonb_build_object('operationId', n::text, 'type', 'browsableplugin', 'action', 'upsert', 'datetime', 1000 + n, 'key', jsonb_build_object('pluginId', 'bulk-' || n), 'payload', jsonb_build_object('data', 'feed-' || n, 'type', 'custom'))
      when 3 then
        jsonb_build_object('operationId', n::text, 'type', 'collection', 'action', 'upsert', 'datetime', 1000 + n, 'key', jsonb_build_object('id', 'bulk-' || n), 'payload', jsonb_build_object('name', 'Bulk collection ' || n, 'icon', ''))
      else
        pg_temp.progress (n::text, 1000 + n, 'bulk-' || n)
      end order by n)
  into
    mutations
  from
    generate_series(1, 1000) n;
  response := pg_temp.pull (mutations);
  perform
    pg_temp.assert_true (jsonb_array_length(response -> 'results') = 1000, '1000 mutations accepted');
  perform
    pg_temp.assert_true (not exists (
        select
          1
        from jsonb_array_elements(response -> 'results') r
      where
        r ->> 'status' <> 'applied'), 'all bulk entries applied');
  loop
    count_items := count_items + jsonb_array_length(response -> 'changes');
    exit
    when not (response ->> 'hasMore')::boolean;
    response := pg_temp.pull ('[]', response ->> 'nextCursor');
  end loop;
  perform
    pg_temp.assert_true (count_items = 1002, 'bulk pagination delivers all rows and clear marker');
end
$$;
reset role;
-- Auth deletion cascades into account state, entity rows, and snapshots.
delete from auth.users
where id = '00000000-0000-4000-8000-000000000001';
select
  pg_temp.assert_true (not exists (
      select
        1
      from private.sync_accounts
      where
        user_id = '00000000-0000-4000-8000-000000000001'), 'Auth deletion removes account state');
select
  pg_temp.assert_true (not exists (
      select
        1
      from private.sync_items
      where
        user_id = '00000000-0000-4000-8000-000000000001'), 'Auth deletion removes items');
select
  pg_temp.assert_true (not exists (
      select
        1
      from private.manga_snapshots
      where
        user_id = '00000000-0000-4000-8000-000000000001')
    and exists (
      select
        1
      from private.manga_snapshots
      where
        user_id = '00000000-0000-4000-8000-000000000007'
        and plugin_id = 'catalog'
        and manga_id = 'manga-1'), 'Auth deletion removes only the deleted account snapshots');
rollback;
\echo All sync database checks passed.
