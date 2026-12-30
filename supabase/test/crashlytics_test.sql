-- Tests for supabase/crashlytics.sql on a plain Postgres. Run it with
-- tool/test_sql.sh, which runs it twice, each time in a new database: with
-- default_grants on, then off. The first part stands in for what a Supabase
-- project already has; it is not part of what users install.

set client_min_messages = warning;
\echo '== default grants:' :default_grants

-- =============================================================================
-- Supabase stand-ins
-- =============================================================================

-- Roles belong to the cluster: the second pass finds them already there.
select not exists (select from pg_roles where rolname = 'anon') as create_roles \gset
\if :create_roles
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
\endif

create schema auth;
grant usage on schema auth to anon, authenticated, service_role;
-- As Supabase defines it, on the claims PostgREST sets from the JWT.
create function auth.uid() returns uuid language sql stable as $$
  select coalesce(nullif(current_setting('request.jwt.claim.sub', true), ''),
                  (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub'))::uuid
$$;
create table auth.users (id uuid primary key);
insert into auth.users (id) values (md5('alice')::uuid), (md5('bob')::uuid);

-- What an older Supabase project grants on new objects in public, so the
-- script's revokes are really exercised. New projects grant nothing, so the
-- pass without them exercises the script's own grants.
\if :default_grants
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
\endif

-- =============================================================================
-- The script, twice
-- =============================================================================

\echo '== install the script, then install it again'
\ir ../crashlytics.sql
\ir ../crashlytics.sql

-- =============================================================================
-- Helpers
-- =============================================================================

create schema test;
grant usage on schema test to public;

-- Acts as p_role (signed in as p_user, if given) until the transaction ends,
-- like set local role and set local request.jwt.claims.
create function test.act_as(p_role text, p_user uuid default null)
returns void language plpgsql as $$
begin
  perform set_config('role', p_role, true);
  perform set_config('request.jwt.claims', jsonb_build_object('role', p_role, 'sub', p_user)::text, true);
end
$$;

-- Fails with what was expected and what was found.
create function test.expect(p_found anycompatible, p_expected anycompatible, p_what text)
returns void language plpgsql as $$
begin
  if p_found is distinct from p_expected then
    raise exception '%: expected % but found %', p_what, coalesce(p_expected::text, 'null'), coalesce(p_found::text, 'null');
  end if;
end
$$;

create function test.expect_error(p_sql text, p_state text) returns void language plpgsql as $$
declare
  v_state text;
begin
  begin
    execute p_sql;
  exception when others then
    v_state := sqlstate;
  end;
  if v_state is distinct from p_state then
    raise exception 'expected % but got % from: %', p_state, coalesce(v_state, 'no error'), p_sql;
  end if;
end
$$;

-- As the app writes times: ISO 8601, UTC, microseconds.
create function test.iso(p_at timestamptz) returns text language sql as $$
  select to_char(p_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
$$;

-- A valid item of p_type as the app sends it, with p_fields on top. A
-- session's session_id is its id unless p_fields says otherwise.
create function test.item(p_type text, p_fields jsonb default '{}') returns jsonb language plpgsql as $$
declare
  v_item jsonb;
begin
  v_item := jsonb_build_object('type', p_type, 'id', gen_random_uuid(), 'session_id', null,
                               'at', test.iso(now()), 'user_id', null)
    || case p_type
         when 'session' then jsonb_build_object('last_seen_at', test.iso(now()))
         when 'event' then '{"name": "purchase", "params": {"value": 9.9, "currency": "BRL", "first": true}}'
         when 'user_property' then '{"name": "plan", "value": "pro"}'
         when 'crash' then jsonb_build_object(
           'fatal', false, 'kind', 'dart', 'exception_type', 'StateError', 'message', 'Bad state: No element',
           'reason', 'while loading the cart', 'stack_trace', '#0 CartPage.build (package:shop/cart.dart:42:7)',
           'frames', '[{"symbol": "CartPage.build", "file": "package:shop/cart.dart", "line": 42, "column": 7,
                        "package": "shop", "module": null, "address": null, "offset": null, "in_app": true}]'::jsonb,
           'fingerprint', repeat('a', 64), 'title', 'cart.dart - CartPage.build',
           'subtitle', 'StateError: Bad state: No element', 'obfuscated', false, 'build_id', null,
           'keys', '{"screen": "cart", "items": 3, "guest": false}'::jsonb,
           'logs', jsonb_build_array(jsonb_build_object('at', test.iso(now()), 'message', 'tapped checkout')),
           'app', null)
         when 'trace' then '{"kind": "http", "name": "GET api.example.com/items/*", "duration_ms": 182.4,
                             "attributes": {"method": "GET", "status": "200", "host": "api.example.com"},
                             "metrics": {"request_bytes": 0, "response_bytes": 5120}}'
         else '{}'
       end
    || p_fields;
  if p_type = 'session' and not p_fields ? 'session_id' then
    v_item := v_item || jsonb_build_object('session_id', v_item -> 'id');
  end if;
  return v_item;
end
$$;

create function test.install() returns uuid language sql as $$ select md5('install-1')::uuid $$;

-- A batch of p_items as the app sends it.
create function test.batch(p_items jsonb, p_install uuid default test.install()) returns jsonb language sql as $$
  select jsonb_build_object(
    'v', 1, 'install_id', p_install,
    'app', jsonb_build_object('version', '1.4.0', 'build', '37', 'package', 'com.example.app'),
    'device', jsonb_build_object('platform', 'android', 'os_version', '15 (API 35)', 'model', 'Pixel 8',
                                 'manufacturer', 'Google', 'locale', 'pt_BR'),
    'items', p_items)
$$;

create function test.ingest(p_items jsonb, p_install uuid default test.install()) returns jsonb language sql as $$
  select public.crashlytics_ingest(test.batch(p_items, p_install))
$$;

create function test.answer(p_accepted integer, p_duplicates integer, p_rejected jsonb default '[]') returns jsonb
language sql as $$
  select jsonb_build_object('accepted', p_accepted, 'duplicates', p_duplicates, 'rejected', p_rejected,
                            'retry_after_s', null)
$$;

-- p_batch is refused as a whole, with 22023 and 'crashlytics: <p_reason>'.
create function test.expect_refused(p_batch jsonb, p_reason text) returns void language plpgsql as $$
declare
  v_state text;
  v_message text;
begin
  begin
    perform public.crashlytics_ingest(p_batch);
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_message = message_text;
  end;
  if v_state is distinct from '22023' or v_message is distinct from 'crashlytics: ' || p_reason then
    raise exception 'expected 22023 "crashlytics: %" but got % "%"', p_reason, coalesce(v_state, 'no error'), v_message;
  end if;
end
$$;

-- Every row of the item tables with this id.
create function test.rows_with_id(p_id text) returns bigint language sql as $$
  select count(*) from (select id from public.crashlytics_sessions union all
                        select id from public.crashlytics_events union all
                        select id from public.crashlytics_crashes union all
                        select id from public.crashlytics_traces) x
   where x.id::text = p_id
$$;

-- Sent after a valid event, p_item alone is skipped, for p_reason, and is
-- stored nowhere.
create function test.expect_rejected(p_item jsonb, p_reason text) returns void language plpgsql as $$
begin
  perform test.expect(test.ingest(jsonb_build_array(test.item('event'), p_item)),
                      test.answer(1, 0, jsonb_build_array(jsonb_build_object('index', 1, 'reason', p_reason))),
                      format('the answer to %s', p_item));
  if jsonb_typeof(p_item) = 'object' and jsonb_typeof(p_item -> 'id') = 'string' then
    perform test.expect(test.rows_with_id(p_item ->> 'id'), 0::bigint, format('rows stored for %s', p_item));
  end if;
end
$$;

-- Empties every table but the settings and the admins, and lifts the rate
-- limit: every do block below is one transaction, so now() does not move
-- and all its calls fall in one window.
create function test.reset() returns void language plpgsql as $$
begin
  truncate public.crashlytics_installs, public.crashlytics_sessions, public.crashlytics_events,
           public.crashlytics_crashes, public.crashlytics_issues, public.crashlytics_traces, public.crashlytics_geoip,
           public.crashlytics_alert_targets, public.crashlytics_alerts, public.crashlytics_trace_alerts;
  update public.crashlytics_settings
     set retention_days = 90, max_calls_per_minute = 1000000, dashboard_url = null, max_alerts_per_hour = 30,
         velocity_percent = 1, velocity_min_sessions = 100, live_enabled = false;
end
$$;

create function test.issue(p_fingerprint text) returns public.crashlytics_issues language sql as $$
  select * from public.crashlytics_issues where fingerprint = p_fingerprint
$$;

-- Every issue counts exactly its crashes, and none has none.
create function test.expect_counts_true() returns void language plpgsql as $$
begin
  perform test.expect((select string_agg(format('%s counts %s but has %s', i.id, i.crash_count, n.crashes), ', ')
                         from public.crashlytics_issues i,
                              lateral (select count(*) as crashes from public.crashlytics_crashes c where c.issue_id = i.id) n
                        where i.crash_count <> n.crashes or n.crashes = 0),
                      null, 'issues whose crash_count is wrong');
end
$$;

-- =============================================================================
-- What is installed
-- =============================================================================

\echo '== the tables are closed, the functions have the grants of the contract'
do $$
declare
  v_tables regclass[] := array['public.crashlytics_settings', 'public.crashlytics_installs', 'public.crashlytics_sessions',
                               'public.crashlytics_events', 'public.crashlytics_issues', 'public.crashlytics_crashes',
                               'public.crashlytics_traces', 'public.crashlytics_admins',
                               'public.crashlytics_geoip', 'public.crashlytics_alert_targets',
                               'public.crashlytics_alerts', 'public.crashlytics_trace_alerts']::regclass[];
  v_all text := 'select, insert, update, delete, truncate, references, trigger';
  v_dash text := 'crashlytics_dash_alert_targets crashlytics_dash_delete_alert_target '
                 'crashlytics_dash_event crashlytics_dash_events crashlytics_dash_issue crashlytics_dash_issue_crashes '
                 'crashlytics_dash_issues crashlytics_dash_overview crashlytics_dash_performance '
                 'crashlytics_dash_set_alert_target crashlytics_dash_set_issue '
                 'crashlytics_dash_set_key_event crashlytics_dash_set_settings crashlytics_dash_settings '
                 'crashlytics_dash_test_alert_target crashlytics_dash_trace crashlytics_dash_user_properties';
begin
  perform test.expect((select count(*) from pg_proc where pronamespace = 'public'::regnamespace
                         and proname like 'crashlytics\_%'), 44::bigint, 'functions, no duplicates');
  perform test.expect((select bool_and(relrowsecurity) from pg_class where oid = any (v_tables)), true, 'RLS on every table');
  perform test.expect((select count(*) from pg_policies where tablename like 'crashlytics\_%'), 0::bigint, 'policies');
  perform test.expect((select string_agg(proname, ' ' order by proname) from pg_proc
                        where pronamespace = 'public'::regnamespace and proname like 'crashlytics\_%'
                          and not 'search_path=""' = any (coalesce(proconfig, '{}'))),
                      null, 'functions without an empty search_path');
  perform test.expect((select string_agg(proname, ' ' order by proname) from pg_proc
                        where pronamespace = 'public'::regnamespace and proname like 'crashlytics\_%' and prosecdef),
                      v_dash || ' crashlytics_ingest crashlytics_is_admin crashlytics_issue_alert crashlytics_prune crashlytics_symbolicate '
                      'crashlytics_threshold_alerts',
                      'security definer functions');

  -- Who may call what, the same in both passes.
  perform test.expect((select string_agg(proname, ' ' order by proname) from pg_proc
                        where pronamespace = 'public'::regnamespace and proname like 'crashlytics\_%'
                          and has_function_privilege('anon', oid, 'execute')),
                      'crashlytics_ingest', 'what anon may call');
  perform test.expect((select string_agg(proname, ' ' order by proname) from pg_proc
                        where pronamespace = 'public'::regnamespace and proname like 'crashlytics\_%'
                          and has_function_privilege('authenticated', oid, 'execute')),
                      v_dash || ' crashlytics_ingest crashlytics_is_admin', 'what authenticated may call');
  perform test.expect((select string_agg(proname, ' ' order by proname) from pg_proc
                        where pronamespace = 'public'::regnamespace and proname like 'crashlytics\_%'
                          and has_function_privilege('service_role', oid, 'execute')),
                      'crashlytics_prune crashlytics_symbolicate crashlytics_threshold_alerts crashlytics_unsymbolicated',
                      'what service_role may call');
  perform test.expect((select string_agg(proname, ' ' order by proname) from pg_proc p, aclexplode(p.proacl) a
                        where p.pronamespace = 'public'::regnamespace and p.proname like 'crashlytics\_%'
                          and a.grantee = 0),
                      null, 'functions anyone may call');

  -- Tables: nothing for anon and authenticated, select for service_role on all
  -- but the alert targets, whose URLs are secrets.
  perform test.expect((select string_agg(c.relname || ':' || r.rolname, ' ') from pg_class c, pg_roles r
                        where c.oid = any (v_tables) and r.rolname in ('anon', 'authenticated')
                          and has_table_privilege(r.rolname, c.oid, v_all)),
                      null, 'table privileges of anon and authenticated');
  perform test.expect((select string_agg(distinct a.privilege_type, ' ') from pg_class c, aclexplode(c.relacl) a
                        where c.oid = any (v_tables) and a.grantee = 'service_role'::regrole),
                      'SELECT', 'table privileges of service_role');
  perform test.expect((select count(*) from pg_class c, aclexplode(c.relacl) a
                        where c.oid = any (v_tables) and a.grantee = 'service_role'::regrole), 11::bigint,
                      'service_role reads every table but one');
  perform test.expect(has_table_privilege('service_role', 'public.crashlytics_alert_targets', v_all), false,
                      'service_role and the alert targets');
  perform test.expect((select string_agg(s.relname || ':' || r.rolname, ' ') from pg_class s, pg_roles r
                        where s.relkind = 'S' and s.relnamespace = 'public'::regnamespace and s.relname like 'crashlytics\_%'
                          and r.rolname in ('anon', 'authenticated', 'service_role')
                          and has_sequence_privilege(r.rolname, s.oid, 'usage, select, update')),
                      null, 'sequence privileges');

  perform test.expect((select count(*) from pg_indexes where schemaname = 'public' and indexdef in (
                         'CREATE INDEX crashlytics_events_name_occurred_at_idx ON public.crashlytics_events USING btree (name, occurred_at)',
                         'CREATE INDEX crashlytics_events_occurred_at_idx ON public.crashlytics_events USING btree (occurred_at)',
                         'CREATE INDEX crashlytics_crashes_issue_id_occurred_at_idx ON public.crashlytics_crashes USING btree (issue_id, occurred_at)',
                         'CREATE INDEX crashlytics_sessions_started_at_idx ON public.crashlytics_sessions USING btree (started_at)',
                         'CREATE INDEX crashlytics_traces_kind_name_occurred_at_idx ON public.crashlytics_traces USING btree (kind, name, occurred_at)',
                         'CREATE INDEX crashlytics_installs_last_seen_at_idx ON public.crashlytics_installs USING btree (last_seen_at)')),
                      6::bigint, 'the indexes the dashboard needs');
  perform test.expect((select row(retention_days, max_calls_per_minute)::text from public.crashlytics_settings),
                      '(90,60)', 'default settings');
  perform test.expect((select count(*) from public.crashlytics_settings), 1::bigint, 'one settings row');
end
$$;

\echo '== anon and authenticated cannot read or write any table, nor call the service_role functions'
do $$
declare
  v_role text;
  v_table text;
  -- A column of each table, for the update.
  v_columns jsonb := '{"settings": "retention_days", "installs": "user_id", "sessions": "user_id", "events": "name",
                       "issues": "notes", "crashes": "title", "traces": "name", "admins": "user_id",
                       "geoip": "country", "alert_targets": "url", "alerts": "status", "trace_alerts": "name"}';
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(test.item('session'), test.item('event'), test.item('crash'), test.item('trace')));
  foreach v_role in array array['anon', 'authenticated'] loop
    perform test.act_as(v_role, case when v_role = 'authenticated' then md5('alice')::uuid end);
    foreach v_table in array array['settings', 'installs', 'sessions', 'events', 'issues', 'crashes', 'traces', 'admins',
                                   'geoip', 'alert_targets', 'alerts', 'trace_alerts'] loop
      perform test.expect_error(format('select * from public.crashlytics_%s', v_table), '42501');
      perform test.expect_error(format('insert into public.crashlytics_%s default values', v_table), '42501');
      perform test.expect_error(format('update public.crashlytics_%1$s set %2$I = %2$I', v_table, v_columns ->> v_table),
                                '42501');
      perform test.expect_error(format('delete from public.crashlytics_%s', v_table), '42501');
      perform test.expect_error(format('truncate public.crashlytics_%s cascade', v_table), '42501');
    end loop;
    perform test.expect_error('select public.crashlytics_unsymbolicated()', '42501');
    perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null)',
                                     gen_random_uuid(), 'trace', '[]', repeat('b', 64), 'title'), '42501');
    perform test.expect_error('select public.crashlytics_prune()', '42501');
    perform test.expect_error('select public.crashlytics_threshold_alerts()', '42501');
    perform test.expect_error('select public.crashlytics_item_error(''{}'')', '42501');
    perform test.expect_error('select public.crashlytics_auth_uid()', '42501');
    -- But they can send.
    perform test.expect(test.ingest(jsonb_build_array(test.item('event'))), test.answer(1, 0), format('%s sends', v_role));
    perform test.act_as('postgres');
  end loop;

  perform test.act_as('anon');
  perform test.expect_error('select public.crashlytics_is_admin()', '42501');
  perform test.act_as('postgres');

  perform test.act_as('service_role');
  foreach v_table in array array['settings', 'installs', 'sessions', 'events', 'issues', 'crashes', 'traces', 'admins',
                                   'geoip', 'alerts', 'trace_alerts'] loop
    execute format('select count(*) from public.crashlytics_%s', v_table);
    perform test.expect_error(format('delete from public.crashlytics_%s', v_table), '42501');
  end loop;
  perform test.expect_error('select * from public.crashlytics_alert_targets', '42501');
  perform test.expect_error('update public.crashlytics_issues set crash_count = 0', '42501');
  perform test.expect_error('select public.crashlytics_ingest(''{}'')', '42501');
  perform public.crashlytics_unsymbolicated();
  perform public.crashlytics_prune();
  perform public.crashlytics_threshold_alerts();
  perform test.act_as('postgres');

  perform test.expect((select count(*) from public.crashlytics_events), 3::bigint, 'the events are untouched');
  perform test.expect((select count(*) from public.crashlytics_crashes), 1::bigint, 'the crash is untouched');
end
$$;

-- =============================================================================
-- Ingest: the batch
-- =============================================================================

\echo '== a batch that is not one is refused with 22023, and stores nothing'
do $$
declare
  v_ok jsonb;
  v_base integer;
begin
  perform test.reset();
  v_ok := test.batch(jsonb_build_array(test.item('event')));

  perform test.expect_refused(null, 'batch is not an object');
  perform test.expect_refused('[]', 'batch is not an object');
  perform test.expect_refused('"batch"', 'batch is not an object');
  perform test.expect_refused('null', 'batch is not an object');

  -- 2 MiB of jsonb as stored exactly is fine; one byte more is not. The key
  -- sorts last, so its string is the last value and adds its length alone.
  v_base := pg_column_size(v_ok || '{"padding_after_all_keys": ""}');
  perform test.expect(pg_column_size(v_ok || jsonb_build_object('padding_after_all_keys', repeat('x', 2097152 - v_base))),
                      2097152, 'the batch of 2 MiB');
  perform test.expect(public.crashlytics_ingest(v_ok || jsonb_build_object('padding_after_all_keys',
                                                                            repeat('x', 2097152 - v_base))),
                      test.answer(1, 0), '2 MiB');
  perform test.expect_refused(v_ok || jsonb_build_object('padding_after_all_keys', repeat('x', 2097153 - v_base)),
                              'batch larger than 2 MiB');
  truncate public.crashlytics_installs, public.crashlytics_events;

  perform test.expect_refused(v_ok - 'v', 'unknown v');
  perform test.expect_refused(v_ok || '{"v": 2}', 'unknown v');
  perform test.expect_refused(v_ok || '{"v": "1"}', 'unknown v');
  perform test.expect_refused(v_ok || '{"v": null}', 'unknown v');

  perform test.expect_refused(v_ok - 'install_id', 'no valid install_id');
  perform test.expect_refused(v_ok || '{"install_id": "8f1c"}', 'no valid install_id');
  perform test.expect_refused(v_ok || '{"install_id": 5}', 'no valid install_id');
  perform test.expect_refused(v_ok || '{"install_id": 1e131071}', 'no valid install_id');
  perform test.expect_refused(v_ok || '{"v": 1e131071}', 'unknown v');
  perform test.expect_refused(v_ok || '{"install_id": null}', 'no valid install_id');

  perform test.expect_refused(v_ok - 'items', 'no items');
  perform test.expect_refused(v_ok || '{"items": []}', 'no items');
  perform test.expect_refused(v_ok || '{"items": {}}', 'no items');
  perform test.expect_refused(v_ok || '{"items": "event"}', 'no items');
  perform test.expect_refused(v_ok || jsonb_build_object('items', (select jsonb_agg(test.item('event'))
                                                                     from generate_series(1, 501))),
                              'more than 500 items');

  perform test.expect_refused(v_ok - 'app', 'invalid app');
  perform test.expect_refused(v_ok || '{"app": "1.4.0"}', 'invalid app');
  perform test.expect_refused(v_ok || '{"app": {"version": 140}}', 'invalid app');
  perform test.expect_refused(v_ok || jsonb_build_object('app', jsonb_build_object('build', repeat('9', 257))), 'invalid app');

  perform test.expect_refused(v_ok - 'device', 'invalid device');
  perform test.expect_refused(v_ok || '{"device": "android"}', 'invalid device');
  perform test.expect_refused(jsonb_set(v_ok, '{device,platform}', '"symbian"'), 'invalid device');
  perform test.expect_refused(jsonb_set(v_ok, '{device,platform}', '"Android"'), 'invalid device');
  perform test.expect_refused(jsonb_set(v_ok, '{device,platform}', '1e131071'), 'invalid device');
  perform test.expect_refused(jsonb_set(v_ok, '{app,package}', '1e131071'), 'invalid app');
  perform test.expect_refused(v_ok #- '{device,platform}', 'invalid device');
  perform test.expect_refused(jsonb_set(v_ok, '{device,model}', '8'), 'invalid device');
  perform test.expect_refused(jsonb_set(v_ok, '{device,os_version}', to_jsonb(repeat('1', 257))), 'invalid device');
  perform test.expect_refused(jsonb_set(v_ok, '{device,locale}', '["pt_BR"]'), 'invalid device');

  perform test.expect((select count(*) from public.crashlytics_installs), 0::bigint, 'no install for a refused batch');
  perform test.expect((select count(*) from public.crashlytics_events), 0::bigint, 'no event for a refused batch');

  -- What may be missing or null.
  perform test.expect(public.crashlytics_ingest(v_ok || '{"v": 1.0, "app": {}}'
                                                     || jsonb_build_object('device', jsonb_build_object('platform', 'web',
                                                          'model', null, 'manufacturer', null, 'os_version', repeat('1', 256)),
                                                        'install_id', upper(test.install()::text))),
                      test.answer(1, 0), 'a batch with only what it must have');
end
$$;

\echo '== the 2 MiB are of jsonb as stored: not of its text, where a number prints every digit, nor compressed'
do $$
declare
  v_ok jsonb := test.batch(jsonb_build_array(test.item('event')));
  -- 2000 numbers of 131072 digits: 18 KB of JSON, about as much jsonb, and
  -- 262 MB of text.
  v_numbers jsonb := (select jsonb_agg(1e131071) from generate_series(1, 2000));
  v_started timestamptz;
begin
  perform test.reset();
  perform test.expect(pg_column_size(v_numbers) < 65536, true, 'the numbers, as stored');
  v_started := clock_timestamp();
  perform test.expect(public.crashlytics_ingest(v_ok || jsonb_build_object('pad', v_numbers)), test.answer(1, 0),
                      'a batch that carries them');
  perform test.expect(clock_timestamp() - v_started < interval '200 milliseconds', true, 'and does not print them');

  -- 500 traces of 32 metrics of 1e308: 0.5 MB as stored, 5.2 MB of text.
  perform test.expect(test.ingest((select jsonb_agg(test.item('trace', jsonb_build_object('metrics',
                                     (select jsonb_object_agg('m' || k, 1e308) from generate_series(1, 32) k))))
                                     from generate_series(1, 500))),
                      test.answer(500, 0), 'a valid batch of large numbers');

  -- Read from a table, a big batch is stored compressed, and pg_column_size
  -- of it is the compressed size: measured decompressed.
  create temp table stored (batch jsonb);
  insert into stored values (v_ok || jsonb_build_object('pad', repeat('x', 3000000)));
  perform test.expect((select pg_column_compression(batch) is not null and pg_column_size(batch) < 65536 from stored), true,
                      'the batch, compressed in the table');
  perform test.expect_refused((select batch from stored), 'batch larger than 2 MiB');
  drop table stored;
end
$$;

\echo '== a refused batch does not count toward the rate limit'
do $$
begin
  perform test.reset();
  update public.crashlytics_settings set max_calls_per_minute = 1;
  perform test.expect_refused(test.batch(jsonb_build_array(test.item('event'))) || '{"v": 2}', 'unknown v');
  perform test.expect(test.ingest(jsonb_build_array(test.item('event'))), test.answer(1, 0), 'the first good call');
end
$$;

-- =============================================================================
-- Ingest: what is stored
-- =============================================================================

\echo '== a valid batch stores every item with what it says'
do $$
declare
  v_session uuid := gen_random_uuid();
  v_session_item jsonb := test.item('session', jsonb_build_object('id', v_session, 'user_id', 'u-42',
                            'at', test.iso(now() - interval '10 minutes'), 'last_seen_at', test.iso(now() - interval '1 minute'),
                            'engagement_ms', 540000));
  v_event jsonb := test.item('event', jsonb_build_object('session_id', v_session, 'user_id', 'u-42'));
  v_property jsonb := test.item('user_property', jsonb_build_object('session_id', v_session, 'user_id', 'u-42'));
  v_crash jsonb := test.item('crash', jsonb_build_object('session_id', v_session, 'user_id', 'u-42', 'fatal', true,
                                                         'at', test.iso(now() - interval '2 minutes')));
  v_trace jsonb := test.item('trace', jsonb_build_object('session_id', v_session, 'user_id', 'u-42'));
  v_issue public.crashlytics_issues;
begin
  perform test.reset();
  perform test.expect(test.ingest(jsonb_build_array(v_session_item, v_event, v_property, v_crash, v_trace)),
                      test.answer(5, 0), 'the answer');

  perform test.expect((select to_jsonb(s) - 'received_at' from public.crashlytics_sessions s),
                      jsonb_build_object('id', v_session, 'install_id', test.install(),
                                         'started_at', now() - interval '10 minutes', 'last_seen_at', now() - interval '1 minute',
                                         'engagement_ms', 540000,
                                         'app_version', '1.4.0', 'app_build', '37', 'platform', 'android', 'user_id', 'u-42',
                                         'crashed', true),
                      'the session');
  perform test.expect((select to_jsonb(e) - 'received_at' from public.crashlytics_events e),
                      jsonb_build_object('id', v_event -> 'id', 'install_id', test.install(), 'session_id', v_session,
                                         'name', 'purchase', 'params', v_event -> 'params', 'user_id', 'u-42',
                                         'app_version', '1.4.0', 'platform', 'android', 'occurred_at', now()),
                      'the event');
  perform test.expect((select to_jsonb(t) - 'received_at' from public.crashlytics_traces t),
                      jsonb_build_object('id', v_trace -> 'id', 'install_id', test.install(), 'session_id', v_session,
                                         'kind', 'http', 'name', 'GET api.example.com/items/*', 'duration_ms', 182.4,
                                         'attributes', v_trace -> 'attributes', 'metrics', v_trace -> 'metrics',
                                         'app_version', '1.4.0', 'platform', 'android', 'occurred_at', now()),
                      'the trace');
  v_issue := test.issue(repeat('a', 64));
  perform test.expect((select to_jsonb(c) - 'received_at' from public.crashlytics_crashes c),
                      jsonb_build_object('id', v_crash -> 'id', 'issue_id', v_issue.id, 'install_id', test.install(),
                                         'session_id', v_session, 'user_id', 'u-42', 'fatal', true, 'kind', 'dart',
                                         'exception_type', 'StateError', 'message', 'Bad state: No element',
                                         'reason', 'while loading the cart', 'stack_trace', v_crash -> 'stack_trace',
                                         'frames', v_crash -> 'frames', 'fingerprint', repeat('a', 64),
                                         'title', 'cart.dart - CartPage.build', 'subtitle', 'StateError: Bad state: No element',
                                         'obfuscated', false, 'build_id', null, 'keys', v_crash -> 'keys', 'logs', v_crash -> 'logs',
                                         'symbolicated_stack_trace', null, 'app_version', '1.4.0', 'app_build', '37',
                                         'app_package', 'com.example.app', 'app_revision', null, 'platform', 'android',
                                         'os_version', '15 (API 35)', 'model', 'Pixel 8',
                                         'occurred_at', now() - interval '2 minutes'),
                      'the crash');
  perform test.expect(to_jsonb(v_issue) - 'id',
                      jsonb_build_object('fingerprint', repeat('a', 64), 'title', 'cart.dart - CartPage.build',
                                         'subtitle', 'StateError: Bad state: No element', 'kind', 'dart', 'fatal', true,
                                         'status', 'open', 'first_seen_at', now() - interval '2 minutes',
                                         'last_seen_at', now() - interval '2 minutes', 'first_version', '1.4.0',
                                         'last_version', '1.4.0', 'crash_count', 1, 'closed_at', null, 'notes', null),
                      'the issue');
  perform test.expect((select to_jsonb(i) from public.crashlytics_installs i),
                      jsonb_build_object('install_id', test.install(), 'first_seen_at', now(), 'last_seen_at', now(),
                                         'user_id', 'u-42', 'auth_user_id', null, 'platform', 'android',
                                         'os_version', '15 (API 35)', 'model', 'Pixel 8', 'manufacturer', 'Google',
                                         'locale', 'pt_BR', 'country', 'BR', 'app_version', '1.4.0', 'app_build', '37',
                                         'properties', '{"plan": "pro"}'::jsonb, 'rate_window_started_at', now(),
                                         'rate_window_calls', 1),
                      'the install');
  perform test.expect((select bool_and(received_at = now()) from (
                         select received_at from public.crashlytics_sessions union all
                         select received_at from public.crashlytics_events union all
                         select received_at from public.crashlytics_crashes union all
                         select received_at from public.crashlytics_traces) x), true, 'received_at is now()');
end
$$;

\echo '== a batch sent again counts duplicates and stores nothing twice'
do $$
declare
  v_session uuid := gen_random_uuid();
  v_items jsonb := jsonb_build_array(
    test.item('session', jsonb_build_object('id', v_session)),
    test.item('event', jsonb_build_object('session_id', v_session)),
    test.item('user_property'),
    test.item('crash', jsonb_build_object('session_id', v_session, 'fatal', true)),
    test.item('crash', jsonb_build_object('session_id', v_session)),
    test.item('trace', jsonb_build_object('session_id', v_session)),
    test.item('event', '{"name": "1bad"}'));
  v_before jsonb;
  v_rejected jsonb := '[{"index": 6, "reason": "event name"}]';
begin
  perform test.reset();
  perform test.expect(test.ingest(v_items), test.answer(6, 0, v_rejected), 'the first time');
  update public.crashlytics_issues set status = 'closed', closed_at = now();
  v_before := (select jsonb_build_object(
                 'sessions', (select jsonb_agg(to_jsonb(s)) from public.crashlytics_sessions s),
                 'events', (select jsonb_agg(to_jsonb(e)) from public.crashlytics_events e),
                 'crashes', (select jsonb_agg(to_jsonb(c) order by c.id) from public.crashlytics_crashes c),
                 'issues', (select jsonb_agg(to_jsonb(i)) from public.crashlytics_issues i),
                 'traces', (select jsonb_agg(to_jsonb(t)) from public.crashlytics_traces t),
                 'properties', (select properties from public.crashlytics_installs)));
  perform test.expect(test.ingest(v_items), test.answer(0, 6, v_rejected), 'the second time');
  perform test.expect(test.ingest(v_items), test.answer(0, 6, v_rejected), 'the third time');
  perform test.expect((select jsonb_build_object(
                         'sessions', (select jsonb_agg(to_jsonb(s)) from public.crashlytics_sessions s),
                         'events', (select jsonb_agg(to_jsonb(e)) from public.crashlytics_events e),
                         'crashes', (select jsonb_agg(to_jsonb(c) order by c.id) from public.crashlytics_crashes c),
                         'issues', (select jsonb_agg(to_jsonb(i)) from public.crashlytics_issues i),
                         'traces', (select jsonb_agg(to_jsonb(t)) from public.crashlytics_traces t),
                         'properties', (select properties from public.crashlytics_installs))),
                      v_before, 'the rows, crash_count and the closed status after the duplicates');
  perform test.expect((test.issue(repeat('a', 64))).crash_count, 2::bigint, 'crash_count');

  -- One id twice in a batch: stored once.
  perform test.expect(test.ingest(jsonb_build_array(v_items -> 1, v_items -> 1, v_items -> 3, v_items -> 3)),
                      test.answer(0, 4), 'ids seen before, twice in a batch');
  v_items := jsonb_build_array(test.item('event'), test.item('crash'), test.item('trace'));
  perform test.expect(test.ingest(v_items || v_items), test.answer(3, 3), 'new ids, twice in a batch');
  perform test.expect((test.issue(repeat('a', 64))).crash_count, 3::bigint, 'crash_count after a crash twice in a batch');
  perform test.expect_counts_true();
end
$$;

\echo '== two installs sending the same new batch at once: one waits, nothing is stored twice'
create extension if not exists dblink schema test;
do $$
begin
  perform test.reset();
end
$$;
do $$
declare
  v_call text := format('select public.crashlytics_ingest(%L)::text',
                        test.batch(jsonb_build_array(test.item('crash'), test.item('event')), md5('concurrent')::uuid));
begin
  perform test.dblink_connect('first', 'dbname=' || current_database());
  perform test.dblink_connect('second', 'dbname=' || current_database());
  perform test.dblink_exec('first', 'begin');
  perform test.expect((select answer::jsonb from test.dblink('first', v_call) as t(answer text)), test.answer(2, 0),
                      'the first call, not committed yet');
  perform test.dblink_send_query('second', v_call);
  perform pg_sleep(0.2);
  perform test.expect(test.dblink_is_busy('second'), 1, 'the second call waits for the first');
  perform test.dblink_exec('first', 'commit');
  perform test.expect((select answer::jsonb from test.dblink_get_result('second') as t(answer text)), test.answer(0, 2),
                      'the second call, after the first committed');
  perform test.dblink_disconnect('first');
  perform test.dblink_disconnect('second');
  perform test.expect((select rate_window_calls from public.crashlytics_installs where install_id = md5('concurrent')::uuid),
                      2, 'both calls counted');
  perform test.expect((test.issue(repeat('a', 64))).crash_count, 1::bigint, 'crash_count');
end
$$;

-- =============================================================================
-- Ingest: items
-- =============================================================================

\echo '== an invalid item is skipped and reported, the others are stored'
do $$
declare
  c record;
  v_frame jsonb := '{"symbol": "a", "file": "b", "line": 1, "column": 2, "package": "p", "module": null,
                     "address": null, "offset": null, "in_app": true}';
begin
  perform test.reset();
  for c in select * from (values
    -- Every item
    ('5'::jsonb, 'not an object'),
    ('"event"', 'not an object'),
    ('null', 'not an object'),
    ('[]', 'not an object'),
    (test.item('event') - 'type', 'type'),
    (test.item('event', '{"type": "log"}'), 'type'),
    (test.item('event', '{"type": 5}'), 'type'),
    (test.item('event') - 'id', 'id'),
    (test.item('event', '{"id": "8f1c"}'), 'id'),
    (test.item('event', '{"id": 5}'), 'id'),
    (test.item('event', '{"session_id": "8f1c"}'), 'session_id'),
    (test.item('event', '{"session_id": 5}'), 'session_id'),
    (test.item('event') - 'at', 'at'),
    (test.item('event', '{"at": null}'), 'at'),
    (test.item('event', '{"at": 1765459200123}'), 'at'),
    (test.item('event', '{"at": "yesterday"}'), 'at'),
    (test.item('event', '{"at": "2026-12-11T10:00:00"}'), 'at'),
    (test.item('event', '{"at": "2026-12-11 10:00:00Z"}'), 'at'),
    (test.item('event', '{"at": "2026-12-11"}'), 'at'),
    (test.item('event', '{"at": "2026-02-29T10:00:00Z"}'), 'at'),
    (test.item('event', '{"at": "2026-04-31T10:00:00Z"}'), 'at'),
    (test.item('event', '{"at": "2026-13-01T10:00:00Z"}'), 'at'),
    (test.item('event', '{"at": "2026-00-01T10:00:00Z"}'), 'at'),
    (test.item('event', '{"at": "2026-12-00T10:00:00Z"}'), 'at'),
    (test.item('event', '{"at": "2026-12-11T24:00:00Z"}'), 'at'),
    (test.item('event', '{"at": "2026-12-11T10:60:00Z"}'), 'at'),
    (test.item('event', '{"at": "2026-12-11T10:00:60Z"}'), 'at'),
    (test.item('event', '{"at": "0000-12-11T10:00:00Z"}'), 'at'),
    (test.item('event', '{"at": "2026-12-11T10:00:00+15:00"}'), 'at'),
    (test.item('event', '{"at": "2026-12-11T10:00:00.1234567890Z"}'), 'at'),
    (test.item('event', '{"at": "\u0662\u0660\u0662\u0666-12-11T10:00:00Z"}'), 'at'),
    (test.item('event', '{"at": "2026-12-11T10:00:00+\u0660\u0663:00"}'), 'at'),
    (test.item('event', '{"at": "\uff12\uff10\uff12\uff16-12-11T10:00:00Z"}'), 'at'),
    (test.item('event', '{"user_id": 42}'), 'user_id'),
    (test.item('event', '{"user_id": {"id": 42}}'), 'user_id'),
    (test.item('event', jsonb_build_object('user_id', repeat('u', 257))), 'user_id'),
    (test.item('event', '{"app": "1.3.0"}'), 'app'),
    (test.item('event', '{"app": {"version": 130}}'), 'app'),
    (test.item('event', jsonb_build_object('app', jsonb_build_object('package', repeat('p', 257)))), 'app'),
    (test.item('event', jsonb_build_object('app', jsonb_build_object('revision', repeat('f', 65)))), 'app'),
    -- session
    (test.item('session', '{"session_id": null}'), 'session session_id'),
    (test.item('session', jsonb_build_object('session_id', gen_random_uuid())), 'session session_id'),
    (test.item('session') - 'last_seen_at', 'session last_seen_at'),
    (test.item('session', '{"last_seen_at": "now"}'), 'session last_seen_at'),
    (test.item('session', '{"engagement_ms": "5000"}'), 'session engagement_ms'),
    (test.item('session', '{"engagement_ms": -1}'), 'session engagement_ms'),
    (test.item('session', '{"engagement_ms": 9223372036854775808}'), 'session engagement_ms'),
    -- event
    (test.item('event') - 'name', 'event name'),
    (test.item('event', '{"name": 5}'), 'event name'),
    (test.item('event', '{"name": true}'), 'event name'),
    (test.item('event', '{"name": "1purchase"}'), 'event name'),
    (test.item('event', '{"name": "_purchase"}'), 'event name'),
    (test.item('event', '{"name": "add-to-cart"}'), 'event name'),
    (test.item('event', '{"name": ""}'), 'event name'),
    (test.item('event', jsonb_build_object('name', 'e' || repeat('x', 40))), 'event name'),
    (test.item('event', '{"params": "value=9"}'), 'event params'),
    (test.item('event', '{"params": [9.9]}'), 'event params'),
    (test.item('event', jsonb_build_object('params', (select jsonb_object_agg('p' || n, n) from generate_series(1, 26) n))),
     'event params'),
    (test.item('event', '{"params": {"bad-key": 1}}'), 'event params'),
    (test.item('event', '{"params": {"1st": 1}}'), 'event params'),
    (test.item('event', jsonb_build_object('params', jsonb_build_object('p' || repeat('x', 40), 1))), 'event params'),
    (test.item('event', '{"params": {"item": {"id": 1}}}'), 'event params'),
    (test.item('event', '{"params": {"items": [1, 2]}}'), 'event params'),
    (test.item('event', '{"params": {"value": null}}'), 'event params'),
    (test.item('event', jsonb_build_object('params', jsonb_build_object('s', repeat('x', 101)))), 'event params'),
    (test.item('event', '{"params": {"value": 1e400}}'), 'event params'),
    (test.item('event', '{"params": {"value": 1e-400}}'), 'event params'),
    -- user_property
    (test.item('user_property') - 'name', 'user_property name'),
    (test.item('user_property', '{"name": 5}'), 'user_property name'),
    (test.item('user_property', '{"name": "_plan"}'), 'user_property name'),
    (test.item('user_property', jsonb_build_object('name', 'p' || repeat('x', 24))), 'user_property name'),
    (test.item('user_property') - 'value', 'user_property value'),
    (test.item('user_property', '{"value": 5}'), 'user_property value'),
    (test.item('user_property', '{"value": true}'), 'user_property value'),
    (test.item('user_property', jsonb_build_object('value', repeat('v', 37))), 'user_property value'),
    -- crash
    (test.item('crash') - 'fatal', 'crash fatal'),
    (test.item('crash', '{"fatal": "true"}'), 'crash fatal'),
    (test.item('crash', '{"fatal": null}'), 'crash fatal'),
    (test.item('crash', '{"kind": "python"}'), 'crash kind'),
    (test.item('crash') - 'kind', 'crash kind'),
    (test.item('crash') - 'exception_type', 'crash exception_type'),
    (test.item('crash', '{"exception_type": 5}'), 'crash exception_type'),
    (test.item('crash', jsonb_build_object('exception_type', repeat('E', 1025))), 'crash exception_type'),
    (test.item('crash', '{"message": 5}'), 'crash message'),
    (test.item('crash', jsonb_build_object('message', repeat('é', 2048) || 'x')), 'crash message'),
    (test.item('crash', '{"reason": ["a"]}'), 'crash reason'),
    (test.item('crash', jsonb_build_object('reason', repeat('x', 4097))), 'crash reason'),
    (test.item('crash', '{"stack_trace": 5}'), 'crash stack_trace'),
    (test.item('crash', jsonb_build_object('stack_trace', repeat('x', 131073))), 'crash stack_trace'),
    (test.item('crash', '{"frames": "#0"}'), 'crash frames'),
    (test.item('crash', '{"frames": ["#0"]}'), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', (select jsonb_agg(v_frame) from generate_series(1, 257)))), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', jsonb_build_array(v_frame || '{"line": "42"}'))), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', jsonb_build_array(v_frame || '{"column": true}'))), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', jsonb_build_array(v_frame || '{"symbol": 5}'))), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', jsonb_build_array(v_frame || '{"offset": 7}'))), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', jsonb_build_array(v_frame || '{"in_app": "yes"}'))), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', jsonb_build_array(v_frame || '{"line": 1e131071}'))), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', jsonb_build_array(v_frame || '{"column": 1e131071}'))), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', jsonb_build_array(v_frame || '{"line": 1e-400}'))), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', jsonb_build_array(v_frame || '{"line": -1e309}'))), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', jsonb_build_array(v_frame || '{"extra": 1e131071}'))), 'crash frames'),
    (test.item('crash', jsonb_build_object('frames', jsonb_build_array(v_frame || '{"extra": {"deep": [1, 1e131071]}}'))),
     'crash frames'),
    (test.item('crash', '{"logs": [{"at": "2026-12-11T10:00:00Z", "message": "m", "extra": 1e131071}]}'), 'crash logs'),
    -- Numbers of 131072 digits, which no field may print, wherever they are.
    (test.item('event', '{"type": 1e131071}'), 'type'),
    (test.item('event', '{"id": 1e131071}'), 'id'),
    (test.item('event', '{"session_id": 1e131071}'), 'session_id'),
    (test.item('event', '{"at": 1e131071}'), 'at'),
    (test.item('event', '{"user_id": 1e131071}'), 'user_id'),
    (test.item('event', '{"app": {"version": 1e131071}}'), 'app'),
    (test.item('session', '{"last_seen_at": 1e131071}'), 'session last_seen_at'),
    (test.item('session', '{"engagement_ms": 1e131071}'), 'session engagement_ms'),
    (test.item('event', '{"name": 1e131071}'), 'event name'),
    (test.item('event', '{"params": {"value": 1e131071}}'), 'event params'),
    (test.item('user_property', '{"name": 1e131071}'), 'user_property name'),
    (test.item('user_property', '{"value": 1e131071}'), 'user_property value'),
    (test.item('crash', '{"kind": 1e131071}'), 'crash kind'),
    (test.item('crash', '{"exception_type": 1e131071}'), 'crash exception_type'),
    (test.item('crash', '{"message": 1e131071}'), 'crash message'),
    (test.item('crash', '{"reason": 1e131071}'), 'crash reason'),
    (test.item('crash', '{"stack_trace": 1e131071}'), 'crash stack_trace'),
    (test.item('crash', '{"fingerprint": 1e131071}'), 'crash fingerprint'),
    (test.item('crash', '{"title": 1e131071}'), 'crash title'),
    (test.item('crash', '{"subtitle": 1e131071}'), 'crash subtitle'),
    (test.item('crash', '{"build_id": 1e131071}'), 'crash build_id'),
    (test.item('crash', '{"keys": {"k": 1e131071}}'), 'crash keys'),
    (test.item('crash', '{"logs": [{"at": "2026-12-11T10:00:00Z", "message": 1e131071}]}'), 'crash logs'),
    (test.item('trace', '{"kind": 1e131071}'), 'trace kind'),
    (test.item('trace', '{"name": 1e131071}'), 'trace name'),
    (test.item('trace', '{"duration_ms": 1e131071}'), 'trace duration_ms'),
    (test.item('trace', '{"attributes": {"status": 1e131071}}'), 'trace attributes'),
    (test.item('trace', '{"metrics": {"bytes": 1e131071}}'), 'trace metrics'),
    (test.item('crash') - 'fingerprint', 'crash fingerprint'),
    (test.item('crash', jsonb_build_object('fingerprint', repeat('A', 64))), 'crash fingerprint'),
    (test.item('crash', jsonb_build_object('fingerprint', repeat('a', 63))), 'crash fingerprint'),
    (test.item('crash', jsonb_build_object('fingerprint', repeat('g', 64))), 'crash fingerprint'),
    (test.item('crash') - 'title', 'crash title'),
    (test.item('crash', '{"title": null}'), 'crash title'),
    (test.item('crash', '{"title": 5}'), 'crash title'),
    (test.item('crash', jsonb_build_object('title', repeat('t', 201))), 'crash title'),
    (test.item('crash', '{"subtitle": 5}'), 'crash subtitle'),
    (test.item('crash', jsonb_build_object('subtitle', repeat('s', 201))), 'crash subtitle'),
    (test.item('crash', '{"obfuscated": "no"}'), 'crash obfuscated'),
    (test.item('crash', '{"build_id": 5}'), 'crash build_id'),
    (test.item('crash', jsonb_build_object('build_id', repeat('b', 129))), 'crash build_id'),
    (test.item('crash', '{"keys": ["screen"]}'), 'crash keys'),
    (test.item('crash', jsonb_build_object('keys', (select jsonb_object_agg('k' || n, n) from generate_series(1, 65) n))),
     'crash keys'),
    (test.item('crash', jsonb_build_object('keys', jsonb_build_object(repeat('k', 65), 1))), 'crash keys'),
    (test.item('crash', jsonb_build_object('keys', jsonb_build_object('k', repeat('v', 1025)))), 'crash keys'),
    (test.item('crash', '{"keys": {"k": {"nested": 1}}}'), 'crash keys'),
    (test.item('crash', '{"keys": {"k": null}}'), 'crash keys'),
    (test.item('crash', '{"logs": "tapped"}'), 'crash logs'),
    (test.item('crash', '{"logs": ["tapped"]}'), 'crash logs'),
    (test.item('crash', jsonb_build_object('logs', (select jsonb_agg(jsonb_build_object('at', test.iso(now()), 'message', 'm'))
                                                      from generate_series(1, 65)))), 'crash logs'),
    (test.item('crash', jsonb_build_object('logs', jsonb_build_array(jsonb_build_object('at', test.iso(now()),
                                                                                        'message', repeat('m', 1025))))),
     'crash logs'),
    (test.item('crash', jsonb_build_object('logs', jsonb_build_array(jsonb_build_object('at', test.iso(now()), 'message', 5)))),
     'crash logs'),
    (test.item('crash', '{"logs": [{"at": "yesterday", "message": "m"}]}'), 'crash logs'),
    (test.item('crash', '{"logs": [{"message": "m"}]}'), 'crash logs'),
    -- trace
    (test.item('trace', '{"kind": "db"}'), 'trace kind'),
    (test.item('trace') - 'kind', 'trace kind'),
    (test.item('trace') - 'name', 'trace name'),
    (test.item('trace', '{"name": 5}'), 'trace name'),
    (test.item('trace', jsonb_build_object('name', repeat('n', 101))), 'trace name'),
    (test.item('trace') - 'duration_ms', 'trace duration_ms'),
    (test.item('trace', '{"duration_ms": "182"}'), 'trace duration_ms'),
    (test.item('trace', '{"duration_ms": -0.1}'), 'trace duration_ms'),
    (test.item('trace', '{"duration_ms": 1e400}'), 'trace duration_ms'),
    (test.item('trace', '{"attributes": ["GET"]}'), 'trace attributes'),
    (test.item('trace', jsonb_build_object('attributes', (select jsonb_object_agg('a' || n, 'v') from generate_series(1, 17) n))),
     'trace attributes'),
    (test.item('trace', '{"attributes": {"status": 200}}'), 'trace attributes'),
    (test.item('trace', jsonb_build_object('attributes', jsonb_build_object('path', repeat('p', 101)))), 'trace attributes'),
    (test.item('trace', '{"metrics": 5}'), 'trace metrics'),
    (test.item('trace', jsonb_build_object('metrics', (select jsonb_object_agg('m' || n, n) from generate_series(1, 33) n))),
     'trace metrics'),
    (test.item('trace', '{"metrics": {"response_bytes": "5120"}}'), 'trace metrics'),
    (test.item('trace', '{"metrics": {"frames_slow": null}}'), 'trace metrics')
  ) t(item, reason) loop
    perform test.expect_rejected(c.item, c.reason);
  end loop;
  perform test.expect((select count(*) from public.crashlytics_issues), 0::bigint, 'no issue from rejected crashes');
  perform test.expect((select properties from public.crashlytics_installs), '{}'::jsonb,
                      'no property from rejected user properties');
end
$$;

\echo '== items at every limit are accepted'
do $$
declare
  -- The largest numbers a double holds, also under a key the server does not know.
  v_frame jsonb := '{"symbol": null, "file": null, "line": 1e308, "column": -1e-307, "package": null, "module": "libapp.so",
                     "address": "0x7a3c1e26d7", "offset": "0x1e26d7", "in_app": null, "extra": [0, -1e308]}';
  v_items jsonb := jsonb_build_array(
    test.item('event', jsonb_build_object('session_id', upper(gen_random_uuid()::text), 'user_id', repeat('u', 256),
                                          'name', 'e' || repeat('x', 39),
                                          'params', (select jsonb_object_agg('p' || repeat('x', 37) || lpad(n::text, 2, '0'),
                                                                             case n % 3 when 0 then to_jsonb(repeat('é', 100))
                                                                                        when 1 then '-1.5e300'::jsonb
                                                                                        else 'false'::jsonb end)
                                                       from generate_series(1, 25) n))),
    test.item('event', '{"id": "00000000-0000-4000-8000-000000000001", "params": null}'),
    test.item('event', '{"id": "00000000-0000-4000-8000-000000000002", "params": {},
                         "at": "2026-02-28T23:59:59.123456789+14:00"}'),
    test.item('event', '{"id": "00000000-0000-4000-8000-000000000003", "at": "2024-02-29T00:00:00-0330"}'),
    test.item('event', '{"id": "00000000-0000-4000-8000-000000000004", "at": "0001-01-01T00:00:00+05"}'),
    test.item('event', '{"id": "00000000-0000-4000-8000-000000000005"}') - 'params' - 'session_id' - 'user_id',
    test.item('session', jsonb_build_object('app', jsonb_build_object('version', repeat('9', 256), 'build', null))),
    test.item('user_property', jsonb_build_object('name', 'p' || repeat('x', 23), 'value', repeat('é', 36))),
    test.item('user_property', '{"name": "gone", "value": null}'),
    test.item('crash', jsonb_build_object(
      'message', repeat('é', 2048), 'reason', null, 'stack_trace', repeat('x', 131072),
      'frames', (select jsonb_agg(v_frame) from generate_series(1, 256)), 'fingerprint', repeat('b', 64),
      'subtitle', repeat('s', 200), 'obfuscated', true, 'build_id', repeat('c', 128),
      'title', repeat('é', 200), 'exception_type', repeat('é', 1024),
      'keys', (select jsonb_object_agg(lpad(n::text, 64, 'k'), case when n = 1 then to_jsonb(repeat('v', 1024)) else to_jsonb(n) end)
                 from generate_series(1, 64) n),
      'logs', (select jsonb_agg(jsonb_build_object('at', test.iso(now()), 'message', repeat('m', 1024)))
                 from generate_series(1, 64)),
      'app', '{"version": "1.3.0", "build": "30", "package": "com.example.app"}'::jsonb)),
    test.item('crash', '{"id": "00000000-0000-4000-8000-000000000006", "message": null, "stack_trace": null,
                         "subtitle": null, "frames": null, "keys": null, "logs": null}')
      - 'obfuscated' - 'build_id' - 'reason' - 'app',
    test.item('trace', jsonb_build_object(
      'kind', 'screen', 'name', repeat('n', 100), 'duration_ms', 0,
      'attributes', (select jsonb_object_agg('a' || n, repeat('v', 100)) from generate_series(1, 16) n),
      'metrics', (select jsonb_object_agg('m' || n, n * 1.5) from generate_series(1, 32) n))),
    test.item('trace', '{"id": "00000000-0000-4000-8000-000000000007", "kind": "app_start", "name": "cold_start",
                         "attributes": null, "metrics": {}}'),
    test.item('trace', '{"id": "00000000-0000-4000-8000-000000000008", "kind": "custom"}') - 'attributes' - 'metrics');
begin
  perform test.reset();
  perform test.expect(test.ingest(v_items), test.answer(jsonb_array_length(v_items) - 1, 1),
                      'every item at its limit (removing a property that is not there is a duplicate)');
  perform test.expect((select row(frames, keys, logs, obfuscated, build_id, reason, message, stack_trace, subtitle)::text
                         from public.crashlytics_crashes where id = '00000000-0000-4000-8000-000000000006'),
                      row('[]'::jsonb, '{}'::jsonb, '[]'::jsonb, false, null::text, null::text, null::text, null::text,
                          null::text)::text,
                      'a crash with only what it must have');
  perform test.expect((select array_agg(params order by id) from public.crashlytics_events
                        where id::text like '00000000-0000-4000-8000-00000000000%'),
                      array['{}', '{}', v_items -> 3 -> 'params', v_items -> 4 -> 'params', '{}']::jsonb[],
                      'missing params stored empty');
  perform test.expect((select array_agg(row(attributes, metrics)::text order by id) from public.crashlytics_traces
                        where id::text like '00000000-0000-4000-8000-00000000000%'),
                      array['({},{})', '({},{})'], 'missing attributes and metrics stored empty');
  perform test.expect((select array_agg(occurred_at order by id) from public.crashlytics_events
                        where id::text like '00000000-0000-4000-8000-00000000000%' and id::text not like '%5'),
                      array[now(), '2026-02-28T09:59:59.123457Z', '2024-02-29T03:30:00Z', '0001-01-01T00:00:00+05']::timestamptz[],
                      'times with offsets, nanoseconds, a leap day, year 1');
end
$$;

\echo '== crashlytics_at reads the times the app sends, ASCII digits only, and never raises'
do $$
declare
  c record;
begin
  -- Which one this pass runs on: ICU's \d also matches other scripts' digits.
  perform test.expect((select datlocprovider in ('i', 'c') from pg_database where datname = current_database()), true,
                      'a known locale provider');
  for c in select * from (values
    ('"2026-12-11T14:03:07Z"'::jsonb, '2026-12-11T14:03:07Z'::timestamptz),
    ('"2026-12-11T14:03:07.123456789+05:30"', '2026-12-11T08:33:07.123457Z'),
    ('"2026-12-11T14:03:07-0330"', '2026-12-11T17:33:07Z'),
    ('"2026-12-11T14:03:07+14"', '2026-12-11T00:03:07Z'),
    ('"2024-02-29T23:59:59Z"', '2024-02-29T23:59:59Z'),
    ('"2026-02-29T00:00:00Z"', null),
    ('"2026-04-31T00:00:00Z"', null),
    ('"2026-12-11T24:00:00Z"', null),
    ('"2026-12-11T23:60:00Z"', null),
    ('"2026-12-11T23:00:60Z"', null),
    ('"0000-01-01T00:00:00Z"', null),
    ('"0001-01-01T00:00:00+14:00"', '0001-01-01T00:00:00+14:00'),
    ('"2026-12-11T14:03:07z"', null),
    ('"2026-12-11t14:03:07Z"', null),
    ('"2026-12-11T14:03:07+15:00"', null),
    ('"2026-12-11T14:03:07"', null),
    ('"٢٠٢٦-12-11T14:03:07Z"', null),
    ('"2026-١٢-11T14:03:07Z"', null),
    ('"２０２６-12-11T14:03:07Z"', null),
    ('"2026-12-11T14:03:07.١Z"', null),
    ('" 2026-12-11T14:03:07Z"', null),
    ('"2026-12-11T14:03:07Z\n"', null),
    ('1765459200', null),
    ('null', null),
    (null, null)
  ) t(at, expected) loop
    perform test.expect(public.crashlytics_at(c.at), c.expected, format('crashlytics_at(%s)', c.at));
  end loop;
  perform test.expect(public.crashlytics_at('"9999-12-31T23:59:59-14:00"'), now(), 'the far future');
end
$$;

\echo '== times more than 24 hours ahead are stored as now()'
do $$
declare
  v_session uuid := gen_random_uuid();
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(
    test.item('event', jsonb_build_object('at', test.iso(now() + interval '24 hours 1 second'), 'params', '{"n": 1}'::jsonb)),
    test.item('event', jsonb_build_object('at', test.iso(now() + interval '24 hours'), 'params', '{"n": 2}'::jsonb)),
    test.item('event', jsonb_build_object('at', test.iso(now() + interval '23 hours'), 'params', '{"n": 3}'::jsonb)),
    test.item('event', '{"at": "2026-01-01T12:00:00-03:00", "params": {"n": 4}}'),
    test.item('event', '{"at": "9999-12-31T23:59:59Z", "params": {"n": 5}}'),
    test.item('session', jsonb_build_object('id', v_session, 'at', test.iso(now() + interval '2 days'),
                                            'last_seen_at', test.iso(now() + interval '3 days'))),
    test.item('crash', jsonb_build_object('at', test.iso(now() + interval '1 year'))),
    test.item('trace', jsonb_build_object('at', test.iso(now() + interval '25 hours')))));
  perform test.expect((select array_agg(occurred_at order by (params ->> 'n')::int) from public.crashlytics_events),
                      array[now(), now() + interval '24 hours', now() + interval '23 hours', '2026-01-01T15:00:00Z', now()],
                      'events');
  perform test.expect((select row(started_at, last_seen_at)::text from public.crashlytics_sessions),
                      row(now(), now())::text, 'the session');
  perform test.expect((select occurred_at from public.crashlytics_crashes), now(), 'the crash');
  perform test.expect((select row(first_seen_at, last_seen_at)::text from public.crashlytics_issues), row(now(), now())::text,
                      'the issue');
  perform test.expect((select occurred_at from public.crashlytics_traces), now(), 'the trace');
end
$$;

-- =============================================================================
-- Ingest: the rate limit
-- =============================================================================

\echo '== past max_calls_per_minute a call stores nothing and says when to try again'
do $$
declare
  v_install uuid := md5('limited')::uuid;
  v_items jsonb;
  v_limited jsonb := '{"accepted": 0, "duplicates": 0, "rejected": [], "retry_after_s": 60}';
begin
  perform test.reset();
  update public.crashlytics_settings set max_calls_per_minute = 2;
  perform test.expect(test.ingest(jsonb_build_array(test.item('event')), v_install), test.answer(1, 0), 'call 1');
  perform test.expect(test.ingest(jsonb_build_array(test.item('event')), v_install), test.answer(1, 0), 'call 2');
  update public.crashlytics_installs set last_seen_at = now() - interval '1 hour', model = 'Pixel 7';

  v_items := jsonb_build_array(test.item('event'), test.item('session'), test.item('crash', '{"fatal": true}'),
                               test.item('trace'), test.item('user_property'), test.item('event', '{"name": "1bad"}'));
  perform test.expect(test.ingest(v_items, v_install), v_limited::jsonb, 'call 3, as the window started now()');
  perform test.expect((select count(*) from public.crashlytics_events), 2::bigint, 'events');
  perform test.expect((select count(*) from public.crashlytics_sessions), 0::bigint, 'sessions');
  perform test.expect((select count(*) from public.crashlytics_crashes), 0::bigint, 'crashes');
  perform test.expect((select count(*) from public.crashlytics_issues), 0::bigint, 'issues');
  perform test.expect((select count(*) from public.crashlytics_traces), 0::bigint, 'traces');
  perform test.expect((select row(properties, last_seen_at, model)::text from public.crashlytics_installs),
                      row('{}'::jsonb, now() - interval '1 hour', 'Pixel 7')::text, 'the install');

  update public.crashlytics_installs set rate_window_started_at = now() - interval '45.5 seconds';
  perform test.expect(test.ingest(v_items, v_install) -> 'retry_after_s', '15'::jsonb, '14.5 seconds left, rounded up');
  update public.crashlytics_installs set rate_window_started_at = now() - interval '59.9 seconds';
  perform test.expect(test.ingest(v_items, v_install) -> 'retry_after_s', '1'::jsonb, 'a tenth of a second left');

  perform test.expect(test.ingest(jsonb_build_array(test.item('event')), md5('other')::uuid), test.answer(1, 0),
                      'another install has its own count');

  update public.crashlytics_installs set rate_window_started_at = now() - interval '60 seconds' where install_id = v_install;
  perform test.expect(test.ingest(v_items, v_install), test.answer(5, 0, '[{"index": 5, "reason": "event name"}]'),
                      'a minute later');
  perform test.expect((select row(rate_window_calls, rate_window_started_at)::text from public.crashlytics_installs
                        where install_id = v_install), row(1, now())::text, 'a new window');

  update public.crashlytics_settings set max_calls_per_minute = 3;
  perform test.expect(test.ingest(jsonb_build_array(test.item('event')), v_install), test.answer(1, 0),
                      'a higher limit applies at once');
end
$$;

-- =============================================================================
-- Ingest: the install
-- =============================================================================

\echo '== a crash keeps the revision of the build that crashed'
do $$
declare
  v_batch jsonb := test.batch(jsonb_build_array(
    test.item('crash', '{"id": "00000000-0000-4000-8000-000000000001"}'),
    test.item('crash', '{"id": "00000000-0000-4000-8000-000000000002", "app": {"version": "1.3.0", "revision": "0ldc0de"}}'),
    test.item('crash', '{"id": "00000000-0000-4000-8000-000000000003", "app": {"version": "1.3.0"}}')));
begin
  perform test.reset();
  perform public.crashlytics_ingest(jsonb_set(v_batch, '{app,revision}', to_jsonb(repeat('f', 64))));
  perform test.expect((select array_agg(app_revision order by id) from public.crashlytics_crashes),
                      array[repeat('f', 64), '0ldc0de', null], 'the batch''s, its own, and none for an older build without one');
  perform test.expect_refused(jsonb_set(v_batch, '{app,revision}', to_jsonb(repeat('f', 65))), 'invalid app');
  perform test.expect_refused(jsonb_set(v_batch, '{app,revision}', '7'), 'invalid app');
end
$$;

\echo '== the install keeps its first sighting, the latest device, app and user_id, and the signed-in user'
do $$
declare
  v_other jsonb;
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(test.item('event', '{"user_id": "u-1"}')));
  update public.crashlytics_installs set first_seen_at = now() - interval '30 days', last_seen_at = now() - interval '1 day';

  -- Another device and version for the same install: an app update, an OS update.
  v_other := test.batch(jsonb_build_array(
    test.item('event', jsonb_build_object('user_id', 'u-2', 'at', test.iso(now() - interval '1 minute'))),
    test.item('crash', jsonb_build_object('user_id', 'u-old', 'at', test.iso(now() - interval '2 days'),
                                          'app', '{"version": "1.3.0", "build": "30", "package": null}'::jsonb)),
    test.item('event', jsonb_build_object('user_id', 'u-later', 'at', test.iso(now()), 'name', '1bad'))))
    || '{"app": {"version": "1.5.0", "build": "40", "package": "com.example.app"},
         "device": {"platform": "ios", "os_version": "18.2", "model": "iPhone15,2", "manufacturer": "Apple", "locale": "en_US"}}';
  perform public.crashlytics_ingest(v_other);
  perform test.expect((select to_jsonb(i) - 'properties' - 'rate_window_started_at' - 'rate_window_calls'
                         from public.crashlytics_installs i),
                      jsonb_build_object('install_id', test.install(), 'first_seen_at', now() - interval '30 days',
                                         'last_seen_at', now(), 'user_id', 'u-2', 'auth_user_id', null, 'platform', 'ios',
                                         'os_version', '18.2', 'model', 'iPhone15,2', 'manufacturer', 'Apple',
                                         'locale', 'en_US', 'country', 'US', 'app_version', '1.5.0', 'app_build', '40'),
                      'the install: the user of the latest valid item, the batch''s app');
  perform test.expect((select row(app_version, app_build, app_package, user_id)::text from public.crashlytics_crashes),
                      '(1.3.0,30,,u-old)', 'the crash keeps its own app and user');
  perform test.expect((select row(first_version, last_version)::text from public.crashlytics_issues),
                      '(1.3.0,1.3.0)', 'so does its issue');
  perform test.expect((select string_agg(user_id || ':' || app_version, ' ' order by occurred_at) from public.crashlytics_events),
                      'u-2:1.5.0 u-1:1.4.0', 'each event its own user and the batch''s app');

  -- Signed out: the latest item says so.
  perform test.ingest(jsonb_build_array(test.item('event', '{"user_id": "u-3"}'),
                                        test.item('event', jsonb_build_object('at', test.iso(now() + interval '1 second')))));
  perform test.expect((select user_id from public.crashlytics_installs), null, 'user_id after signing out');
  perform test.ingest(jsonb_build_array(test.item('event', '{"user_id": "u-4", "name": "1bad"}')));
  perform test.expect((select user_id from public.crashlytics_installs), null, 'no valid item, no change');

  -- auth.uid(), when there is one.
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform test.ingest(jsonb_build_array(test.item('event')));
  perform test.act_as('postgres');
  perform test.expect((select auth_user_id from public.crashlytics_installs), md5('alice')::uuid, 'signed in as alice');
  perform test.act_as('anon');
  perform test.ingest(jsonb_build_array(test.item('event')));
  perform test.act_as('postgres');
  perform test.expect((select auth_user_id from public.crashlytics_installs), md5('alice')::uuid, 'then with the anon key');
  perform set_config('request.jwt.claims', '', true);
  perform test.ingest(jsonb_build_array(test.item('event')));
  perform test.expect((select auth_user_id from public.crashlytics_installs), md5('alice')::uuid, 'then with no JWT');
  perform set_config('request.jwt.claims', '{"sub": "user_2abc"}', true);
  perform test.expect(test.ingest(jsonb_build_array(test.item('event'))), test.answer(1, 0), 'a sub that is not a uuid');
  perform set_config('request.jwt.claims', 'not json', true);
  perform test.expect(test.ingest(jsonb_build_array(test.item('event'))), test.answer(1, 0), 'claims that are not JSON');
  perform test.expect((select auth_user_id from public.crashlytics_installs), md5('alice')::uuid, 'then with those');
  perform test.act_as('authenticated', md5('bob')::uuid);
  perform test.ingest(jsonb_build_array(test.item('event')));
  perform test.act_as('postgres');
  perform test.expect((select auth_user_id from public.crashlytics_installs), md5('bob')::uuid, 'then as bob');
end
$$;

\echo '== the country of an install: of the request''s IP, else of its locale; the IP is stored nowhere'
-- The country of the install after a batch from p_ip with p_locale.
create function test.country_of(p_ip text, p_locale text) returns text language plpgsql as $$
begin
  perform set_config('request.headers', case when p_ip is null then '{"host": "db"}'::jsonb
                                             else jsonb_build_object('cf-connecting-ip', p_ip) end::text, true);
  perform test.act_as('anon');
  perform test.expect(public.crashlytics_ingest(jsonb_set(test.batch(jsonb_build_array(test.item('event'), test.item('crash'))),
                                                          '{device,locale}', coalesce(to_jsonb(p_locale), 'null'))),
                      test.answer(2, 0), format('the batch from %s', p_ip));
  perform test.act_as('postgres');
  return (select country from public.crashlytics_installs);
end
$$;
do $$
declare
  v_table text;
  v_rows bigint;
begin
  perform test.reset();
  perform test.expect(test.country_of('203.0.113.7', 'pt_BR'), 'BR', 'no country database');
  insert into public.crashlytics_geoip (ip_from, ip_to, country) values
    ('0.0.0.0', '0.255.255.255', 'ZZ'),
    ('198.51.100.0', '198.51.100.255', 'FR'),
    ('203.0.113.0', '203.0.113.127', 'DE'),
    ('2001:db8::', '2001:db8::ffff', 'JP');

  perform test.expect(test.country_of('203.0.113.0', 'pt_BR'), 'DE', 'the first IP of a range');
  perform test.expect(test.country_of('203.0.113.127', 'pt_BR'), 'DE', 'the last IP of a range');
  perform test.expect(test.country_of('2001:db8::7', 'pt_BR'), 'JP', 'an IPv6');
  perform test.expect(test.country_of('203.0.113.128', 'pt_BR'), 'BR', 'an IPv4 past the last range');
  perform test.expect(test.country_of('198.51.101.1', 'pt_BR'), 'BR', 'an IPv4 between ranges');
  perform test.expect(test.country_of('2001:db7::1', 'pt_BR'), 'BR', 'an IPv6 before every IPv6 range');
  perform test.expect(test.country_of('0.0.0.1', 'pt_BR'), 'BR', 'a range of no country');
  perform test.expect(test.country_of('not an ip', 'pt_BR'), 'BR', 'a header that is not an IP');
  perform test.expect(test.country_of(null, 'pt_BR'), 'BR', 'no such header');

  perform test.expect(test.country_of(null, 'zh_Hans_CN'), 'CN', 'a locale with a script');
  perform test.expect(test.country_of(null, 'en-GB'), 'GB', 'a locale with a hyphen');
  perform test.expect(test.country_of(null, 'pt'), null, 'a locale with no region');
  perform test.expect(test.country_of(null, 'es_419'), null, 'a region that is not a country');
  perform test.expect(test.country_of(null, null), null, 'no locale');

  perform test.expect(test.country_of('203.0.113.7', 'pt_BR'), 'DE', 'the latest call');
  perform test.expect((select string_agg(table_name || '.' || column_name, ' ' order by table_name, column_name)
                         from information_schema.columns
                        where table_schema = 'public' and table_name like 'crashlytics\_%' and udt_name in ('inet', 'cidr')),
                      'crashlytics_geoip.ip_from crashlytics_geoip.ip_to', 'columns of IP addresses');
  for v_table in select c.oid::regclass::text from pg_class c
                  where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and c.relname like 'crashlytics\_%' loop
    execute format('select count(*) from %s t where t::text like ''%%203.0.113.7%%''', v_table) into v_rows;
    perform test.expect(v_rows, 0::bigint, format('rows of %s with the IP', v_table));
  end loop;
end
$$;

-- =============================================================================
-- Ingest: sessions
-- =============================================================================

\echo '== a session is upserted: last_seen_at only moves forward, never another install''s'
do $$
declare
  v_id uuid := gen_random_uuid();
  v_item jsonb := test.item('session', jsonb_build_object('id', v_id, 'at', test.iso(now() - interval '1 hour'),
                                                          'last_seen_at', test.iso(now() - interval '30 minutes')));
begin
  perform test.reset();
  perform test.expect(test.ingest(jsonb_build_array(v_item)), test.answer(1, 0), 'new');
  perform test.expect(test.ingest(jsonb_build_array(v_item)), test.answer(0, 1), 'again');
  perform test.expect(test.ingest(jsonb_build_array(v_item || jsonb_build_object('last_seen_at', test.iso(now() - interval '10 minutes'),
                                                                                 'user_id', 'u-1'))),
                      test.answer(1, 0), 'seen later, signed in');
  perform test.expect(test.ingest(jsonb_build_array(v_item || jsonb_build_object('last_seen_at', test.iso(now() - interval '20 minutes'),
                                                                                 'user_id', 'u-2'))),
                      test.answer(0, 1), 'an older copy');
  perform test.expect((select row(started_at, last_seen_at, user_id)::text from public.crashlytics_sessions),
                      row(now() - interval '1 hour', now() - interval '10 minutes', 'u-1')::text, 'the session');

  -- Three copies in one batch: the latest wins.
  perform test.expect(test.ingest(jsonb_build_array(
                        v_item || jsonb_build_object('last_seen_at', test.iso(now() - interval '2 minutes'), 'user_id', 'u-3'),
                        v_item || jsonb_build_object('last_seen_at', test.iso(now() - interval '1 minute'), 'user_id', 'u-4'),
                        v_item || jsonb_build_object('last_seen_at', test.iso(now() - interval '3 minutes'), 'user_id', 'u-5'))),
                      test.answer(1, 2), 'three copies in a batch');
  perform test.expect((select row(last_seen_at, user_id)::text from public.crashlytics_sessions),
                      row(now() - interval '1 minute', 'u-4')::text, 'the latest copy');

  perform test.expect(test.ingest(jsonb_build_array(v_item || jsonb_build_object('last_seen_at', test.iso(now()))),
                                  md5('intruder')::uuid),
                      test.answer(0, 1), 'another install with the same session id');
  perform test.expect((select row(install_id, last_seen_at)::text from public.crashlytics_sessions),
                      row(test.install(), now() - interval '1 minute')::text, 'untouched by the other install');

  perform test.ingest(jsonb_build_array(test.item('session', jsonb_build_object('at', test.iso(now()),
                                                                                'last_seen_at', test.iso(now() - interval '1 hour')))));
  perform test.expect((select count(*) from public.crashlytics_sessions where last_seen_at = started_at and started_at = now()),
                      1::bigint, 'a last_seen_at before at is at');
end
$$;

\echo '== engagement_ms never goes back, and is 0 from an app that does not send it'
do $$
declare
  v_item jsonb := test.item('session', jsonb_build_object('at', test.iso(now() - interval '1 hour')));
  v_seen interval;
  v_sent jsonb;
  v_stored bigint;
begin
  perform test.reset();
  for v_seen, v_sent, v_stored in values
    (interval '9 minutes', null::jsonb, 0::bigint),
    (interval '8 minutes', 'null', 0),
    (interval '7 minutes', '60000', 60000),
    -- An older copy, late.
    (interval '8 minutes', '50000', 60000),
    -- Seen later with less: a broken client, not a shorter session.
    (interval '6 minutes', '30000', 60000),
    (interval '5 minutes', null, 60000),
    (interval '4 minutes', '90000.4', 90000),
    (interval '3 minutes', '9223372036854775807', 9223372036854775807) loop
    perform test.ingest(jsonb_build_array(v_item || jsonb_build_object('last_seen_at', test.iso(now() - v_seen))
                                          || case when v_sent is null then '{}' else jsonb_build_object('engagement_ms', v_sent) end));
    perform test.expect((select engagement_ms from public.crashlytics_sessions), v_stored,
                        format('after engagement_ms %s, seen %s ago', v_sent, v_seen));
  end loop;
end
$$;

\echo '== a fatal crash marks its session crashed, whichever arrives first'
do $$
declare
  s uuid[] := array(select gen_random_uuid() from generate_series(1, 8));
begin
  perform test.reset();
  -- 1: the session, then the crash in a later batch.
  perform test.ingest(jsonb_build_array(test.item('session', jsonb_build_object('id', s[1]))));
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('session_id', s[1], 'fatal', true))));
  -- 2: the crash, then the session, in one batch.
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('session_id', s[2], 'fatal', true)),
                                        test.item('session', jsonb_build_object('id', s[2]))));
  -- 3: the session, then the crash, in one batch.
  perform test.ingest(jsonb_build_array(test.item('session', jsonb_build_object('id', s[3])),
                                        test.item('crash', jsonb_build_object('session_id', s[3], 'fatal', true))));
  -- 4: the crash, then the session in a later batch (a native crash read at the next launch).
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('session_id', s[4], 'fatal', true))));
  perform test.ingest(jsonb_build_array(test.item('session', jsonb_build_object('id', s[4]))));
  -- 5: a non-fatal crash.
  perform test.ingest(jsonb_build_array(test.item('session', jsonb_build_object('id', s[5])),
                                        test.item('crash', jsonb_build_object('session_id', s[5], 'fatal', false))));
  -- 6: a fatal crash of another install with the same session id, before and after.
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('session_id', s[6], 'fatal', true))),
                      md5('intruder')::uuid);
  perform test.ingest(jsonb_build_array(test.item('session', jsonb_build_object('id', s[6]))));
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('session_id', s[6], 'fatal', true))),
                      md5('intruder')::uuid);
  -- 7: crashed, then seen again.
  perform test.ingest(jsonb_build_array(test.item('session', jsonb_build_object('id', s[7])),
                                        test.item('crash', jsonb_build_object('session_id', s[7], 'fatal', true))));
  perform test.ingest(jsonb_build_array(test.item('session', jsonb_build_object('id', s[7], 'last_seen_at',
                                                                                test.iso(now() + interval '1 minute')))));
  -- 8: a fatal crash with no session.
  perform test.ingest(jsonb_build_array(test.item('crash', '{"fatal": true, "session_id": null}'),
                                        test.item('session', jsonb_build_object('id', s[8]))));

  perform test.expect((select string_agg(array_position(s, id) || ':' || crashed, ' ' order by array_position(s, id))
                         from public.crashlytics_sessions),
                      '1:true 2:true 3:true 4:true 5:false 6:false 7:true 8:false', 'crashed, per session');
end
$$;

-- =============================================================================
-- Ingest: issues
-- =============================================================================

\echo '== crashes group into issues by fingerprint'
do $$
declare
  v_a text := repeat('a', 64);
  v_b text := repeat('b', 64);
  v_issue public.crashlytics_issues;
begin
  perform test.reset();
  perform test.expect(test.ingest(jsonb_build_array(
    test.item('crash', jsonb_build_object('fingerprint', v_a, 'at', test.iso(now() - interval '1 day'))),
    test.item('crash', jsonb_build_object('fingerprint', v_b, 'kind', 'signal', 'title', 'libapp.so - 0x1e26d7',
                                          'subtitle', 'SIGSEGV: SEGV_MAPERR', 'exception_type', 'SIGSEGV', 'fatal', true)),
    test.item('crash', jsonb_build_object('fingerprint', v_a, 'at', test.iso(now() - interval '2 days'),
                                          'title', 'first title', 'subtitle', null, 'kind', 'flutter',
                                          'app', '{"version": "1.3.0", "build": "30"}'::jsonb)))),
    test.answer(3, 0), 'three crashes');
  perform test.expect((select count(*) from public.crashlytics_issues), 2::bigint, 'two issues');

  v_issue := test.issue(v_a);
  perform test.expect(to_jsonb(v_issue) - 'id' - 'fingerprint' - 'closed_at' - 'notes',
                      jsonb_build_object('title', 'first title', 'subtitle', null, 'kind', 'flutter', 'fatal', false,
                                         'status', 'open', 'crash_count', 2,
                                         'first_seen_at', now() - interval '2 days', 'first_version', '1.3.0',
                                         'last_seen_at', now() - interval '1 day', 'last_version', '1.4.0'),
                      'the issue of a: named after its first crash');
  perform test.expect((select count(*) from public.crashlytics_crashes where issue_id = v_issue.id), 2::bigint, 'its crashes');
  perform test.expect(to_jsonb(test.issue(v_b)) - 'id' - 'fingerprint' - 'closed_at' - 'notes'
                        - 'first_seen_at' - 'last_seen_at',
                      jsonb_build_object('title', 'libapp.so - 0x1e26d7', 'subtitle', 'SIGSEGV: SEGV_MAPERR', 'kind', 'signal',
                                         'fatal', true, 'status', 'open', 'crash_count', 1,
                                         'first_version', '1.4.0', 'last_version', '1.4.0'),
                      'the issue of b');

  -- Later: an older crash from an older version (a native report read late), a newer one, a fatal one.
  perform test.ingest(jsonb_build_array(
    test.item('crash', jsonb_build_object('fingerprint', v_a, 'at', test.iso(now() - interval '3 days'),
                                          'app', '{"version": "1.2.0", "build": "20"}'::jsonb)),
    test.item('crash', jsonb_build_object('fingerprint', v_a, 'at', test.iso(now() - interval '1 hour'), 'fatal', true,
                                          'title', 'other title'))));
  perform test.expect(to_jsonb(test.issue(v_a)) - 'id' - 'fingerprint' - 'closed_at' - 'notes',
                      jsonb_build_object('title', 'first title', 'subtitle', null, 'kind', 'flutter', 'fatal', true,
                                         'status', 'open', 'crash_count', 4,
                                         'first_seen_at', now() - interval '3 days', 'first_version', '1.2.0',
                                         'last_seen_at', now() - interval '1 hour', 'last_version', '1.4.0'),
                      'the issue of a, later');
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('fingerprint', v_a, 'fatal', false,
                                                                              'at', test.iso(now() - interval '2 hours')))));
  perform test.expect(row((test.issue(v_a)).fatal, (test.issue(v_a)).last_seen_at, (test.issue(v_a)).crash_count)::text,
                      row(true, now() - interval '1 hour', 5)::text, 'fatal stays, last_seen_at does not go back');
  perform test.expect_counts_true();
end
$$;

\echo '== a closed issue regresses on a new crash from since it was closed, a muted one stays muted, a duplicate changes neither'
do $$
declare
  v_crash jsonb := test.item('crash');
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(v_crash));
  update public.crashlytics_issues set status = 'closed', closed_at = now() - interval '1 day';
  perform test.ingest(jsonb_build_array(v_crash));
  perform test.expect(row((test.issue(repeat('a', 64))).status, (test.issue(repeat('a', 64))).crash_count)::text,
                      '(closed,1)', 'a duplicate');
  -- New here, but from before the issue was closed.
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('at', test.iso(now() - interval '25 hours'))),
                                        test.item('crash', jsonb_build_object('at', test.iso(now() - interval '1 day 1 second')))));
  perform test.expect(row((test.issue(repeat('a', 64))).status, (test.issue(repeat('a', 64))).crash_count)::text,
                      '(closed,3)', 'new crashes from before it was closed, counted');
  -- One from before and one from exactly when it was closed.
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('at', test.iso(now() - interval '2 days'))),
                                        test.item('crash', jsonb_build_object('at', test.iso(now() - interval '1 day')))));
  perform test.expect(row((test.issue(repeat('a', 64))).status, (test.issue(repeat('a', 64))).crash_count,
                          (test.issue(repeat('a', 64))).closed_at)::text,
                      row('regressed', 5, now() - interval '1 day')::text, 'a crash from since it was closed');
  perform test.ingest(jsonb_build_array(test.item('crash')));
  perform test.expect((test.issue(repeat('a', 64))).status, 'regressed', 'regressed stays regressed');

  -- Closed with no closed_at (by hand): any new crash regresses it.
  update public.crashlytics_issues set status = 'closed', closed_at = null;
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('at', test.iso(now() - interval '30 days')))));
  perform test.expect((test.issue(repeat('a', 64))).status, 'regressed', 'closed without closed_at');

  update public.crashlytics_issues set status = 'muted';
  perform test.ingest(jsonb_build_array(test.item('crash', '{"fatal": true}')));
  perform test.expect(row((test.issue(repeat('a', 64))).status, (test.issue(repeat('a', 64))).crash_count)::text,
                      '(muted,8)', 'muted, counted');
  perform test.expect_counts_true();
end
$$;

-- =============================================================================
-- Ingest: user properties
-- =============================================================================

\echo '== user properties merge, null removes, at most 25 per install'
do $$
begin
  perform test.reset();
  perform test.expect(test.ingest(jsonb_build_array(test.item('user_property'))), test.answer(1, 0), 'set');
  perform test.expect(test.ingest(jsonb_build_array(test.item('user_property'))), test.answer(0, 1), 'set to the same');
  perform test.expect(test.ingest(jsonb_build_array(test.item('user_property', '{"name": "plan", "value": "free"}'),
                                                    test.item('user_property', '{"name": "level", "value": "3"}'))),
                      test.answer(2, 0), 'changed and added');
  perform test.expect((select properties from public.crashlytics_installs), '{"plan": "free", "level": "3"}'::jsonb, 'merged');
  perform test.expect(test.ingest(jsonb_build_array(test.item('user_property', '{"name": "plan", "value": null}'),
                                                    test.item('user_property', '{"name": "plan", "value": null}'))),
                      test.answer(1, 1), 'removed, then removed again');
  perform test.expect((select properties from public.crashlytics_installs), '{"level": "3"}'::jsonb, 'removed');
  perform test.expect(test.ingest(jsonb_build_array(test.item('user_property', '{"name": "plan", "value": "pro"}'),
                                                    test.item('user_property', '{"name": "plan", "value": "max"}'))),
                      test.answer(2, 0), 'set twice in a batch');
  perform test.expect((select properties ->> 'plan' from public.crashlytics_installs), 'max', 'the later wins');

  -- Up to 25.
  perform test.ingest((select jsonb_agg(test.item('user_property', jsonb_build_object('name', 'p' || n, 'value', 'v')))
                         from generate_series(1, 23) n));
  perform test.expect((select count(*) from public.crashlytics_installs, jsonb_object_keys(properties)), 25::bigint, '25');
  perform test.expect(test.ingest(jsonb_build_array(
                        test.item('user_property', '{"name": "p24", "value": "v"}'),
                        test.item('event', '{"name": "1bad"}'),
                        test.item('user_property', '{"name": "p1", "value": "changed"}'),
                        test.item('user_property', '{"name": "p2", "value": null}'),
                        test.item('user_property', '{"name": "p25", "value": "v"}'),
                        test.item('user_property', '{"name": "p26", "value": "v"}'))),
                      test.answer(3, 0, '[{"index": 0, "reason": "user_property limit"}, {"index": 1, "reason": "event name"},
                                         {"index": 5, "reason": "user_property limit"}]'),
                      'the 26th is refused, a change is not, a removal makes room');
  perform test.expect((select properties - array(select 'p' || n from generate_series(3, 23) n)
                         from public.crashlytics_installs),
                      '{"plan": "max", "level": "3", "p1": "changed", "p25": "v"}'::jsonb, 'the properties');
  perform test.expect((select count(*) from public.crashlytics_installs, jsonb_object_keys(properties)), 25::bigint,
                      'still 25');

  perform test.ingest(jsonb_build_array(test.item('user_property', '{"name": "plan", "value": "x"}')), md5('other')::uuid);
  perform test.expect((select properties from public.crashlytics_installs where install_id = md5('other')::uuid),
                      '{"plan": "x"}'::jsonb, 'per install');
end
$$;

\echo '== 500 items in one batch'
do $$
declare
  v_items jsonb;
  v_started timestamptz;
begin
  perform test.reset();
  v_items := (select jsonb_agg(case n % 5
                                 when 0 then test.item('event', jsonb_build_object('session_id', md5('s' || n % 50)::uuid))
                                 when 1 then test.item('crash', jsonb_build_object('fingerprint', md5('f' || (n / 5) % 20) || md5('f'),
                                                                                   'fatal', n % 2 = 0,
                                                                                   'session_id', md5('s' || n % 50)::uuid))
                                 when 2 then test.item('trace')
                                 when 3 then test.item('session', jsonb_build_object('id', md5('session' || n)::uuid))
                                 else test.item('user_property', jsonb_build_object('name', 'p' || n % 25, 'value', 'v' || n))
                               end)
                from generate_series(0, 499) n);
  v_started := clock_timestamp();
  perform test.expect(test.ingest(v_items), test.answer(500, 0), 'the first time');
  -- Each of the 5 properties is set 20 times in the batch, so sending it
  -- again changes each of them 20 times again; the rest are duplicates.
  perform test.expect(test.ingest(v_items), test.answer(100, 400), 'again');
  perform test.expect(clock_timestamp() - v_started < interval '10 seconds', true, 'both calls take under 10 seconds');
  perform test.expect((select count(*) from public.crashlytics_issues), 20::bigint, 'issues');
  perform test.expect((select sum(crash_count) from public.crashlytics_issues), 100::numeric, 'crash_count');
  perform test.expect_counts_true();
end
$$;

-- =============================================================================
-- Admins
-- =============================================================================

\echo '== crashlytics_is_admin is true for the users in crashlytics_admins'
do $$
begin
  insert into public.crashlytics_admins (user_id) values (md5('alice')::uuid);
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform test.expect(public.crashlytics_is_admin(), true, 'alice');
  perform test.act_as('authenticated', md5('bob')::uuid);
  perform test.expect(public.crashlytics_is_admin(), false, 'bob');
  perform test.act_as('authenticated');
  perform test.expect(public.crashlytics_is_admin(), false, 'no sub');
  perform set_config('request.jwt.claims', '{"sub": "user_2abc"}', true);
  perform test.expect(public.crashlytics_is_admin(), false, 'a sub that is not a uuid');
  perform test.act_as('postgres');

  delete from auth.users where id = md5('alice')::uuid;
  perform test.expect((select count(*) from public.crashlytics_admins), 0::bigint, 'deleting the user deletes the admin');
  insert into auth.users (id) values (md5('alice')::uuid);
end
$$;

-- =============================================================================
-- Symbolication
-- =============================================================================

\echo '== crashlytics_symbolicate moves a crash to the issue of its new fingerprint and deletes an emptied issue'
do $$
declare
  v_old text := repeat('c', 64);
  v_new text := repeat('d', 64);
  v_one jsonb := test.item('crash', jsonb_build_object('fingerprint', v_old, 'obfuscated', true, 'build_id', 'b1',
                                                       'kind', 'signal', 'fatal', true, 'at', test.iso(now() - interval '2 days'),
                                                       'app', '{"version": "1.3.0", "build": "30"}'::jsonb));
  v_two jsonb := test.item('crash', jsonb_build_object('fingerprint', v_old, 'obfuscated', true, 'build_id', 'b1',
                                                       'kind', 'signal', 'at', test.iso(now() - interval '1 day')));
  v_three jsonb := test.item('crash', jsonb_build_object('fingerprint', v_old, 'obfuscated', true, 'build_id', 'b2',
                                                         'kind', 'signal'));
  v_frames jsonb := '[{"symbol": "Cart::checkout()", "file": "cart.cc", "line": 12, "module": "libapp.so", "in_app": true}]';
  v_issue bigint;
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(v_one, v_two, v_three, test.item('crash', '{"obfuscated": true, "build_id": "b1"}')));
  -- The last one already has its readable trace.
  update public.crashlytics_crashes set symbolicated_stack_trace = 'done' where fingerprint = repeat('a', 64);

  perform test.act_as('service_role');
  perform test.expect((select array_agg(id::text order by occurred_at) from public.crashlytics_unsymbolicated()),
                      array[v_one ->> 'id', v_two ->> 'id', v_three ->> 'id'], 'unsymbolicated, oldest first');
  perform test.expect((select array_agg(id::text order by occurred_at) from public.crashlytics_unsymbolicated('b1')),
                      array[v_one ->> 'id', v_two ->> 'id'], 'of one build');
  perform test.expect((select array_agg(id::text) from public.crashlytics_unsymbolicated(null, 1)),
                      array[v_one ->> 'id'], 'at most p_limit');
  perform test.expect((select array_agg(id::text) from public.crashlytics_unsymbolicated('nope')), null, 'an unknown build');
  perform test.expect((select to_jsonb(c) ? 'stack_trace' and to_jsonb(c) ? 'frames' and to_jsonb(c) ? 'build_id'
                         from public.crashlytics_unsymbolicated() c limit 1), true, 'whole rows');

  v_issue := public.crashlytics_symbolicate((v_one ->> 'id')::uuid, 'readable trace', v_frames, v_new,
                                            'cart.cc - Cart::checkout()', 'SIGSEGV: SEGV_MAPERR');
  perform test.act_as('postgres');
  perform test.expect((select to_jsonb(c) - 'received_at' - 'id' - 'install_id' - 'occurred_at' - 'keys' - 'logs' - 'message'
                         - 'reason' - 'session_id' - 'user_id' - 'exception_type' - 'platform' - 'os_version' - 'model'
                         from public.crashlytics_crashes c where c.id = (v_one ->> 'id')::uuid),
                      jsonb_build_object('issue_id', v_issue, 'fatal', true, 'kind', 'signal',
                                         'stack_trace', v_one -> 'stack_trace', 'symbolicated_stack_trace', 'readable trace',
                                         'frames', v_frames, 'fingerprint', v_new, 'title', 'cart.cc - Cart::checkout()',
                                         'subtitle', 'SIGSEGV: SEGV_MAPERR', 'obfuscated', true, 'build_id', 'b1',
                                         'app_version', '1.3.0', 'app_build', '30', 'app_package', null,
                                         'app_revision', null),
                      'the symbolicated crash');
  perform test.expect(to_jsonb(test.issue(v_new)) - 'closed_at' - 'notes',
                      jsonb_build_object('id', v_issue, 'fingerprint', v_new, 'title', 'cart.cc - Cart::checkout()',
                                         'subtitle', 'SIGSEGV: SEGV_MAPERR', 'kind', 'signal', 'fatal', true, 'status', 'open',
                                         'crash_count', 1, 'first_seen_at', now() - interval '2 days', 'first_version', '1.3.0',
                                         'last_seen_at', now() - interval '2 days', 'last_version', '1.3.0'),
                      'the new issue');
  perform test.expect((test.issue(v_old)).crash_count, 2::bigint, 'the old issue counts one less');
  perform test.expect_counts_true();

  perform test.act_as('service_role');
  perform test.expect((select array_agg(id::text order by occurred_at) from public.crashlytics_unsymbolicated()),
                      array[v_two ->> 'id', v_three ->> 'id'], 'unsymbolicated after one');
  perform test.expect(public.crashlytics_symbolicate((v_two ->> 'id')::uuid, 'readable 2', v_frames, v_new, 'other', null),
                      v_issue, 'the second one, into the same issue');
  perform test.expect(public.crashlytics_symbolicate((v_three ->> 'id')::uuid, 'readable 3', v_frames, v_new, 'other', null),
                      v_issue, 'the third one');
  perform test.expect((select count(*) from public.crashlytics_unsymbolicated()), 0::bigint, 'none left');
  perform test.act_as('postgres');
  perform test.expect((select count(*) from public.crashlytics_issues where fingerprint = v_old), 0::bigint,
                      'the emptied issue is deleted');
  perform test.expect(to_jsonb(test.issue(v_new)) - 'id' - 'fingerprint' - 'closed_at' - 'notes' - 'subtitle',
                      jsonb_build_object('title', 'cart.cc - Cart::checkout()', 'kind', 'signal', 'fatal', true,
                                         'status', 'open', 'crash_count', 3,
                                         'first_seen_at', now() - interval '2 days', 'first_version', '1.3.0',
                                         'last_seen_at', now(), 'last_version', '1.4.0'),
                      'the new issue keeps its title and counts three');

  -- Again with the same arguments: nothing changes.
  perform test.act_as('service_role');
  perform public.crashlytics_symbolicate((v_three ->> 'id')::uuid, 'readable 3', v_frames, v_new, 'other', null);
  perform test.act_as('postgres');
  perform test.expect((test.issue(v_new)).crash_count, 3::bigint, 'symbolicated twice');

  -- Into an issue that exists, out of one that keeps crashes.
  perform test.act_as('service_role');
  perform test.expect(public.crashlytics_symbolicate((v_three ->> 'id')::uuid, 'readable 3', v_frames, repeat('a', 64),
                                                     'other', null),
                      (test.issue(repeat('a', 64))).id, 'into an issue that exists');
  perform test.act_as('postgres');
  perform test.expect(row((test.issue(v_new)).crash_count, (test.issue(repeat('a', 64))).crash_count)::text, '(2,2)',
                      'both issues counted');
  perform test.expect_counts_true();

  -- The app sends the batch again (its answer was lost): the crashes are
  -- duplicates, and no issue comes back for the old fingerprint.
  perform test.expect(test.ingest(jsonb_build_array(v_one, v_two, v_three)), test.answer(0, 3), 'the batch again');
  perform test.expect((select count(*) from public.crashlytics_issues where fingerprint = v_old), 0::bigint,
                      'no issue for the old fingerprint');
  perform test.expect_counts_true();

  perform test.act_as('service_role');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null)',
                                   gen_random_uuid(), 'trace', '[]', v_new, 'title'), 'P0002');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, null, %L, %L, %L, null)',
                                   v_one ->> 'id', '[]', v_new, 'title'), '22023');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null)',
                                   v_one ->> 'id', 'trace', '{}', v_new, 'title'), '22023');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, null, %L, %L, null)',
                                   v_one ->> 'id', 'trace', v_new, 'title'), '22023');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null)',
                                   v_one ->> 'id', 'trace', '[{"line": "12"}]', v_new, 'title'), '22023');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null)',
                                   v_one ->> 'id', 'trace', '[{"line": 1e131071}]', v_new, 'title'), '22023');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null)',
                                   v_one ->> 'id', 'trace', '[{"extra": 1e131071}]', v_new, 'title'), '22023');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null)',
                                   v_one ->> 'id', 'trace', '[]', 'D' || repeat('d', 63), 'title'), '22023');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, null, %L, null)',
                                   v_one ->> 'id', 'trace', '[]', 'title'), '22023');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, null, null)',
                                   v_one ->> 'id', 'trace', '[]', v_new), '22023');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, %L)',
                                   v_one ->> 'id', 'trace', '[]', v_new, 'title', repeat('s', 201)), '22023');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null)',
                                   v_one ->> 'id', 'trace', '[]', v_new, repeat('t', 201)), '22023');
  perform test.expect(public.crashlytics_symbolicate((v_one ->> 'id')::uuid, 'readable trace', v_frames, v_new,
                                                     repeat('t', 200), 'SIGSEGV: SEGV_MAPERR'),
                      (test.issue(v_new)).id, 'a title of 200 characters');
  perform test.act_as('postgres');
  perform test.expect((select symbolicated_stack_trace from public.crashlytics_crashes where id = (v_one ->> 'id')::uuid),
                      'readable trace', 'a refused call changes nothing');
end
$$;

\echo '== crashlytics_unsymbolicated gives the app package each crash was fingerprinted with'
do $$
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(
    test.item('crash', '{"id": "00000000-0000-4000-8000-000000000001", "obfuscated": true}'),
    test.item('crash', '{"id": "00000000-0000-4000-8000-000000000002", "obfuscated": true,
                         "app": {"version": "1.3.0", "build": "30", "package": "com.example.old"}}'),
    test.item('crash', '{"id": "00000000-0000-4000-8000-000000000003", "obfuscated": true,
                         "app": {"version": "1.3.0", "build": "30"}}')));
  perform test.act_as('service_role');
  perform test.expect((select jsonb_object_agg(id, app_package) from public.crashlytics_unsymbolicated()),
                      '{"00000000-0000-4000-8000-000000000001": "com.example.app",
                        "00000000-0000-4000-8000-000000000002": "com.example.old",
                        "00000000-0000-4000-8000-000000000003": null}',
                      'the batch''s package, or that of the crash''s own app');
  perform test.act_as('postgres');
end
$$;

\echo '== crashlytics_unsymbolicated pages by (occurred_at, id), from where the last page ended'
do $$
declare
  v_t timestamptz := now() - interval '1 hour';
  v_ids uuid[];
  v_page uuid[];
  v_last public.crashlytics_crashes;
  v_seen uuid[] := '{}';
begin
  perform test.reset();
  -- Seven obfuscated crashes, three of them at v_t; 5 is of build b2.
  perform test.ingest((select jsonb_agg(test.item('crash', jsonb_build_object('id', x.id, 'obfuscated', true, 'build_id', x.b,
                                                                              'at', test.iso(x.at))))
                         from (values (md5('1')::uuid, 'b1', v_t), (md5('2')::uuid, 'b1', v_t), (md5('3')::uuid, 'b1', v_t),
                                      (md5('4')::uuid, 'b1', v_t - interval '1 minute'),
                                      (md5('5')::uuid, 'b2', v_t + interval '1 minute'),
                                      (md5('6')::uuid, 'b1', v_t + interval '2 minutes'),
                                      (md5('7')::uuid, 'b1', v_t + interval '3 minutes')) x(id, b, at)));
  -- 4, then the three at v_t by id, then 5, 6, 7.
  v_ids := (select array_agg(c.id order by c.occurred_at, c.id) from public.crashlytics_crashes c);

  perform test.act_as('service_role');
  loop
    v_page := (select array_agg(c.id order by c.occurred_at, c.id)
                 from public.crashlytics_unsymbolicated(null, 2, v_last.occurred_at, v_last.id) c);
    exit when v_page is null;
    perform test.expect(cardinality(v_page) <= 2, true, 'a page of at most 2');
    v_seen := v_seen || v_page;
    select * into v_last from public.crashlytics_crashes c where c.id = v_page[cardinality(v_page)];
  end loop;
  perform test.expect(v_seen, v_ids, 'pages of two: every crash once, in order');
  perform test.expect((select array_agg(c.id) from public.crashlytics_unsymbolicated(null, 10, v_t, v_ids[2]) c),
                      v_ids[3:7], 'after the first at v_t');
  perform test.expect((select array_agg(c.id) from public.crashlytics_unsymbolicated(null, 10, v_t) c),
                      v_ids[5:7], 'after every crash at v_t');
  perform test.expect((select array_agg(c.id) from public.crashlytics_unsymbolicated('b1', 10, v_t) c),
                      v_ids[6:7], 'of build b1, after v_t');
  perform test.expect((select array_agg(c.id) from public.crashlytics_unsymbolicated(p_limit => 0) c), null, 'a page of 0');
  perform public.crashlytics_symbolicate(v_ids[3], 'readable', '[]', repeat('a', 64), 'title', null);
  perform test.expect((select array_agg(c.id) from public.crashlytics_unsymbolicated() c),
                      v_ids[1:2] || v_ids[4:7], 'without the one symbolicated');
  perform test.act_as('postgres');
  perform test.expect(row(to_regprocedure('public.crashlytics_unsymbolicated(text, integer)'),
                          to_regprocedure('public.crashlytics_symbolicate(uuid, text, jsonb, text, text, text)'))::text,
                      '(,)', 'the signatures of the first version are gone');
end
$$;

\echo '== crashlytics_symbolicate regresses a closed issue it moves a crash from since it was closed into, as ingest does'
do $$
declare
  v_readable text := repeat('f', 64);
  -- Crashes of an obfuscated build: fingerprints of their own until symbolicated.
  v_before jsonb := test.item('crash', jsonb_build_object('fingerprint', repeat('1', 64), 'obfuscated', true,
                                                          'build_id', 'b2', 'at', test.iso(now() - interval '2 days 1 hour')));
  v_after jsonb := test.item('crash', jsonb_build_object('fingerprint', repeat('2', 64), 'obfuscated', true,
                                                         'build_id', 'b2', 'at', test.iso(now() - interval '1 day')));
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('fingerprint', v_readable,
                                                                              'at', test.iso(now() - interval '3 days')))));
  update public.crashlytics_issues set status = 'closed', closed_at = now() - interval '2 days';
  perform test.ingest(jsonb_build_array(v_before, v_after));

  perform test.act_as('service_role');
  perform public.crashlytics_symbolicate((v_before ->> 'id')::uuid, 'readable', '[]', v_readable, 'title', null);
  perform test.act_as('postgres');
  perform test.expect(row((test.issue(v_readable)).status, (test.issue(v_readable)).crash_count)::text,
                      '(closed,2)', 'a crash from before it was closed, counted');

  perform test.act_as('service_role');
  perform public.crashlytics_symbolicate((v_after ->> 'id')::uuid, 'readable', '[]', v_readable, 'title', null);
  perform test.act_as('postgres');
  perform test.expect(row((test.issue(v_readable)).status, (test.issue(v_readable)).crash_count,
                          (test.issue(v_readable)).closed_at)::text,
                      row('regressed', 3, now() - interval '2 days')::text, 'a crash from since it was closed');
end
$$;

\echo '== crashlytics_symbolicate sets exception_type when given, and takes at most 128 KiB of trace'
do $$
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object(
    'id', md5('J')::uuid, 'kind', 'jvm', 'exception_type', 'a.b', 'obfuscated', true))));
  perform public.crashlytics_symbolicate(md5('J')::uuid, 'readable', '[]', repeat('a', 64), 't', null);
  perform test.expect((select exception_type from public.crashlytics_crashes), 'a.b', 'no p_exception_type');
  perform public.crashlytics_symbolicate(md5('J')::uuid, repeat('é', 65536), '[]', repeat('a', 64), 't', null,
                                         'java.lang.IllegalStateException');
  perform test.expect((select row(exception_type, octet_length(symbolicated_stack_trace))::text
                         from public.crashlytics_crashes),
                      '(java.lang.IllegalStateException,131072)', 'p_exception_type, and 128 KiB of trace');
  perform public.crashlytics_symbolicate(md5('J')::uuid, 'again', '[]', repeat('a', 64), 't', null);
  perform test.expect((select exception_type from public.crashlytics_crashes), 'java.lang.IllegalStateException',
                      'kept when not given again');
  perform public.crashlytics_symbolicate(md5('J')::uuid, 'again', '[]', repeat('a', 64), 't', null, repeat('E', 1024));
  perform test.expect((select char_length(exception_type) from public.crashlytics_crashes), 1024, '1024 characters');

  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null)',
                                   md5('J')::uuid, repeat('é', 65536) || 'x', '[]', repeat('a', 64), 't'), '22023');
  perform test.expect_error(format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null, %L)',
                                   md5('J')::uuid, 'again', '[]', repeat('a', 64), 't', repeat('E', 1025)), '22023');
  perform test.expect((select row(char_length(exception_type), symbolicated_stack_trace)::text
                         from public.crashlytics_crashes), '(1024,again)', 'refused calls change nothing');
end
$$;

-- =============================================================================
-- Retention
-- =============================================================================

\echo '== crashlytics_prune deletes what is older than retention_days, the installs not seen since, then the issues left with no crash'
do $$
declare
  v_old text := test.iso(now() - interval '30 days 1 second');
  v_kept text := test.iso(now() - interval '30 days');
  v_a text := repeat('a', 64);
  v_b text := repeat('b', 64);
begin
  perform test.reset();
  update public.crashlytics_settings set retention_days = 30;
  perform test.ingest(jsonb_build_array(
    test.item('event', jsonb_build_object('at', v_old)),
    test.item('event', jsonb_build_object('at', v_kept)),
    test.item('trace', jsonb_build_object('at', v_old)),
    test.item('trace', jsonb_build_object('at', v_kept)),
    -- By when it started: still seen today, but started too long ago.
    test.item('session', jsonb_build_object('at', v_old, 'last_seen_at', test.iso(now()))),
    test.item('session', jsonb_build_object('at', v_kept)),
    test.item('crash', jsonb_build_object('fingerprint', v_a, 'at', v_old, 'fatal', true)),
    test.item('crash', jsonb_build_object('fingerprint', v_a, 'at', v_kept)),
    test.item('crash', jsonb_build_object('fingerprint', v_a, 'at', v_kept)),
    test.item('crash', jsonb_build_object('fingerprint', v_b, 'at', v_old)),
    test.item('crash', jsonb_build_object('fingerprint', v_b, 'at', v_old))));
  perform test.ingest(jsonb_build_array(test.item('user_property')), md5('old')::uuid);
  perform test.ingest(jsonb_build_array(test.item('user_property')), md5('kept')::uuid);
  insert into public.crashlytics_alert_targets (name, kind, url) values ('ci', 'webhook', 'https://ci.acme.dev/');
  insert into public.crashlytics_alerts (issue_id, target_id, event, status, created_at)
  select (test.issue(f)).id, t.id, 'new', 'sent', a::timestamptz
    from public.crashlytics_alert_targets t, (values (v_a, v_old), (v_a, v_kept), (v_b, v_kept)) x(f, a);
  update public.crashlytics_installs set last_seen_at = v_old::timestamptz where install_id = md5('old')::uuid;
  update public.crashlytics_installs set last_seen_at = v_kept::timestamptz where install_id = md5('kept')::uuid;

  perform test.act_as('service_role');
  perform public.crashlytics_prune();
  perform test.act_as('postgres');
  perform test.expect((select array_agg(install_id order by install_id) from public.crashlytics_installs),
                      (select array_agg(x order by x) from unnest(array[test.install(), md5('kept')::uuid]) x),
                      'the installs seen in the last 30 days');
  perform test.expect((select string_agg(x, ' ' order by x) from (
                         select 'event:' || occurred_at from public.crashlytics_events union all
                         select 'trace:' || occurred_at from public.crashlytics_traces union all
                         select 'session:' || started_at from public.crashlytics_sessions union all
                         select 'crash:' || occurred_at from public.crashlytics_crashes) t(x)),
                      (select string_agg(x || (now() - interval '30 days'), ' ' order by x)
                         from unnest(array['crash:', 'crash:', 'event:', 'session:', 'trace:']) x),
                      'what is left: what is 30 days old');
  perform test.expect(to_jsonb(test.issue(v_a)) - 'id' - 'fingerprint' - 'title' - 'subtitle' - 'kind' - 'closed_at' - 'notes',
                      jsonb_build_object('fatal', true, 'status', 'open', 'crash_count', 2,
                                         'first_seen_at', now() - interval '30 days 1 second', 'first_version', '1.4.0',
                                         'last_seen_at', now() - interval '30 days', 'last_version', '1.4.0'),
                      'the issue that keeps crashes counts two, and keeps when it was seen');
  perform test.expect((select count(*) from public.crashlytics_issues where fingerprint = v_b), 0::bigint,
                      'the issue left with none is deleted');
  perform test.expect((select string_agg(left(i.fingerprint, 1) || ':' || a.created_at, ' ')
                         from public.crashlytics_alerts a join public.crashlytics_issues i on i.id = a.issue_id),
                      'a:' || (now() - interval '30 days'), 'the alerts older than that, and those of a deleted issue, are gone');
  perform test.expect_counts_true();

  update public.crashlytics_settings set retention_days = 31;
  perform public.crashlytics_prune();
  perform test.expect((select count(*) from public.crashlytics_crashes), 2::bigint, 'a longer retention deletes nothing more');
  perform test.expect((select count(*) from public.crashlytics_installs), 2::bigint, 'nor installs');
  update public.crashlytics_settings set retention_days = 29;
  perform public.crashlytics_prune();
  perform test.expect((select (select count(*) from public.crashlytics_events) + (select count(*) from public.crashlytics_traces)
                            + (select count(*) from public.crashlytics_sessions) + (select count(*) from public.crashlytics_crashes)
                            + (select count(*) from public.crashlytics_issues)), 0::bigint, 'a shorter one deletes the rest');
  perform test.expect((select array_agg(install_id) from public.crashlytics_installs), array[test.install()],
                      'but the install seen today');
  -- Seen again: a new install, with no properties.
  perform test.ingest(jsonb_build_array(test.item('event')), md5('old')::uuid);
  perform test.expect((select row(first_seen_at, properties)::text from public.crashlytics_installs
                        where install_id = md5('old')::uuid), row(now(), '{}'::jsonb)::text, 'an install pruned, then back');
end
$$;

-- =============================================================================
-- Lock order
-- =============================================================================

-- Each case below holds a row lock in a third connection, so the two calls
-- reach their waits in the order that deadlocked before ingest, prune and
-- symbolicate took locks in one order: installs, sessions, issues (by
-- fingerprint), crashes.

-- The backend of dblink connection p_conn.
create function test.backend(p_conn text) returns integer language sql as $$
  select pid from test.dblink(p_conn, 'select pg_backend_pid()') as t(pid integer)
$$;

-- Waits, up to 10 seconds, until backend p_pid waits for a lock.
create function test.wait_for_lock(p_pid integer) returns void language plpgsql as $$
begin
  for i in 1..1000 loop
    perform pg_stat_clear_snapshot();
    if exists (select from pg_stat_activity where pid = p_pid and wait_event_type = 'Lock') then
      return;
    end if;
    perform pg_sleep(0.01);
  end loop;
  raise exception 'backend % never waited for a lock', p_pid;
end
$$;

-- The text answer of the query sent on p_conn, or its error.
create function test.dblink_answer(p_conn text) returns text language plpgsql as $$
declare
  v_answer text;
begin
  select t.answer into v_answer from test.dblink_get_result(p_conn) as t(answer text);
  return v_answer;
exception when others then
  return format('error %s: %s', sqlstate, sqlerrm);
end
$$;

\echo '== crashlytics_symbolicate and crashlytics_ingest lock issues in one order'
-- Issues c and f exist; crash C, obfuscated, is in f.
do $$
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(
    test.item('crash', jsonb_build_object('id', md5('C')::uuid, 'fingerprint', repeat('f', 64), 'obfuscated', true)),
    test.item('crash', jsonb_build_object('fingerprint', repeat('c', 64)))));
end
$$;
do $$
declare
  v_ingest text := format('select public.crashlytics_ingest(%L)::text', test.batch(jsonb_build_array(
    test.item('crash', jsonb_build_object('fingerprint', repeat('a', 64))),
    test.item('crash', jsonb_build_object('fingerprint', repeat('c', 64))),
    test.item('crash', jsonb_build_object('fingerprint', repeat('f', 64)))), md5('other')::uuid));
  v_symbolicate text := format('select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null)::text',
                               md5('C')::uuid, 'readable', '[]', repeat('a', 64), 'cart.dart - x');
  v_ingest_pid integer;
  v_symbolicate_pid integer;
begin
  perform test.dblink_connect('hold', 'dbname=' || current_database());
  perform test.dblink_connect('ingest', 'dbname=' || current_database());
  perform test.dblink_connect('symbolicate', 'dbname=' || current_database());
  v_ingest_pid := test.backend('ingest');
  v_symbolicate_pid := test.backend('symbolicate');
  perform test.dblink_exec('hold', 'begin');
  perform * from test.dblink('hold', format('select 1 from public.crashlytics_issues where fingerprint = %L for update',
                                            repeat('c', 64))) as t(x integer);
  -- Ingest makes issue a, then waits for c.
  perform test.dblink_send_query('ingest', v_ingest);
  perform test.wait_for_lock(v_ingest_pid);
  -- Symbolicate needs a too, and f, which ingest wants next.
  perform test.dblink_send_query('symbolicate', v_symbolicate);
  perform test.wait_for_lock(v_symbolicate_pid);
  perform test.dblink_exec('hold', 'commit');
  perform test.expect(test.dblink_answer('ingest'), test.answer(3, 0)::text, 'ingest');
  perform test.expect(test.dblink_answer('symbolicate'), (test.issue(repeat('a', 64))).id::text, 'symbolicate');
  perform test.dblink_disconnect('hold');
  perform test.dblink_disconnect('ingest');
  perform test.dblink_disconnect('symbolicate');
  perform test.expect((select string_agg(left(fingerprint, 1) || ':' || crash_count, ' ' order by fingerprint)
                         from public.crashlytics_issues), 'a:2 c:2 f:1', 'the issues');
  perform test.expect_counts_true();
end
$$;

\echo '== crashlytics_prune and crashlytics_ingest lock sessions, issues and crashes in one order'
-- Session S started 100 days ago; crashes old1 (issue d) and old2 (issue e)
-- are as old; issue d has a recent crash too.
do $$
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(
    test.item('session', jsonb_build_object('id', md5('S')::uuid, 'at', test.iso(now() - interval '100 days'))),
    test.item('crash', jsonb_build_object('id', md5('old1')::uuid, 'fingerprint', repeat('d', 64),
                                          'at', test.iso(now() - interval '100 days'))),
    test.item('crash', jsonb_build_object('id', md5('old2')::uuid, 'fingerprint', repeat('e', 64),
                                          'at', test.iso(now() - interval '100 days'))),
    test.item('crash', jsonb_build_object('fingerprint', repeat('d', 64)))));
end
$$;
do $$
declare
  v_ingest text := format('select public.crashlytics_ingest(%L)::text', test.batch(jsonb_build_array(
    test.item('crash', jsonb_build_object('fingerprint', repeat('d', 64), 'fatal', true, 'session_id', md5('S')::uuid)))));
  v_ingest_pid integer;
  v_prune_pid integer;
begin
  perform test.dblink_connect('hold', 'dbname=' || current_database());
  perform test.dblink_connect('ingest', 'dbname=' || current_database());
  perform test.dblink_connect('prune', 'dbname=' || current_database());
  v_ingest_pid := test.backend('ingest');
  v_prune_pid := test.backend('prune');
  perform test.dblink_exec('hold', 'begin');
  perform * from test.dblink('hold', format('select 1 from public.crashlytics_crashes where id = %L for update',
                                            md5('old2')::uuid)) as t(x integer);
  -- Prune deletes session S, then waits for crash old2.
  perform test.dblink_send_query('prune', 'select public.crashlytics_prune()::text');
  perform test.wait_for_lock(v_prune_pid);
  -- Ingest marks session S crashed, so it waits for prune.
  perform test.dblink_send_query('ingest', v_ingest);
  perform test.wait_for_lock(v_ingest_pid);
  perform test.dblink_exec('hold', 'commit');
  perform test.expect(test.dblink_answer('prune'), '', 'prune');
  perform test.expect(test.dblink_answer('ingest'), test.answer(1, 0)::text, 'ingest');
  perform test.dblink_disconnect('hold');
  perform test.dblink_disconnect('ingest');
  perform test.dblink_disconnect('prune');
  perform test.expect((select string_agg(left(fingerprint, 1) || ':' || crash_count, ' ' order by fingerprint)
                         from public.crashlytics_issues), 'd:2', 'the issues');
  perform test.expect((select count(*) from public.crashlytics_sessions), 0::bigint, 'the old session is pruned');
  perform test.expect_counts_true();
end
$$;

\echo '== crashlytics_symbolicate of a crash another call moves meanwhile gives 40001, and works when called again'
do $$
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(
    test.item('crash', jsonb_build_object('id', md5('C')::uuid, 'fingerprint', repeat('f', 64), 'obfuscated', true))));
end
$$;
do $$
declare
  v_call text := 'select public.crashlytics_symbolicate(%L, %L, %L, %L, %L, null)::text';
  v_second_pid integer;
begin
  perform test.dblink_connect('first', 'dbname=' || current_database());
  perform test.dblink_connect('second', 'dbname=' || current_database());
  v_second_pid := test.backend('second');
  -- The first call moves C to issue a, and deletes f, uncommitted.
  perform test.dblink_exec('first', 'begin');
  perform * from test.dblink('first', format(v_call, md5('C')::uuid, 'readable', '[]', repeat('a', 64), 'a'))
    as t(x text);
  -- The second read C in f, and waits for f.
  perform test.dblink_send_query('second', format(v_call, md5('C')::uuid, 'readable', '[]', repeat('b', 64), 'b'));
  perform test.wait_for_lock(v_second_pid);
  perform test.dblink_exec('first', 'commit');
  perform test.expect(left(test.dblink_answer('second'), 11), 'error 40001', 'the second call');
  perform test.dblink_disconnect('first');
  perform test.dblink_disconnect('second');
  perform test.expect((select string_agg(left(fingerprint, 1) || ':' || crash_count, ' ' order by fingerprint)
                         from public.crashlytics_issues), 'a:1', 'the issues after the first call');

  perform public.crashlytics_symbolicate(md5('C')::uuid, 'readable', '[]', repeat('b', 64), 'b', null);
  perform test.expect((select string_agg(left(fingerprint, 1) || ':' || crash_count, ' ' order by fingerprint)
                         from public.crashlytics_issues), 'b:1', 'the issues after calling again');
  perform test.expect_counts_true();
end
$$;

-- =============================================================================
-- Alerts
-- =============================================================================

-- Adds an alert target; every other column has its default.
create function test.target(p_name text, p_kind text default 'webhook', p_url text default 'https://ci.acme.dev/hook?key=s3cret')
returns bigint language sql as $$
  insert into public.crashlytics_alert_targets (name, kind, url) values (p_name, p_kind, p_url) returning id
$$;

create function test.crash(p_issue text, p_fields jsonb default '{}') returns jsonb language sql as $$
  select test.item('crash', jsonb_build_object('fingerprint', repeat(p_issue, 64)) || p_fields)
$$;

-- Every alert, as "<issue or trace> <event> <target> <status>".
create function test.alerts() returns text language sql as $$
  select coalesce(string_agg(concat_ws(' ', left(i.fingerprint, 1), r.name, a.event, t.name, a.status), ', ' order by a.id), '')
    from public.crashlytics_alerts a
    left join public.crashlytics_issues i on i.id = a.issue_id
    left join public.crashlytics_trace_alerts r on r.id = a.trace_alert_id
    join public.crashlytics_alert_targets t on t.id = a.target_id
$$;

\echo '== without pg_net an alert is logged as no_sender, and the crash is stored'
do $$
begin
  perform test.reset();
  perform test.target('hook');
  perform test.expect(test.ingest(jsonb_build_array(test.crash('a'))), test.answer(1, 0), 'the answer');
  perform test.expect(test.alerts(), 'a new hook no_sender', 'the alert');
  perform test.expect_counts_true();
end
$$;

-- pg_net's schema, cut down to what the script touches, with the signature
-- and the columns of pg_net 0.20. http_post raises for a host that has 'down'
-- in it. crashlytics_dashboard_test.sql uses it too.
create schema net;
create table net.calls (id bigint generated always as identity primary key, url text, body jsonb, headers jsonb);
create table net._http_response (id bigint, status_code integer, content_type text, headers jsonb, content text,
                                 timed_out bool, error_msg text, created timestamptz not null default now());
create function net.http_post(url text, body jsonb default '{}', params jsonb default '{}',
                              headers jsonb default '{"Content-Type": "application/json"}',
                              timeout_milliseconds integer default 5000)
returns bigint language plpgsql as $$
declare
  v_id bigint;
begin
  if http_post.url like '%down%' then
    raise exception 'the pg_net background worker is not up';
  end if;
  insert into net.calls (url, body, headers) values (http_post.url, http_post.body, http_post.headers) returning id into v_id;
  return v_id;
end
$$;

\echo '== a new issue alerts each target that wants it, once; another crash of it, or the same batch, alerts nobody'
do $$
declare
  v_batch jsonb := jsonb_build_array(
    test.crash('a', jsonb_build_object('at', test.iso(now() - interval '1 hour'), 'app', '{"version": "1.3.0", "build": "30"}'::jsonb)),
    test.crash('a', jsonb_build_object('id', md5('latest')::uuid)));
  v_issue bigint;
begin
  perform test.reset();
  perform test.target('one');
  update public.crashlytics_alert_targets set headers = '{"Authorization": "Bearer t0ken"}';
  perform test.target('off');
  update public.crashlytics_alert_targets set enabled = false where name = 'off';
  perform test.target('fatal');
  update public.crashlytics_alert_targets set fatal_only = true where name = 'fatal';
  perform test.target('regressed');
  update public.crashlytics_alert_targets set events = '{regressed}' where name = 'regressed';
  perform test.target('two');
  update public.crashlytics_settings set dashboard_url = 'https://acme.dev/crashes/';

  -- As the app calls it, whose role may not touch any of this.
  perform test.act_as('anon');
  perform test.ingest(v_batch);
  perform test.act_as('postgres');
  v_issue := (test.issue(repeat('a', 64))).id;
  perform test.expect(test.alerts(), 'a new one sent, a new two sent', 'the alerts of a non-fatal issue');
  perform test.expect((select array_agg(request_id order by id) from public.crashlytics_alerts),
                      (select array_agg(id order by id) from net.calls), 'the requests of pg_net');
  perform test.expect((select row(url, headers)::text from net.calls order by id limit 1),
                      row('https://ci.acme.dev/hook?key=s3cret', '{"Authorization": "Bearer t0ken"}'::jsonb)::text,
                      'where it was sent');
  -- The crash of the same statement, the latest of the two, and both counted.
  perform test.expect((select body #- '{crash,occurred_at}'
                         from net.calls order by id limit 1),
                      jsonb_build_object(
                        'v', 1, 'event', 'new', 'url', 'https://acme.dev/crashes/?issue=' || v_issue,
                        'issue', jsonb_build_object('id', v_issue, 'title', 'cart.dart - CartPage.build',
                          'subtitle', 'StateError: Bad state: No element', 'kind', 'dart', 'fatal', false, 'status', 'open',
                          'first_version', '1.3.0', 'last_version', '1.4.0', 'crash_count', 2),
                        'crash', jsonb_build_object('id', md5('latest')::uuid, 'platform', 'android', 'app_version', '1.4.0',
                          'app_build', '37', 'os_version', '15 (API 35)', 'model', 'Pixel 8')), 'the body');

  perform test.ingest(jsonb_build_array(test.crash('a')));
  perform test.ingest(v_batch);
  perform test.expect(test.alerts(), 'a new one sent, a new two sent', 'after another crash and the batch again');

  perform test.ingest(jsonb_build_array(test.crash('b', '{"fatal": true}')));
  perform test.expect(test.alerts(), 'a new one sent, a new two sent, b new one sent, b new fatal sent, b new two sent',
                      'a fatal issue');
end
$$;

\echo '== an issue that becomes fatal alerts, once, the targets of fatal issues; a closed or muted one does not'
do $$
begin
  perform test.reset();
  perform test.target('all');
  perform test.target('fatal');
  update public.crashlytics_alert_targets set fatal_only = true, events = '{new}' where name = 'fatal';
  perform test.target('back');
  update public.crashlytics_alert_targets set fatal_only = true, events = '{regressed}' where name = 'back';
  perform test.ingest(jsonb_build_array(test.crash('a')));
  perform test.expect(test.alerts(), 'a new all sent', 'not fatal yet');
  perform test.ingest(jsonb_build_array(test.crash('a', '{"fatal": true}')));
  perform test.expect(test.alerts(), 'a new all sent, a new fatal sent', 'its first fatal crash');
  perform test.ingest(jsonb_build_array(test.crash('a', '{"fatal": true}')));
  perform test.expect(test.alerts(), 'a new all sent, a new fatal sent', 'its second');

  -- One that regresses with its first fatal crash.
  perform test.ingest(jsonb_build_array(test.crash('b'), test.crash('c'), test.crash('d')));
  truncate public.crashlytics_alerts;
  update public.crashlytics_issues set status = 'closed', closed_at = now() - interval '1 day' where fingerprint like 'b%';
  perform test.ingest(jsonb_build_array(test.crash('b', '{"fatal": true}')));
  perform test.expect(test.alerts(), 'b regressed all sent, b new fatal sent, b regressed back sent', 'regressed and fatal');

  update public.crashlytics_issues set status = 'closed', closed_at = now() - interval '1 day' where fingerprint like 'c%';
  update public.crashlytics_issues set status = 'muted' where fingerprint like 'd%';
  perform test.ingest(jsonb_build_array(
    test.crash('c', jsonb_build_object('fatal', true, 'at', test.iso(now() - interval '2 days'))),
    test.crash('d', '{"fatal": true}')));
  perform test.expect((select count(*) from public.crashlytics_alerts), 3::bigint, 'closed since, and muted');
end
$$;

\echo '== a crash all of whose copies are duplicates makes an issue for a moment, and no alert'
do $$
declare
  v_crash jsonb := test.crash('f', '{"obfuscated": true}');
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(v_crash));
  perform test.target('hook');
  perform public.crashlytics_symbolicate((v_crash ->> 'id')::uuid, 'readable', '[]', repeat('a', 64), 'title', null);
  perform test.expect(test.alerts(), 'a new hook sent', 'a crash symbolicated into a new issue');
  -- Its first fingerprint has no issue anymore.
  perform test.expect(test.ingest(jsonb_build_array(v_crash)), test.answer(0, 1), 'sent again');
  perform test.expect(test.alerts(), 'a new hook sent', 'after a duplicate');
end
$$;

\echo '== a closed issue that regresses alerts, at most once an hour per target; one from before it was closed, or muted, does not'
do $$
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(test.crash('a')));
  perform test.target('hook');
  update public.crashlytics_issues set status = 'closed', closed_at = now() - interval '1 day';
  perform test.ingest(jsonb_build_array(test.crash('a', jsonb_build_object('at', test.iso(now() - interval '2 days')))));
  perform test.expect(test.alerts(), '', 'a crash from before it was closed');
  perform test.ingest(jsonb_build_array(test.crash('a')));
  perform test.expect(test.alerts(), 'a regressed hook sent', 'a crash from since');
  perform test.ingest(jsonb_build_array(test.crash('a')));
  perform test.expect(test.alerts(), 'a regressed hook sent', 'another one');

  update public.crashlytics_issues set status = 'closed';
  perform test.ingest(jsonb_build_array(test.crash('a')));
  perform test.expect(test.alerts(), 'a regressed hook sent, a regressed hook throttled', 'again within the hour');
  update public.crashlytics_alerts set created_at = created_at - interval '1 hour';
  update public.crashlytics_issues set status = 'closed';
  perform test.ingest(jsonb_build_array(test.crash('a')));
  perform test.expect(test.alerts(), 'a regressed hook sent, a regressed hook throttled, a regressed hook sent', 'an hour later');

  update public.crashlytics_issues set status = 'muted';
  perform test.ingest(jsonb_build_array(test.crash('a')));
  perform test.expect((select count(*) from public.crashlytics_alerts), 3::bigint, 'a muted issue');
end
$$;

\echo '== at most max_alerts_per_hour are sent; a failing send is logged, and neither loses the crash'
do $$
begin
  perform test.reset();
  perform test.target('hook');
  update public.crashlytics_settings set max_alerts_per_hour = 1;
  perform test.ingest(jsonb_build_array(test.crash('a'), test.crash('b')));
  perform test.expect(test.alerts(), 'a new hook sent, b new hook capped', 'two new issues');
  update public.crashlytics_alerts set created_at = created_at - interval '1 hour';
  perform test.ingest(jsonb_build_array(test.crash('c')));
  perform test.expect(test.alerts(), 'a new hook sent, b new hook capped, c new hook sent', 'an hour later');

  perform test.reset();
  perform test.target('down', 'webhook', 'https://down.acme.dev/');
  perform test.target('up');
  set local client_min_messages = error;
  perform test.expect(test.ingest(jsonb_build_array(test.crash('a'))), test.answer(1, 0), 'the answer');
  perform test.expect(test.alerts(), 'a new down error, a new up sent', 'the target that fails, and the next');
  perform test.expect_counts_true();
end
$$;

\echo '== two calls at once do not both send the last alert of the hour'
do $$
begin
  perform test.reset();
  perform test.target('hook');
  update public.crashlytics_settings set max_alerts_per_hour = 1;
end
$$;
do $$
declare
  v_call text := 'select public.crashlytics_ingest(%L)::text';
  v_second_pid integer;
begin
  perform test.dblink_connect('first', 'dbname=' || current_database());
  perform test.dblink_connect('second', 'dbname=' || current_database());
  v_second_pid := test.backend('second');
  perform test.dblink_exec('first', 'begin');
  perform * from test.dblink('first', format(v_call, test.batch(jsonb_build_array(test.crash('a'))))) as t(x text);
  perform test.dblink_send_query('second', format(v_call, test.batch(jsonb_build_array(test.crash('b')), md5('other')::uuid)));
  perform test.wait_for_lock(v_second_pid);
  perform test.dblink_exec('first', 'commit');
  perform test.expect(test.dblink_answer('second'), test.answer(1, 0)::text, 'the second call');
  perform test.dblink_disconnect('first');
  perform test.dblink_disconnect('second');
  perform test.expect(test.alerts(), 'a new hook sent, b new hook capped', 'the alerts');
end
$$;

\echo '== the messages: what a crash says is escaped for Slack and Discord, and stays within their limits'
do $$
declare
  v_issue public.crashlytics_issues := jsonb_populate_record(null::public.crashlytics_issues,
    '{"id": 42, "title": "a_b.dart - <!channel> & [x](https://evil.dev)", "subtitle": "E: @everyone", "fatal": true,
      "status": "open", "crash_count": 3}');
  v_crash public.crashlytics_crashes := jsonb_populate_record(null::public.crashlytics_crashes,
    '{"platform": "ios", "app_version": "1.4.0", "app_build": "37", "obfuscated": true}');
  v_link text := 'https://acme.dev/?issue=42';
  v jsonb;
begin
  v := public.crashlytics_alert_body('slack', 'new', v_issue, v_crash, v_link);
  perform test.expect(v ->> 'text',
                      E'New fatal issue\na_b.dart - &lt;!channel&gt; &amp; [x](https://evil.dev)\nE: @everyone\n'
                      'ios · 1.4.0 (37) · crashes: 3\nFrom an obfuscated build, not symbolicated yet.', 'the text for Slack');
  perform test.expect(v -> 'blocks', jsonb_build_array(
    jsonb_build_object('type', 'section', 'text', jsonb_build_object('type', 'mrkdwn', 'text', v ->> 'text', 'verbatim', true)),
    jsonb_build_object('type', 'section', 'text', jsonb_build_object('type', 'mrkdwn',
                                                                     'text', '<' || v_link || '|Open in the dashboard>'))),
    'its blocks');

  v := public.crashlytics_alert_body('discord', 'regressed', v_issue, v_crash, v_link);
  perform test.expect(v, jsonb_build_object('allowed_mentions', '{"parse": []}'::jsonb, 'embeds', jsonb_build_array(jsonb_build_object(
    'title', 'Regressed issue', 'url', v_link,
    'description', 'a\_b.dart - \<!channel\> & \[x\]\(https://evil.dev\)' || E'\n'
                   'E: @everyone' || E'\nFrom an obfuscated build, not symbolicated yet.',
    'fields', '[{"name": "Platform", "value": "ios", "inline": true}, {"name": "Version", "value": "1.4.0 (37)", "inline": true},
                {"name": "Crashes", "value": "3", "inline": true}]'::jsonb))), 'the message for Discord');

  -- With no dashboard_url there is no link, and with no version no field for it.
  v_crash.app_version := null;
  v_crash.app_build := null;
  v_crash.symbolicated_stack_trace := 'readable';
  v_issue.fatal := false;
  v := public.crashlytics_alert_body('slack', 'new', v_issue, v_crash, null);
  perform test.expect(row(jsonb_array_length(v -> 'blocks'), split_part(v ->> 'text', E'\n', 1), split_part(v ->> 'text', E'\n', 4),
                          split_part(v ->> 'text', E'\n', 5))::text,
                      row(1, 'New non-fatal issue', 'ios · crashes: 3', '')::text, 'Slack, with less to say');
  v := public.crashlytics_alert_body('discord', 'new', v_issue, v_crash, null) #> '{embeds,0}';
  perform test.expect(row(v ? 'url', jsonb_array_length(v -> 'fields'))::text, '(f,2)', 'Discord, with less to say');

  -- The longest a crash can make them.
  v_issue.title := repeat('&', 200);
  v_issue.subtitle := repeat('&', 200);
  v_crash.app_version := repeat('&', 256);
  v_crash.app_build := repeat('&', 256);
  v_crash.symbolicated_stack_trace := null;
  v := public.crashlytics_alert_body('slack', 'new', v_issue, v_crash, v_link);
  perform test.expect(char_length(v ->> 'text') <= 3000, true, 'at most 3000 characters for Slack');
end
$$;

-- p_count items of p_type with p_fields, each its own row, in batches of 100.
create function test.ingest_many(p_type text, p_count integer, p_fields jsonb default '{}') returns void language sql as $$
  select test.ingest(jsonb_agg(test.item(p_type, p_fields))) from generate_series(1, p_count) n group by n / 100
$$;

\echo '== velocity: an issue whose fatal crashes of the last hour reach velocity_percent of the sessions of a version alerts, once an hour'
do $$
declare
  v_old jsonb := jsonb_build_object('app', '{"version": "1.3.0", "build": "30"}'::jsonb);
  v_early jsonb := jsonb_build_object('at', test.iso(now() - interval '61 minutes'));
  v_ahead jsonb := jsonb_build_object('at', test.iso(now() + interval '10 minutes'));
begin
  perform test.reset();
  update public.crashlytics_settings set velocity_percent = 1.5, dashboard_url = 'https://acme.dev/';
  -- 1.4.0 has 200 sessions in the hour, 1.3.0 99: 1.5% is 3 crashes.
  perform test.ingest_many('session', 200);
  perform test.ingest_many('session', 50, v_early);
  perform test.ingest_many('session', 50, v_ahead);
  perform test.ingest_many('session', 99, v_old);
  perform test.ingest(jsonb_build_array(
    test.crash('a', '{"fatal": true}'), test.crash('a', '{"fatal": true}'),
    -- None of these count: another hour, a clock ahead, not fatal, another version.
    test.crash('a', '{"fatal": true}' || v_early), test.crash('a', '{"fatal": true}' || v_ahead), test.crash('a'),
    test.crash('a', '{"fatal": true}' || v_old),
    -- All of its sessions, but the version has too few.
    test.crash('b', '{"fatal": true}' || v_old), test.crash('b', '{"fatal": true}' || v_old),
    test.crash('b', '{"fatal": true}' || v_old), test.crash('b', '{"fatal": true}' || v_old),
    test.crash('c', '{"fatal": true}'), test.crash('c', '{"fatal": true}'), test.crash('c', '{"fatal": true}'),
    test.crash('d', '{"fatal": true}'), test.crash('d', '{"fatal": true}'), test.crash('d', '{"fatal": true}')));
  update public.crashlytics_issues set status = 'muted' where fingerprint like 'c%';
  update public.crashlytics_issues set status = 'closed' where fingerprint like 'd%';
  perform test.target('hook');
  perform test.target('issues');
  update public.crashlytics_alert_targets set events = '{new,regressed}' where name = 'issues';
  perform public.crashlytics_threshold_alerts();
  perform test.expect(test.alerts(), '', 'below the threshold, below the minimum of sessions, muted and closed');

  perform test.ingest(jsonb_build_array(test.crash('a', jsonb_build_object('fatal', true, 'id', md5('third')::uuid))));
  truncate net.calls;
  perform test.act_as('service_role');
  perform public.crashlytics_threshold_alerts();
  perform test.act_as('postgres');
  perform test.expect(test.alerts(), 'a velocity hook sent', 'at the threshold');
  perform test.expect((select row(body -> 'event', body -> 'velocity', body -> 'url', body #> '{issue,title}',
                                  body #> '{crash,app_version}')::text from net.calls),
                      row('"velocity"'::jsonb, '{"app_version": "1.4.0", "fatal_crashes": 3, "sessions": 200, "percent": 1.5,
                                                 "threshold_percent": 1.5}'::jsonb,
                          to_jsonb('https://acme.dev/?issue=' || (test.issue(repeat('a', 64))).id),
                          '"cart.dart - CartPage.build"'::jsonb, '"1.4.0"'::jsonb)::text, 'the body');
  perform public.crashlytics_threshold_alerts();
  perform test.expect(test.alerts(), 'a velocity hook sent', 'a second run within the hour');

  -- A regression within that hour still alerts, and a regressed issue has a velocity.
  update public.crashlytics_issues set status = 'closed', closed_at = now() - interval '1 day' where fingerprint like 'a%';
  perform test.ingest(jsonb_build_array(test.crash('a', '{"fatal": true}')));
  update public.crashlytics_alerts set created_at = created_at - interval '1 hour' where event = 'velocity';
  perform public.crashlytics_threshold_alerts();
  perform test.expect(test.alerts(), 'a velocity hook sent, a regressed hook sent, a regressed issues sent, a velocity hook sent',
                      'regressed, and an hour later');
  update public.crashlytics_settings set velocity_min_sessions = 99;
  perform public.crashlytics_threshold_alerts();
  perform test.expect((select count(*) from public.crashlytics_alerts where event = 'velocity' and issue_id = (test.issue(repeat('b', 64))).id),
                      1::bigint, 'the version with enough sessions now');
end
$$;

\echo '== a trace rule alerts when its percentile of the last hour is above the threshold in a version, once an hour'
do $$
declare
  v_start jsonb := '{"kind": "app_start", "name": "cold_start", "duration_ms": 1000}';
  v_slow jsonb := v_start || '{"duration_ms": 4000}';
  v_old jsonb := '{"app": {"version": "1.3.0", "build": "30"}}';
begin
  perform test.reset();
  update public.crashlytics_settings set dashboard_url = 'https://acme.dev/';
  insert into public.crashlytics_trace_alerts (kind, name, percentile, threshold_ms, min_count)
  values ('app_start', 'cold_start', 90, 3000, 20), ('app_start', 'cold_start', 50, 3000, 20), ('http', 'cold_start', 90, 1, 1);
  perform test.target('hook');
  perform test.target('issues');
  update public.crashlytics_alert_targets set events = '{new,regressed,velocity}' where name = 'issues';
  -- The p90 of the 28 of 1.4.0 is 1000; 1.3.0 is slow, but has 19.
  perform test.ingest_many('trace', 26, v_start);
  perform test.ingest_many('trace', 2, v_slow);
  perform test.ingest_many('trace', 50, v_slow || jsonb_build_object('at', test.iso(now() - interval '61 minutes')));
  perform test.ingest_many('trace', 19, v_slow || v_old);
  perform public.crashlytics_threshold_alerts();
  perform test.expect(test.alerts(), '', 'below the threshold, and below min_count');

  truncate net.calls;
  perform test.ingest_many('trace', 2, v_slow);
  perform public.crashlytics_threshold_alerts();
  perform test.expect(test.alerts(), 'cold_start trace hook sent', 'above the threshold');
  perform test.expect((select body from net.calls),
                      '{"v": 1, "event": "trace", "url": "https://acme.dev/?page=performance",
                        "trace": {"kind": "app_start", "name": "cold_start", "percentile": 90, "threshold_ms": 3000,
                                  "value_ms": 4000, "app_version": "1.4.0", "count": 30}}'::jsonb, 'the body');
  perform public.crashlytics_threshold_alerts();
  perform test.expect(test.alerts(), 'cold_start trace hook sent', 'a second run within the hour');
  update public.crashlytics_alerts set created_at = created_at - interval '1 hour';
  perform public.crashlytics_threshold_alerts();
  perform test.expect(test.alerts(), 'cold_start trace hook sent, cold_start trace hook sent', 'an hour later');

  delete from public.crashlytics_trace_alerts;
  perform test.expect(test.alerts(), '', 'a rule that is deleted takes its alerts with it');
  perform test.expect_error('insert into public.crashlytics_trace_alerts (kind, name, percentile, threshold_ms)
                             values (''http'', ''x'', 99, 1)', '23514');
end
$$;

\echo '== a threshold alert that is not sent is logged once an hour, and tried again at each run'
do $$
begin
  perform test.reset();
  insert into public.crashlytics_trace_alerts (kind, name, percentile, threshold_ms, min_count)
  values ('app_start', 'cold_start', 90, 3000, 1);
  perform test.ingest(jsonb_build_array(test.item('trace', '{"kind": "app_start", "name": "cold_start", "duration_ms": 3000.5}')));
  perform test.target('down', 'webhook', 'https://down.acme.dev/');
  perform test.target('up');
  update public.crashlytics_settings set max_alerts_per_hour = 0;
  perform public.crashlytics_threshold_alerts();
  perform public.crashlytics_threshold_alerts();
  perform test.expect(test.alerts(), 'cold_start trace down capped, cold_start trace up capped', 'over the cap, twice');
  update public.crashlytics_settings set max_alerts_per_hour = 30;
  set local client_min_messages = error;
  perform public.crashlytics_threshold_alerts();
  perform public.crashlytics_threshold_alerts();
  perform test.expect(test.alerts(), 'cold_start trace down capped, cold_start trace up capped, '
                                     'cold_start trace down error, cold_start trace up sent', 'below the cap, twice');
end
$$;

\echo '== the messages of the threshold alerts carry the rule, the value and the version, escaped and within the limits'
do $$
declare
  v_issue public.crashlytics_issues := jsonb_populate_record(null::public.crashlytics_issues,
    '{"id": 42, "title": "cart.dart", "subtitle": "E", "fatal": true, "status": "open", "crash_count": 90}');
  v_crash public.crashlytics_crashes := jsonb_populate_record(null::public.crashlytics_crashes,
    '{"platform": "ios", "app_version": "1.4.0", "app_build": "37"}');
  v_velocity jsonb := '{"app_version": "1.4.0", "fatal_crashes": 3, "sessions": 200, "percent": 1.5, "threshold_percent": 1}';
  v_trace jsonb := '{"kind": "http", "name": "GET a.dev/*", "percentile": 90, "threshold_ms": 300, "value_ms": 412.5,
                     "app_version": "<!here>", "count": 25}';
  v_link text := 'https://acme.dev/?page=performance';
  v jsonb;
begin
  perform test.expect(public.crashlytics_alert_body('slack', 'velocity', v_issue, v_crash, null, v_velocity) ->> 'text',
                      E'Issue crashing many sessions\ncart.dart\nE\nios · 1.4.0 (37) · crashes: 90\n'
                      '3 fatal crashes in 200 sessions of this version in the last hour: 1.5%, the alert is at 1%.',
                      'velocity, for Slack');
  perform test.expect(public.crashlytics_alert_body('slack', 'trace', null, null, null, v_trace) ->> 'text',
                      E'Slow trace\nhttp GET a.dev/*\n&lt;!here&gt;\n'
                      'p90 of 25 traces in the last hour: 412.5 ms, the alert is above 300 ms.', 'a trace, for Slack');
  perform test.expect(public.crashlytics_alert_body('slack', 'trace', null, null, null, v_trace || '{"app_version": null}') ->> 'text',
                      E'Slow trace\nhttp GET a.dev/*\np90 of 25 traces in the last hour: 412.5 ms, the alert is above 300 ms.',
                      'a trace of an unknown version, for Slack');
  perform test.expect(public.crashlytics_alert_body('discord', 'trace', null, null, v_link, v_trace) #> '{embeds,0}',
                      jsonb_build_object('title', 'Slow trace', 'url', v_link,
                        'description', E'http GET a.dev/\\*\np90 of 25 traces in the last hour: 412.5 ms, the alert is above 300 ms.',
                        'fields', '[{"name": "Version", "value": "<!here>", "inline": true}]'::jsonb), 'a trace, for Discord');

  v_issue.title := repeat('&', 200);
  v_issue.subtitle := repeat('&', 200);
  v_crash.app_version := repeat('&', 256);
  v_crash.app_build := repeat('&', 256);
  v_crash.obfuscated := true;
  v := public.crashlytics_alert_body('slack', 'velocity', v_issue, v_crash, v_link, v_velocity);
  perform test.expect(char_length(v ->> 'text') <= 3000, true, 'at most 3000 characters for Slack');
end
$$;

\echo '== crashlytics_threshold_alerts locks the issues before the settings, as crashlytics_symbolicate does'
do $$
begin
  perform test.reset();
  update public.crashlytics_settings set velocity_min_sessions = 1;
  perform test.ingest(jsonb_build_array(test.item('session'), test.crash('a', '{"fatal": true}')));
  perform test.target('hook');
end
$$;
do $$
declare
  v_job_pid integer;
begin
  perform test.dblink_connect('job', 'dbname=' || current_database());
  perform test.dblink_connect('other', 'dbname=' || current_database());
  v_job_pid := test.backend('job');
  perform test.dblink_exec('other', 'begin');
  perform * from test.dblink('other', 'select id::text from public.crashlytics_issues for update') as t(x text);
  perform test.dblink_send_query('job', 'select public.crashlytics_threshold_alerts()::text');
  perform test.wait_for_lock(v_job_pid);
  perform * from test.dblink('other', 'select id::text from public.crashlytics_settings for no key update nowait') as t(x text);
  perform test.dblink_exec('other', 'commit');
  perform test.expect(test.dblink_answer('job'), '', 'the job');
  perform test.dblink_disconnect('job');
  perform test.dblink_disconnect('other');
  perform test.expect(test.alerts(), 'a velocity hook sent', 'the alerts');
end
$$;

\echo '== a target takes only the address of its kind, over https and to a host name'
do $$
declare
  v_kind text;
  v_url text;
  v_ok boolean;
begin
  for v_kind, v_url, v_ok in values
    ('slack', 'https://hooks.slack.com/services/T0/B0/x9Zk', true),
    ('slack', 'https://hooks.slack.com.evil.dev/services/T0', false),
    ('slack', 'https://evil.dev/https://hooks.slack.com/', false),
    ('discord', 'https://discord.com/api/webhooks/1/x', true),
    ('discord', 'https://discordapp.com/api/webhooks/1/x', true),
    ('discord', 'https://discord.com/invite/x', false),
    ('webhook', 'https://abc.supabase.co/functions/v1/crashlytics-alert', true),
    ('webhook', 'https://ci.acme.dev:8443?key=1', true),
    ('webhook', 'https://acme.dev', true),
    ('webhook', 'http://acme.dev/', false),
    ('webhook', 'https://localhost/', false),
    ('webhook', 'https://LOCALHOST:5432/', false),
    ('webhook', 'https://x.LocalHost/', false),
    ('webhook', 'https://localhost.acme.dev/', true),
    ('webhook', 'https://127.0.0.1/', false),
    ('webhook', 'https://127.1/', false),
    ('webhook', 'https://2130706433/', false),
    ('webhook', 'https://0x7f.0.0.0x1/', false),
    ('webhook', 'https://[::1]/', false),
    ('webhook', 'https://acme.dev@127.0.0.1/', false),
    ('webhook', 'https://user:pass@acme.dev/', false),
    ('webhook', 'https://kong/', false),
    ('webhook', 'https://acme.dev/a b', false),
    ('webhook', 'https://acme.dev/' || repeat('x', 2031), true),
    ('webhook', 'https://acme.dev/' || repeat('x', 2032), false),
    ('email', 'https://acme.dev/', false)
  loop
    perform test.expect(public.crashlytics_alert_url_ok(v_kind, v_url), v_ok, left(v_kind || ' ' || v_url, 80));
  end loop;
  perform test.expect_error('select test.target(''x'', ''webhook'', ''https://localhost/'')', '23514');
  perform test.expect_error('update public.crashlytics_settings set dashboard_url = ''https://acme.dev/?a=1''', '23514');
end
$$;

-- =============================================================================
-- Running the script again
-- =============================================================================

\echo '== running the script again keeps the data and the settings'
do $$
begin
  perform test.reset();
  update public.crashlytics_settings set retention_days = 45, max_calls_per_minute = 77, key_events = '{purchase}';
  perform test.ingest(jsonb_build_array(test.item('session'), test.item('event'), test.item('crash'), test.item('trace'),
                                        test.item('user_property')));
  insert into public.crashlytics_admins (user_id) values (md5('bob')::uuid);
  insert into public.crashlytics_alert_targets (name, kind, url)
  values ('team', 'slack', 'https://hooks.slack.com/services/T0/B0/x9Zk');
  insert into public.crashlytics_trace_alerts (kind, name, percentile, threshold_ms) values ('app_start', 'cold_start', 90, 3000);
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('fingerprint', repeat('b', 64)))));
  perform set_config('test.before', (select jsonb_build_object(
    'settings', (select jsonb_agg(to_jsonb(s)) from public.crashlytics_settings s),
    'installs', (select jsonb_agg(to_jsonb(i)) from public.crashlytics_installs i),
    'sessions', (select jsonb_agg(to_jsonb(s)) from public.crashlytics_sessions s),
    'events', (select jsonb_agg(to_jsonb(e)) from public.crashlytics_events e),
    'issues', (select jsonb_agg(to_jsonb(i)) from public.crashlytics_issues i),
    'crashes', (select jsonb_agg(to_jsonb(c)) from public.crashlytics_crashes c),
    'traces', (select jsonb_agg(to_jsonb(t)) from public.crashlytics_traces t),
    'alert_targets', (select jsonb_agg(to_jsonb(t)) from public.crashlytics_alert_targets t),
    'alerts', (select jsonb_agg(to_jsonb(a)) from public.crashlytics_alerts a),
    'trace_alerts', (select jsonb_agg(to_jsonb(r)) from public.crashlytics_trace_alerts r),
    'admins', (select jsonb_agg(to_jsonb(a)) from public.crashlytics_admins a)))::text, false);
end
$$;
-- What an older install has: the old signatures and index.
create function public.crashlytics_unsymbolicated(p_build_id text, p_limit integer)
  returns setof public.crashlytics_crashes language sql as $$ select * from public.crashlytics_crashes limit 0 $$;
create function public.crashlytics_symbolicate(p_crash_id uuid, p_stack_trace text, p_frames jsonb, p_fingerprint text,
                                               p_title text, p_subtitle text)
  returns bigint language sql as $$ select 0::bigint $$;
create function public.crashlytics_dash_events(p_from timestamptz, p_to timestamptz, p_platform text, p_app_version text,
                                               p_limit integer, p_offset integer)
  returns jsonb language sql as $$ select '{}'::jsonb $$;
create function public.crashlytics_alert_body(p_kind text, p_event text, p_issue public.crashlytics_issues,
                                              p_crash public.crashlytics_crashes, p_link text)
  returns jsonb language sql as $$ select '{}'::jsonb $$;
drop index public.crashlytics_crashes_unsymbolicated_page_idx;
create index crashlytics_crashes_unsymbolicated_idx on public.crashlytics_crashes (occurred_at)
  where obfuscated and symbolicated_stack_trace is null;
\ir ../crashlytics.sql
do $$
begin
  perform test.expect((select jsonb_build_object(
    'settings', (select jsonb_agg(to_jsonb(s)) from public.crashlytics_settings s),
    'installs', (select jsonb_agg(to_jsonb(i)) from public.crashlytics_installs i),
    'sessions', (select jsonb_agg(to_jsonb(s)) from public.crashlytics_sessions s),
    'events', (select jsonb_agg(to_jsonb(e)) from public.crashlytics_events e),
    'issues', (select jsonb_agg(to_jsonb(i)) from public.crashlytics_issues i),
    'crashes', (select jsonb_agg(to_jsonb(c)) from public.crashlytics_crashes c),
    'traces', (select jsonb_agg(to_jsonb(t)) from public.crashlytics_traces t),
    'alert_targets', (select jsonb_agg(to_jsonb(t)) from public.crashlytics_alert_targets t),
    'alerts', (select jsonb_agg(to_jsonb(a)) from public.crashlytics_alerts a),
    'trace_alerts', (select jsonb_agg(to_jsonb(r)) from public.crashlytics_trace_alerts r),
    'admins', (select jsonb_agg(to_jsonb(a)) from public.crashlytics_admins a))),
    current_setting('test.before')::jsonb, 'every row after running the script again');
  perform test.expect(row(to_regprocedure('public.crashlytics_unsymbolicated(text, integer)'),
                          to_regprocedure('public.crashlytics_symbolicate(uuid, text, jsonb, text, text, text)'),
                          to_regclass('public.crashlytics_crashes_unsymbolicated_idx'),
                          to_regclass('public.crashlytics_crashes_unsymbolicated_page_idx'))::text,
                      '(,,,crashlytics_crashes_unsymbolicated_page_idx)', 'the first version''s signatures and index replaced');
  perform test.expect((select count(*) from pg_proc where pronamespace = 'public'::regnamespace
                         and proname like 'crashlytics\_%'), 44::bigint, 'functions after running the script again');
end
$$;

\echo '== running the script on a table an earlier version made adds the columns it lacks, once'
-- The tables as the first version made them, with a crash and a session.
do $$
begin
  perform test.reset();
  perform test.target('hook');
  perform test.ingest(jsonb_build_array(test.item('crash', '{"id": "00000000-0000-4000-8000-000000000001"}'), test.item('session')));
  update public.crashlytics_alert_targets set events = '{new,regressed}';
end
$$;
alter table public.crashlytics_crashes drop column app_package, drop column app_revision;
alter table public.crashlytics_settings drop column source_url_template, drop column key_events,
  drop column dashboard_url, drop column max_alerts_per_hour, drop column velocity_percent, drop column velocity_min_sessions,
  drop column live_enabled;
alter table public.crashlytics_alert_targets
  drop constraint crashlytics_alert_targets_events_check, alter column events set default '{new,regressed}',
  add check (cardinality(events) > 0 and events <@ '{new,regressed}');
alter table public.crashlytics_alerts
  drop column trace_alert_id, alter column issue_id set not null, add check (event in ('new', 'regressed'));
drop table public.crashlytics_trace_alerts;
alter table public.crashlytics_installs drop column country;
alter table public.crashlytics_sessions drop column engagement_ms;
\ir ../crashlytics.sql
\ir ../crashlytics.sql
do $$
begin
  perform test.expect((select count(*) from pg_attribute
                        where attrelid = 'public.crashlytics_crashes'::regclass and attname = 'app_package'
                          and not attisdropped),
                      1::bigint, 'app_package added');
  perform test.expect((select key_events from public.crashlytics_settings), '{}'::text[], 'key_events added, none yet');
  perform test.expect((select row(dashboard_url, max_alerts_per_hour, velocity_percent, velocity_min_sessions)::text
                         from public.crashlytics_settings), '(,30,1,100)', 'the settings of the alerts added');
  perform test.expect((select live_enabled from public.crashlytics_settings), false, 'live_enabled added, off');
  -- A target keeps its events, and may have the new ones.
  perform test.target('later');
  perform test.expect((select string_agg(name || events::text, ' ' order by id) from public.crashlytics_alert_targets),
                      'hook{new,regressed} later{new,regressed,velocity,trace}', 'the events of the targets');
  perform test.expect((select count(*) from pg_constraint
                        where conrelid in ('public.crashlytics_alert_targets'::regclass, 'public.crashlytics_alerts'::regclass)
                          and contype = 'c' and pg_get_constraintdef(oid) ~ 'regressed'), 2::bigint, 'each with its check once');
  insert into public.crashlytics_trace_alerts (kind, name, percentile, threshold_ms, min_count)
  values ('app_start', 'cold_start', 90, 1, 1);
  perform test.ingest(jsonb_build_array(test.item('trace', '{"kind": "app_start", "name": "cold_start"}')));
  perform public.crashlytics_threshold_alerts();
  perform test.expect(test.alerts(), 'a new hook sent, cold_start trace later sent', 'the alerts');
  perform test.expect((select count(*) from pg_constraint
                        where conrelid in ('public.crashlytics_crashes'::regclass, 'public.crashlytics_settings'::regclass)
                          and contype = 'c' and pg_get_constraintdef(oid) ~ 'app_revision|source_url_template'),
                      2::bigint, 'app_revision and source_url_template added, each with its check once');
  perform test.expect((select count(*) from pg_constraint
                        where conrelid = 'public.crashlytics_crashes'::regclass and contype = 'c'
                          and pg_get_constraintdef(oid) like '%app_package%'),
                      1::bigint, 'with its check once');
  perform test.expect_error(format('update public.crashlytics_crashes set app_package = %L', repeat('p', 257)), '23514');
  perform test.expect((select app_package from public.crashlytics_crashes), null, 'null for a crash it did not keep');
  perform test.ingest(jsonb_build_array(test.item('crash')));
  perform test.expect((select array_agg(app_package) from public.crashlytics_crashes where id <> '00000000-0000-4000-8000-000000000001'),
                      array['com.example.app'], 'kept for the next crash');
  perform test.expect((select country from public.crashlytics_installs), 'BR', 'country added, set by the next batch');
  perform test.expect((select engagement_ms from public.crashlytics_sessions), 0::bigint, 'engagement_ms added, 0 for a session before it');
end
$$;

\echo '== where pg_cron exists, the script schedules crashlytics_prune daily and crashlytics_threshold_alerts every 5 minutes, once however often it runs'
-- pg_cron's schema, cut down to what the script touches: its jobs, and
-- schedule and unschedule. schedule only inserts, so a script that ran twice
-- without replacing its job would leave two.
create schema cron;
create table cron.job (
  jobid    bigint generated always as identity primary key,
  schedule text not null,
  command  text not null,
  jobname  text
);
create function cron.schedule(job_name text, schedule text, command text) returns bigint language sql as $$
  insert into cron.job (jobname, schedule, command) values (job_name, schedule, command) returning jobid
$$;
create function cron.unschedule(job_id bigint) returns boolean language sql as $$
  delete from cron.job where jobid = job_id returning true
$$;
\ir ../crashlytics.sql
\ir ../crashlytics.sql
do $$
begin
  perform test.expect((select string_agg(jobname || ' ' || schedule || ' ' || command, E'\n' order by jobname) from cron.job),
                      E'crashlytics_alerts */5 * * * * select public.crashlytics_threshold_alerts()\n'
                      'crashlytics_prune 17 3 * * * select public.crashlytics_prune()', 'the jobs');
  -- As pg_cron runs them: as the owner of the job.
  execute (select command from cron.job where jobname = 'crashlytics_alerts');
  execute (select command from cron.job where jobname = 'crashlytics_prune');
end
$$;
drop schema cron cascade;

-- =============================================================================
-- Live view
-- =============================================================================

\echo '== without Realtime, live_enabled changes nothing'
do $$
begin
  perform test.reset();
  update public.crashlytics_settings set live_enabled = true;
  perform test.expect(test.ingest(jsonb_build_array(test.item('event'))), test.answer(1, 0), 'the answer');
end
$$;

-- Realtime's schema, cut down to what the script touches: the messages, which
-- Realtime reads as the user who joins a topic, and send, which raises when the
-- setting test.realtime is 'down'.
create schema realtime;
grant usage on schema realtime to anon, authenticated, service_role;
create table realtime.messages (id bigint generated always as identity primary key, topic text not null,
                                event text, payload jsonb, private boolean);
alter table realtime.messages enable row level security;
grant select, insert on realtime.messages to anon, authenticated, service_role;
create function realtime.send(payload jsonb, event text, topic text, private boolean default true)
returns void language plpgsql as $$
begin
  if current_setting('test.realtime', true) = 'down' then
    raise exception 'realtime is down';
  end if;
  insert into realtime.messages (topic, event, payload, private) values (send.topic, send.event, send.payload, send.private);
end
$$;
\ir ../crashlytics.sql
\ir ../crashlytics.sql

\echo '== with live_enabled off, ingest sends nothing'
do $$
begin
  perform test.reset();
  perform test.ingest(jsonb_build_array(test.item('session'), test.item('event'), test.item('crash')));
  perform test.expect((select count(*) from realtime.messages), 0::bigint, 'the messages');
end
$$;

\echo '== with live_enabled on, each call sends one private message with the items it stored, and duplicates send none'
do $$
declare
  v_at text := '2026-03-01T10:30:00.5Z';
  v_batch jsonb := jsonb_build_array(
    -- Keys a session does not have are ignored, so nothing checks them.
    test.item('session', jsonb_build_object('id', md5('s')::uuid, 'at', v_at, 'name', 1, 'params', 'x')),
    test.item('event', jsonb_build_object('id', md5('e')::uuid, 'at', v_at, 'user_id', 'u-42')),
    test.item('event', '{"name": "not a name"}'),
    test.item('user_property', jsonb_build_object('id', md5('p')::uuid, 'at', v_at)),
    test.item('crash', jsonb_build_object('id', md5('c')::uuid, 'at', v_at, 'app', '{"version": "1.3.0"}'::jsonb)),
    test.item('trace', jsonb_build_object('id', md5('t')::uuid, 'at', v_at)));
begin
  perform test.reset();
  update public.crashlytics_settings set live_enabled = true;
  -- As the app calls it.
  perform test.act_as('anon');
  perform test.ingest(v_batch);
  perform test.act_as('postgres');
  perform test.expect((select jsonb_agg(jsonb_build_object('topic', m.topic, 'event', m.event, 'private', m.private)) from realtime.messages m),
                      '[{"topic": "crashlytics:live", "event": "items", "private": true}]', 'the message');
  perform test.expect((select jsonb_agg(e - 'at' order by n) from realtime.messages m, jsonb_array_elements(m.payload -> 'items') with ordinality as x(e, n)),
    jsonb_build_array(
      jsonb_build_object('id', md5('s')::uuid, 'type', 'session', 'name', null, 'params', null, 'app_version', '1.4.0'),
      jsonb_build_object('id', md5('e')::uuid, 'type', 'event', 'name', 'purchase', 'app_version', '1.4.0',
                         'params', '{"value": 9.9, "currency": "BRL", "first": true}'::jsonb),
      jsonb_build_object('id', md5('p')::uuid, 'type', 'user_property', 'name', 'plan', 'params', null, 'app_version', '1.4.0'),
      jsonb_build_object('id', md5('c')::uuid, 'type', 'crash', 'name', 'StateError', 'params', null, 'app_version', '1.3.0'),
      jsonb_build_object('id', md5('t')::uuid, 'type', 'trace', 'name', 'GET api.example.com/items/*', 'params', null,
                         'app_version', '1.4.0')), 'the items: not the invalid one, and no user_id');
  perform test.expect((select array_agg(distinct (e ->> 'at')::timestamptz) from realtime.messages m, jsonb_array_elements(m.payload -> 'items') e),
                      array[v_at::timestamptz], 'when they happened');
  perform test.expect((select payload - 'items' from realtime.messages),
                      jsonb_build_object('install_id', test.install(), 'platform', 'android'), 'the install and its platform');

  perform test.ingest(v_batch);
  perform test.expect((select count(*) from realtime.messages), 1::bigint, 'after the same batch again');
end
$$;

\echo '== a user property over the limit is not sent'
do $$
begin
  truncate realtime.messages;
  perform test.reset();
  update public.crashlytics_settings set live_enabled = true;
  perform test.ingest((select jsonb_agg(test.item('user_property', jsonb_build_object('name', 'p' || n))) from generate_series(1, 27) n));
  perform test.expect((select jsonb_array_length(payload -> 'items') from realtime.messages), 25, 'the items');
end
$$;

\echo '== a broadcast that fails loses nothing'
do $$
begin
  truncate realtime.messages;
  perform test.reset();
  update public.crashlytics_settings set live_enabled = true;
  perform set_config('test.realtime', 'down', true);
  perform test.expect(test.ingest(jsonb_build_array(test.item('event'))), test.answer(1, 0), 'the answer');
  perform test.expect((select count(*) from public.crashlytics_events), 1::bigint, 'the event');
end
$$;

\echo '== only an admin reads the topic, whatever other policy the project has; the other topics are left alone'
-- A role of the project's own, which a JWT can name.
\if :create_roles
create role shopper nologin;
\endif
grant usage on schema realtime to shopper;
grant select on realtime.messages to shopper;
do $$
declare
  v_role text;
  v_sql text := 'select string_agg(topic, '' '' order by topic) from realtime.messages';
  v_topics text;
begin
  truncate realtime.messages;
  delete from public.crashlytics_admins;
  insert into public.crashlytics_admins (user_id) values (md5('alice')::uuid);
  perform realtime.send('{}', 'items', 'crashlytics:live', true);
  perform realtime.send('{}', 'text', 'chat', true);

  perform test.act_as('authenticated', md5('alice')::uuid);
  execute v_sql into v_topics;
  perform test.expect(v_topics, 'crashlytics:live', 'an admin');
  perform test.act_as('authenticated', md5('bob')::uuid);
  execute v_sql into v_topics;
  perform test.expect(v_topics, null, 'a user who is not an admin');
  perform test.act_as('postgres');

  create policy everything on realtime.messages for all to public using (true) with check (true);
  perform test.act_as('authenticated', md5('alice')::uuid);
  execute v_sql into v_topics;
  perform test.expect(v_topics, 'chat crashlytics:live', 'an admin, with a policy for everyone');
  perform test.act_as('authenticated', md5('bob')::uuid);
  execute v_sql into v_topics;
  perform test.expect(v_topics, 'chat', 'a user who is not an admin, with a policy for everyone');
  foreach v_role in array array['anon', 'shopper'] loop
    perform test.act_as(v_role);
    execute v_sql into v_topics;
    perform test.expect(v_topics, 'chat', format('%s, with a policy for everyone', v_role));
  end loop;

  perform test.act_as('authenticated', md5('bob')::uuid);
  perform test.expect_error('insert into realtime.messages (topic) values (''crashlytics:live'')', '42501');
  insert into realtime.messages (topic) values ('chat');
  perform test.act_as('postgres');
end
$$;
drop schema realtime cascade;

\echo 'All SQL tests passed.'
