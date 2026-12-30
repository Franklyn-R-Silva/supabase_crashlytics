-- Tests for the dashboard section of supabase/crashlytics.sql. tool/test_sql.sh
-- runs this after crashlytics_test.sql, in the same database, so the script is
-- installed and that file's test.* helpers are there.
--
-- The fixture below is sent through crashlytics_ingest. Every number the
-- tests expect is counted by hand from it in the comments.

set client_min_messages = warning;
-- The functions answer in UTC whatever the caller's time zone; so does this file.
set timezone = 'UTC';
\echo '== dashboard, default grants:' :default_grants

-- =============================================================================
-- Helpers
-- =============================================================================

-- Sends p_items as install p_install (md5 of the name) on that device and app,
-- and fails unless every item is accepted.
create function test.dash_ingest(p_install text, p_platform text, p_version text, p_model text, p_os text, p_items jsonb,
                                 p_locale text default 'en_US')
returns void language plpgsql as $$
begin
  perform test.expect(public.crashlytics_ingest(jsonb_build_object(
                        'v', 1, 'install_id', md5(p_install)::uuid,
                        'app', jsonb_build_object('version', p_version, 'build', '1', 'package', 'com.example.app'),
                        'device', jsonb_build_object('platform', p_platform, 'os_version', p_os, 'model', p_model,
                                                     'manufacturer', null, 'locale', p_locale),
                        'items', p_items)),
                      test.answer(jsonb_array_length(p_items), 0), format('the batch of %s', p_install));
end
$$;

-- Ids are md5 of a name, so the tests can name them.
create function test.dash_session(p_name text, p_at text, p_engagement_ms integer default null) returns jsonb language sql as $$
  select test.item('session', jsonb_build_object('id', md5(p_name)::uuid, 'at', p_at, 'last_seen_at', p_at,
                                                 'engagement_ms', p_engagement_ms))
$$;

create function test.dash_event(p_session text, p_at text, p_name text, p_params jsonb) returns jsonb language sql as $$
  select test.item('event', jsonb_build_object('session_id', md5(p_session)::uuid, 'at', p_at, 'name', p_name,
                                               'params', p_params))
$$;

-- In the issue whose fingerprint is p_issue 64 times.
create function test.dash_crash(p_name text, p_session text, p_at text, p_issue text, p_fatal boolean,
                                p_fields jsonb default '{}') returns jsonb language sql as $$
  select test.item('crash', jsonb_build_object('id', md5(p_name)::uuid, 'session_id', md5(p_session)::uuid, 'at', p_at,
                                               'fingerprint', repeat(p_issue, 64), 'title', 'issue ' || p_issue,
                                               'fatal', p_fatal) || p_fields)
$$;

create function test.dash_trace(p_at text, p_kind text, p_name text, p_duration numeric, p_metrics jsonb default '{}')
returns jsonb language sql as $$
  select test.item('trace', jsonb_build_object('at', p_at, 'kind', p_kind, 'name', p_name, 'duration_ms', p_duration,
                                               'attributes', '{}'::jsonb, 'metrics', p_metrics))
$$;

-- GET api.example.com/items/*; status "0" means no response, which names its error.
create function test.dash_http(p_at text, p_duration numeric, p_status text, p_bytes integer) returns jsonb language sql as $$
  select test.item('trace', jsonb_build_object(
    'at', p_at, 'kind', 'http', 'name', 'GET api.example.com/items/*', 'duration_ms', p_duration,
    'attributes', jsonb_build_object('method', 'GET', 'status', p_status, 'host', 'api.example.com')
                  || case when p_status = '0' then '{"error": "SocketException"}'::jsonb else '{}' end,
    'metrics', case when p_bytes is null then '{}' else jsonb_build_object('response_bytes', p_bytes) end))
$$;

create function test.dash_property(p_name text, p_value text) returns jsonb language sql as $$
  select test.item('user_property', jsonb_build_object('name', p_name, 'value', p_value))
$$;

-- security definer: the tests call it while acting as the admin, who cannot
-- read the tables.
create function test.issue_id(p_issue text) returns bigint language sql security definer as $$
  select (test.issue(repeat(p_issue, 64))).id
$$;

-- An issue list as "<issue>:<crashes>/<users> ...", in its order.
create function test.issue_list(p_result jsonb) returns text language sql as $$
  select coalesce(string_agg(format('%s:%s/%s', left(i ->> 'fingerprint', 1), i ->> 'crashes', i ->> 'users'), ' '
                             order by n), '')
    from jsonb_array_elements(p_result -> 'issues') with ordinality x(i, n)
$$;

create function test.as_admin() returns void language sql as $$
  select test.act_as('authenticated', md5('alice')::uuid)
$$;

-- security definer, as test.issue_id.
create function test.last_target() returns bigint language sql security definer as $$
  select max(id) from public.crashlytics_alert_targets
$$;

-- A call of every dash function, those that take them over [%1$L, %2$L) and
-- on issue %3$s.
create function test.dash_calls() returns text[] language sql as $$
  select array[
    'select public.crashlytics_dash_overview(%1$L, %2$L)',
    'select public.crashlytics_dash_issues(%1$L, %2$L)',
    'select public.crashlytics_dash_issue(%3$s, %1$L, %2$L)',
    'select public.crashlytics_dash_issue_crashes(%3$s, %1$L, %2$L)',
    'select public.crashlytics_dash_set_issue(%3$s, null, null)',
    'select public.crashlytics_dash_settings()',
    'select public.crashlytics_dash_set_settings(''{}'')',
    'select public.crashlytics_dash_set_key_event(''purchase'', false)',
    'select public.crashlytics_dash_alert_targets()',
    'select public.crashlytics_dash_set_alert_target(p_name => ''hook'', p_kind => ''webhook'', p_url => ''https://ci.acme.dev/'')',
    'select public.crashlytics_dash_test_alert_target(test.last_target())',
    'select public.crashlytics_dash_delete_alert_target(test.last_target())',
    'select public.crashlytics_dash_events(%1$L, %2$L)',
    'select public.crashlytics_dash_event(''purchase'', %1$L, %2$L)',
    'select public.crashlytics_dash_user_properties(%1$L, %2$L)',
    'select public.crashlytics_dash_performance(%1$L, %2$L)',
    'select public.crashlytics_dash_trace(''http'', ''GET api.example.com/items/*'', %1$L, %2$L)']
$$;

-- =============================================================================
-- What is installed
-- =============================================================================

\echo '== the views are closed to anon and authenticated, open to service_role'
do $$
declare
  v_views regclass[] := array['public.crashlytics_crash_free_daily', 'public.crashlytics_top_issues', 'public.crashlytics_dau',
                              'public.crashlytics_event_counts_daily',
                              'public.crashlytics_trace_percentiles_daily']::regclass[];
begin
  perform test.expect((select string_agg(c.relname || ':' || r.rolname, ' ') from pg_class c, pg_roles r
                        where c.oid = any (v_views) and r.rolname in ('anon', 'authenticated')
                          and has_table_privilege(r.rolname, c.oid, 'select, insert, update, delete, truncate, references, trigger')),
                      null, 'view privileges of anon and authenticated');
  perform test.expect((select string_agg(distinct a.privilege_type, ' ') from pg_class c, aclexplode(c.relacl) a
                        where c.oid = any (v_views) and a.grantee = 'service_role'::regrole),
                      'SELECT', 'view privileges of service_role');
  perform test.expect((select count(*) from pg_class c, aclexplode(c.relacl) a
                        where c.oid = any (v_views) and a.grantee = 'service_role'::regrole), 5::bigint,
                      'service_role reads every view');
  perform test.expect((select count(*) from pg_class c, aclexplode(c.relacl) a
                        where c.oid = any (v_views) and a.grantee = 0), 0::bigint, 'views anyone may read');
  perform test.expect((select bool_and('security_invoker=true' = any (c.reloptions)) from pg_class c where c.oid = any (v_views)),
                      true, 'security_invoker on every view');
end
$$;

-- =============================================================================
-- The fixture
-- =============================================================================

-- The range of most tests is R = [2026-03-01, 2026-03-04): the days D1, D2, D3.
--
-- Install    device                      sessions (started)       events                         crashes
-- A android  1.4.0 Pixel 8 "15 (API 35)"  s1 D1 10:00 (crashed)   D1 purchase {10 BRL}           k1 issue 1 fatal D1 10:30 (s1)
--                                         s2 D2 09:00             D2 purchase {20 BRL}           k3 issue 1 D2 09:30
--                                         s3 D3 12:00             D3 screen_view /cart
-- B android  1.4.0 Pixel 7 "14 (API 34)"  s4 D1 11:00             D1 purchase {10 USD}           z2 issue 3 D1 11:30
--                                         s5 D3 08:00 (crashed)   D3 screen_view /home           k2 issue 1 fatal D3 08:10 (s5)
-- C ios      1.5.0 iPhone15,2 "18.2"      s6 D2 14:00             D2 purchase {30 BRL first},    k4..k7 issue 2 D2 14:05..14:08
--                                                                 D2 screen_view /cart
-- D android  1.4.0 Pixel 6                s7 02-10                                               z1 issue 3 02-15, app 1.3.0
-- E android  1.4.0 Pixel 6                s8 03-04 00:00 (= end   purchase 02-01 23:59:59        k8 issue 4 fatal 03-04 00:00
--                                         of R, crashed)
-- F android  1.4.0 Pixel 6                                        purchase 02-02 00:00 {999 EUR}
--
-- Traces in R (http is GET api.example.com/items/*, with response_bytes):
--   A: http 100 ms D1 "200" 1000 B, http 200 ms D2 "200" 2000 B, screen /cart 1000 ms D1 (frames 60/3/0),
--      app_start cold_start 800 ms D1, custom checkout 50 ms D3
--   B: http 300 ms D1 "404" 3000 B, http 500 ms D3 "200" 5000 B, custom checkout 70, 90, 110 ms D3
--   C: http 400 ms D2 "0" (no response, no bytes), screen /cart 3000 ms D2 (frames 180/9/1)
--   F: http 10000 ms 02-20, outside R.
-- Countries, from the locale: C is BR, D has none, the others are US.
-- Engagement, in seconds: s1 60, s2 30, s4 90, s5 15, s6 45; the others send none.
-- User properties: A plan=pro level=3, B plan=free, C plan=pro, D plan=pro, F plan=free.
-- Issue 3 is closed before z2 arrives, so it is regressed. k2 is symbolicated.
\echo '== the fixture, sent through crashlytics_ingest'
do $$
declare
  v_closed jsonb;
begin
  perform test.reset();
  delete from public.crashlytics_admins;
  insert into public.crashlytics_admins (user_id) values (md5('alice')::uuid);

  perform test.dash_ingest('A', 'android', '1.4.0', 'Pixel 8', '15 (API 35)', jsonb_build_array(
    test.dash_session('s1', '2026-03-01T10:00:00Z', 60000),
    test.dash_session('s2', '2026-03-02T09:00:00Z', 30000),
    test.dash_session('s3', '2026-03-03T12:00:00Z'),
    test.dash_event('s1', '2026-03-01T10:05:00Z', 'purchase', '{"value": 10, "currency": "BRL"}'),
    test.dash_event('s2', '2026-03-02T09:10:00Z', 'purchase', '{"value": 20, "currency": "BRL"}'),
    test.dash_event('s3', '2026-03-03T12:01:00Z', 'screen_view', '{"screen_name": "/cart"}'),
    test.dash_crash('k1', 's1', '2026-03-01T10:30:00Z', '1', true),
    test.dash_crash('k3', 's2', '2026-03-02T09:30:00Z', '1', false),
    test.dash_http('2026-03-01T10:01:00Z', 100, '200', 1000),
    test.dash_http('2026-03-02T09:01:00Z', 200, '200', 2000),
    test.dash_trace('2026-03-01T10:10:00Z', 'screen', '/cart', 1000, '{"frames_total": 60, "frames_slow": 3, "frames_frozen": 0}'),
    test.dash_trace('2026-03-01T10:00:00Z', 'app_start', 'cold_start', 800),
    test.dash_trace('2026-03-03T12:05:00Z', 'custom', 'checkout', 50),
    test.dash_property('plan', 'pro'),
    test.dash_property('level', '3')));
  perform test.dash_ingest('B', 'android', '1.4.0', 'Pixel 7', '14 (API 34)', jsonb_build_array(
    test.dash_session('s4', '2026-03-01T11:00:00Z', 90000),
    test.dash_session('s5', '2026-03-03T08:00:00Z', 15000),
    test.dash_event('s4', '2026-03-01T11:05:00Z', 'purchase', '{"value": 10, "currency": "USD"}'),
    test.dash_event('s5', '2026-03-03T08:01:00Z', 'screen_view', '{"screen_name": "/home"}'),
    test.dash_crash('k2', 's5', '2026-03-03T08:10:00Z', '1', true),
    test.dash_http('2026-03-01T11:01:00Z', 300, '404', 3000),
    test.dash_http('2026-03-03T08:02:00Z', 500, '200', 5000),
    test.dash_trace('2026-03-03T08:03:00Z', 'custom', 'checkout', 70),
    test.dash_trace('2026-03-03T08:04:00Z', 'custom', 'checkout', 90),
    test.dash_trace('2026-03-03T08:05:00Z', 'custom', 'checkout', 110),
    test.dash_property('plan', 'free')));
  perform test.dash_ingest('C', 'ios', '1.5.0', 'iPhone15,2', '18.2', jsonb_build_array(
    test.dash_session('s6', '2026-03-02T14:00:00Z', 45000),
    test.dash_event('s6', '2026-03-02T14:01:00Z', 'purchase', '{"value": 30, "currency": "BRL", "first": true}'),
    test.dash_event('s6', '2026-03-02T14:02:00Z', 'screen_view', '{"screen_name": "/cart"}'),
    test.dash_crash('k4', 's6', '2026-03-02T14:05:00Z', '2', false),
    test.dash_crash('k5', 's6', '2026-03-02T14:06:00Z', '2', false),
    test.dash_crash('k6', 's6', '2026-03-02T14:07:00Z', '2', false),
    test.dash_crash('k7', 's6', '2026-03-02T14:08:00Z', '2', false),
    test.dash_http('2026-03-02T14:03:00Z', 400, '0', null),
    test.dash_trace('2026-03-02T14:04:00Z', 'screen', '/cart', 3000, '{"frames_total": 180, "frames_slow": 9, "frames_frozen": 1}'),
    test.dash_property('plan', 'pro')), 'pt_BR');
  perform test.dash_ingest('D', 'android', '1.4.0', 'Pixel 6', '13 (API 33)', jsonb_build_array(
    test.dash_session('s7', '2026-02-10T10:00:00Z'),
    test.dash_crash('z1', 's7', '2026-02-15T10:00:00Z', '3', false, '{"app": {"version": "1.3.0", "build": "30"}}'),
    test.dash_property('plan', 'pro')), 'pt');
  perform test.dash_ingest('E', 'android', '1.4.0', 'Pixel 6', '13 (API 33)', jsonb_build_array(
    test.dash_session('s8', '2026-03-04T00:00:00Z'),
    test.dash_event(null, '2026-02-01T23:59:59Z', 'purchase', '{"value": 1, "currency": "BRL"}'),
    test.dash_crash('k8', 's8', '2026-03-04T00:00:00Z', '4', true)));
  perform test.dash_ingest('F', 'android', '1.4.0', 'Pixel 6', '13 (API 33)', jsonb_build_array(
    test.dash_event(null, '2026-02-02T00:00:00Z', 'purchase', '{"value": 999, "currency": "EUR"}'),
    test.dash_http('2026-02-20T00:00:00Z', 10000, '200', 9000),
    test.dash_property('plan', 'free')));

  -- Issue 3 closed from the dashboard, then a new crash of it. Closed on
  -- 02-20, between z1 and z2, as if the fixture ran then: a crash from
  -- before closed_at would leave it closed.
  perform test.as_admin();
  v_closed := public.crashlytics_dash_set_issue(test.issue_id('3'), 'closed');
  perform test.act_as('postgres');
  perform test.expect(v_closed ->> 'status', 'closed', 'issue 3 closed');
  update public.crashlytics_issues set closed_at = '2026-02-20T00:00:00Z' where id = test.issue_id('3');
  perform test.dash_ingest('B', 'android', '1.4.0', 'Pixel 7', '14 (API 34)', jsonb_build_array(
    test.dash_crash('z2', 's4', '2026-03-01T11:30:00Z', '3', false)));
  perform test.expect(row((test.issue(repeat('3', 64))).status, (test.issue(repeat('3', 64))).closed_at,
                          (test.issue(repeat('3', 64))).crash_count)::text,
                      row('regressed', '2026-02-20T00:00:00Z'::timestamptz, 2)::text,
                      'issue 3 regressed, still saying when it was closed');

  -- As the symbolize command does it; the fingerprint stays, so does the issue.
  perform public.crashlytics_symbolicate(md5('k2')::uuid, 'readable trace', '[]', repeat('1', 64), 'issue 1', null);

  perform test.expect((select string_agg(left(fingerprint, 1) || ':' || crash_count, ' ' order by fingerprint)
                         from public.crashlytics_issues), '1:3 2:4 3:2 4:1', 'the issues');
  perform test.expect((select string_agg(id::text, ' ' order by started_at) from public.crashlytics_sessions where crashed),
                      md5('s1')::uuid || ' ' || md5('s5')::uuid || ' ' || md5('s8')::uuid, 'the crashed sessions');
end
$$;

-- =============================================================================
-- Who may call
-- =============================================================================

\echo '== non-admins get 42501 from every dash function, before anything else is checked'
do $$
declare
  v_call text;
  v_args text[];
  v_issue bigint := test.issue_id('2');
begin
  foreach v_call in array test.dash_calls() loop
    -- A valid range, then none at all: the admin check comes first.
    foreach v_args slice 1 in array array[array['2026-03-01T00:00:00Z', '2026-03-04T00:00:00Z'], array[null, null]::text[]] loop
      perform test.act_as('anon');
      perform test.expect_error(format(v_call, v_args[1], v_args[2], v_issue), '42501');
      perform test.act_as('service_role');
      perform test.expect_error(format(v_call, v_args[1], v_args[2], v_issue), '42501');
      perform test.act_as('authenticated', md5('bob')::uuid);
      perform test.expect_error(format(v_call, v_args[1], v_args[2], v_issue), '42501');
      perform test.act_as('authenticated');
      perform test.expect_error(format(v_call, v_args[1], v_args[2], v_issue), '42501');
      perform set_config('request.jwt.claims', '{"role": "authenticated", "sub": "user_2abc"}', true);
      perform test.expect_error(format(v_call, v_args[1], v_args[2], v_issue), '42501');
    end loop;
    perform test.as_admin();
    execute format(v_call, '2026-03-01T00:00:00Z', '2026-03-04T00:00:00Z', v_issue);
    perform test.act_as('postgres');
  end loop;
  perform test.expect(to_jsonb(test.issue(repeat('2', 64))) - 'id',
                      jsonb_build_object('fingerprint', repeat('2', 64), 'title', 'issue 2',
                                         'subtitle', 'StateError: Bad state: No element', 'kind', 'dart', 'fatal', false,
                                         'status', 'open', 'first_seen_at', '2026-03-02T14:05:00Z'::timestamptz,
                                         'last_seen_at', '2026-03-02T14:08:00Z'::timestamptz, 'first_version', '1.5.0',
                                         'last_version', '1.5.0', 'crash_count', 4, 'closed_at', null, 'notes', null),
                      'issue 2, untouched by the calls');
end
$$;

-- =============================================================================
-- Ranges and paging
-- =============================================================================

\echo '== a range must be given, in order, and at most 400 days long; pages and choices are checked'
do $$
declare
  v_call text;
  v_from timestamptz := '2026-03-01T00:00:00Z';
  v_issue bigint := test.issue_id('1');
begin
  perform test.as_admin();
  foreach v_call in array test.dash_calls() loop
    continue when v_call ~ 'dash_set|alert_target';
    execute format(v_call, v_from, v_from + interval '400 days', v_issue);
    perform test.expect_error(format(v_call, v_from, v_from + interval '400 days 1 second', v_issue), '22023');
    perform test.expect_error(format(v_call, null, v_from, v_issue), '22023');
    perform test.expect_error(format(v_call, v_from, null, v_issue), '22023');
    perform test.expect_error(format(v_call, v_from, v_from, v_issue), '22023');
    perform test.expect_error(format(v_call, v_from + interval '1 day', v_from, v_issue), '22023');
  end loop;

  foreach v_call in array array[
    'select public.crashlytics_dash_issues(%1$L, %2$L, p_limit => %3$s, p_offset => %4$s)',
    format('select public.crashlytics_dash_issue_crashes(%s, %%1$L, %%2$L, p_limit => %%3$s, p_offset => %%4$s)', v_issue),
    'select public.crashlytics_dash_events(%1$L, %2$L, p_limit => %3$s, p_offset => %4$s)',
    'select public.crashlytics_dash_performance(%1$L, %2$L, p_limit => %3$s, p_offset => %4$s)'] loop
    execute format(v_call, v_from, v_from + interval '1 day', 1, 0);
    perform test.expect_error(format(v_call, v_from, v_from + interval '1 day', 0, 0), '22023');
    perform test.expect_error(format(v_call, v_from, v_from + interval '1 day', 'null', 0), '22023');
    perform test.expect_error(format(v_call, v_from, v_from + interval '1 day', 1, -1), '22023');
    perform test.expect_error(format(v_call, v_from, v_from + interval '1 day', 1, 'null'), '22023');
  end loop;

  perform test.expect_error(format('select public.crashlytics_dash_issues(%L, %L, p_status => ''fixed'')',
                                   v_from, v_from + interval '1 day'), '22023');
  perform test.expect_error(format('select public.crashlytics_dash_issues(%L, %L, p_sort => ''events'')',
                                   v_from, v_from + interval '1 day'), '22023');
  perform test.expect_error(format('select public.crashlytics_dash_issues(%L, %L, p_sort => null)',
                                   v_from, v_from + interval '1 day'), '22023');
  perform test.expect_error(format('select public.crashlytics_dash_performance(%L, %L, p_kind => ''db'')',
                                   v_from, v_from + interval '1 day'), '22023');
  perform test.expect_error(format('select public.crashlytics_dash_issue(999999, %L, %L)', v_from, v_from + interval '1 day'),
                            'P0002');
  perform test.expect_error(format('select public.crashlytics_dash_issue_crashes(999999, %L, %L)',
                                   v_from, v_from + interval '1 day'), 'P0002');
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Overview
-- =============================================================================

\echo '== overview: crash-free users and sessions, DAU/WAU/MAU, new and regressed issues, per day'
do $$
declare
  v_from timestamptz := '2026-03-01T00:00:00Z';
  v_to timestamptz := '2026-03-04T00:00:00Z';
  v jsonb;
begin
  perform test.as_admin();

  -- Users with a session in R: A, B, C. Fatal crashes in R: k1 (A), k2 (B); C
  -- is the only crash-free one: 1/3. Sessions in R: s1..s6 (s8 starts at the
  -- end of R, which is out); crashed s1 and s5: 4/6.
  -- Active users are counted by sessions only. dau, the day before 03-04:
  -- A (s3), B (s5) = 2. wau, from 02-25: A, B, C = 3. mau, from 02-02 00:00:
  -- A, B, C, D (s7 02-10) = 4; F, with only an event at 02-02 00:00, is not
  -- active.
  -- Crashes in R: k1, k3, k2 (issue 1), k4..k7 (issue 2), z2 (issue 3) = 8,
  -- k1 and k2 fatal. New: issues 1 and 2 (issue 3 was first seen on 02-15).
  -- Regressed: issue 3. Engagement: 240 s in 6 sessions of 3 users.
  v := public.crashlytics_dash_overview(v_from, v_to);
  perform test.expect(v - 'daily' - 'countries', '{"crash_free_users": {"total": 3, "crash_free": 1, "rate": 0.333333},
                                     "crash_free_sessions": {"total": 6, "crash_free": 4, "rate": 0.666667},
                                     "engagement_ms": {"per_session": 40000, "per_user": 80000},
                                     "dau": 2, "wau": 3, "mau": 4, "crashes": 8, "fatal_crashes": 2,
                                     "new_issues": 2, "regressed_issues": 1, "key_events": []}'::jsonb, 'overview of R');
  -- D1: active A, B; users A, B, crash-free B (A had k1 that day); sessions
  --     s1, s4, crash-free s4; crashes k1, z2.
  -- D2: active A, C; users A, C, both crash-free (k3..k7 are not fatal);
  --     sessions s2, s6; crashes k3, k4..k7.
  -- D3: active A, B; users A, B, crash-free A (B had k2); sessions s3, s5,
  --     crash-free s3; crashes k2.
  perform test.expect(v -> 'daily', '[
    {"day": "2026-03-01", "active_users": 2, "users": 2, "crash_free_users": 1, "sessions": 2, "crash_free_sessions": 1, "crashes": 2},
    {"day": "2026-03-02", "active_users": 2, "users": 2, "crash_free_users": 2, "sessions": 2, "crash_free_sessions": 2, "crashes": 5},
    {"day": "2026-03-03", "active_users": 2, "users": 2, "crash_free_users": 1, "sessions": 2, "crash_free_sessions": 1, "crashes": 1}
  ]'::jsonb, 'overview of R, per day');
  -- US: A with s1..s3 and B with s4, s5, each with a fatal crash. BR: C with s6.
  perform test.expect(v -> 'countries', '[
    {"country": "US", "users": 2, "crash_free_users": 0, "sessions": 5},
    {"country": "BR", "users": 1, "crash_free_users": 1, "sessions": 1}
  ]'::jsonb, 'overview of R, per country');
  -- D alone, whose country is unknown.
  perform test.expect(public.crashlytics_dash_overview('2026-02-10T00:00:00Z', '2026-02-11T00:00:00Z') -> 'countries',
                      '[{"country": null, "users": 1, "crash_free_users": 1, "sessions": 1}]'::jsonb, 'an unknown country');

  -- Android: users A, B, both with a fatal crash: 0/2; sessions s1..s5,
  -- crash-free s2, s3, s4: 3/5. dau A, B; wau A, B; mau A, B, D. Crashes
  -- k1, k2, k3, z2. New: issue 1 (issue 2 is iOS only). Regressed: issue 3.
  -- Engagement: 195 s.
  v := public.crashlytics_dash_overview(v_from, v_to, 'android');
  perform test.expect(v - 'daily' - 'countries', '{"crash_free_users": {"total": 2, "crash_free": 0, "rate": 0},
                                     "crash_free_sessions": {"total": 5, "crash_free": 3, "rate": 0.6},
                                     "engagement_ms": {"per_session": 39000, "per_user": 97500},
                                     "dau": 2, "wau": 2, "mau": 3, "crashes": 4, "fatal_crashes": 2,
                                     "new_issues": 1, "regressed_issues": 1, "key_events": []}'::jsonb,
                      'overview of R on android');
  -- 1.5.0: C alone, crash-free, active on D2 only.
  v := public.crashlytics_dash_overview(v_from, v_to, null, '1.5.0');
  perform test.expect(v - 'daily' - 'countries', '{"crash_free_users": {"total": 1, "crash_free": 1, "rate": 1},
                                     "crash_free_sessions": {"total": 1, "crash_free": 1, "rate": 1},
                                     "engagement_ms": {"per_session": 45000, "per_user": 45000},
                                     "dau": 0, "wau": 1, "mau": 1, "crashes": 4, "fatal_crashes": 0,
                                     "new_issues": 1, "regressed_issues": 0, "key_events": []}'::jsonb, 'overview of R for 1.5.0');
  -- Nothing matches: no rate, and a day for each day all the same.
  v := public.crashlytics_dash_overview(v_from, v_to, 'ios', '1.4.0');
  perform test.expect(v, '{"crash_free_users": {"total": 0, "crash_free": 0, "rate": null},
                           "crash_free_sessions": {"total": 0, "crash_free": 0, "rate": null},
                           "engagement_ms": {"per_session": null, "per_user": null},
                           "dau": 0, "wau": 0, "mau": 0, "crashes": 0, "fatal_crashes": 0,
                           "new_issues": 0, "regressed_issues": 0, "key_events": [], "countries": [], "daily": [
    {"day": "2026-03-01", "active_users": 0, "users": 0, "crash_free_users": 0, "sessions": 0, "crash_free_sessions": 0, "crashes": 0},
    {"day": "2026-03-02", "active_users": 0, "users": 0, "crash_free_users": 0, "sessions": 0, "crash_free_sessions": 0, "crashes": 0},
    {"day": "2026-03-03", "active_users": 0, "users": 0, "crash_free_users": 0, "sessions": 0, "crash_free_sessions": 0, "crashes": 0}
  ]}'::jsonb, 'overview with nothing in it');

  -- D2 alone: A's fatal crash was on D1, so both users are crash-free. The
  -- windows end at 03-03: dau A, C; wau from 02-24 A, B, C; mau from 02-01
  -- A, B, C, D (E and F have only events then). New: issue 2.
  v := public.crashlytics_dash_overview(v_from + interval '1 day', v_from + interval '2 days');
  perform test.expect(v, '{"crash_free_users": {"total": 2, "crash_free": 2, "rate": 1},
                           "crash_free_sessions": {"total": 2, "crash_free": 2, "rate": 1},
                           "engagement_ms": {"per_session": 37500, "per_user": 37500},
                           "dau": 2, "wau": 3, "mau": 4, "crashes": 5, "fatal_crashes": 0,
                           "new_issues": 1, "regressed_issues": 0, "key_events": [],
                           "countries": [{"country": "BR", "users": 1, "crash_free_users": 1, "sessions": 1},
                                         {"country": "US", "users": 1, "crash_free_users": 1, "sessions": 1}], "daily": [
    {"day": "2026-03-02", "active_users": 2, "users": 2, "crash_free_users": 2, "sessions": 2, "crash_free_sessions": 2, "crashes": 5}
  ]}'::jsonb, 'overview of D2');

  -- Half days, 03-01 12:00 to 03-02 12:00: both days are in the series,
  -- counting only what is in the range: on 03-01 nothing after noon, on 03-02
  -- A's s2, its purchase and k3, all before noon.
  v := public.crashlytics_dash_overview(v_from + interval '12 hours', v_from + interval '36 hours');
  perform test.expect(v -> 'daily', '[
    {"day": "2026-03-01", "active_users": 0, "users": 0, "crash_free_users": 0, "sessions": 0, "crash_free_sessions": 0, "crashes": 0},
    {"day": "2026-03-02", "active_users": 1, "users": 1, "crash_free_users": 1, "sessions": 1, "crash_free_sessions": 1, "crashes": 1}
  ]'::jsonb, 'overview of two half days');

  -- The caller's time zone changes nothing: days and times are UTC.
  perform set_config('timezone', 'America/Sao_Paulo', true);
  perform test.expect(public.crashlytics_dash_overview(v_from, v_to) -> 'daily' -> 0 ->> 'day', '2026-03-01',
                      'days in another time zone');
  perform test.expect(public.crashlytics_dash_issue_crashes(test.issue_id('1'), v_from, v_to) -> 'crashes' -> 0 ->> 'occurred_at',
                      '2026-03-03T08:10:00+00:00', 'times in another time zone');
  perform set_config('timezone', 'UTC', true);
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Issues
-- =============================================================================

\echo '== issues: in the range, sorted by crashes or users, filtered by status, platform and version, paged'
do $$
declare
  v_from timestamptz := '2026-03-01T00:00:00Z';
  v_to timestamptz := '2026-03-04T00:00:00Z';
  v_two jsonb := to_jsonb(test.issue(repeat('2', 64)));
  v jsonb;
begin
  perform test.as_admin();
  -- In R: issue 2 has 4 crashes of 1 user (C), issue 1 3 of 2 (A, B), issue
  -- 3 1 of 1 (z2; z1 is older). Issue 4's only crash is at the end of R.
  v := public.crashlytics_dash_issues(v_from, v_to);
  perform test.expect(v ->> 'total', '3', 'total');
  perform test.expect(test.issue_list(v), '2:4/1 1:3/2 3:1/1', 'by crashes');
  perform test.expect(v -> 'issues' -> 0, v_two || '{"crashes": 4, "users": 1}',
                      'an issue in the list: its row, crashes and users in the range');
  -- 2 and 3 have one user each: more crashes first.
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, p_sort => 'users')),
                      '1:3/2 2:4/1 3:1/1', 'by users');
  v := public.crashlytics_dash_issues(v_from, v_to, p_limit => 1, p_offset => 1);
  perform test.expect(row(v ->> 'total', test.issue_list(v))::text, '(3,1:3/2)', 'the second page of one');
  v := public.crashlytics_dash_issues(v_from, v_to, p_offset => 3);
  perform test.expect(row(v ->> 'total', v ->> 'issues')::text, '(3,[])', 'past the end');
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, p_status => 'regressed')), '3:1/1',
                      'regressed');
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, p_status => 'open')), '2:4/1 1:3/2', 'open');
  perform test.expect(public.crashlytics_dash_issues(v_from, v_to, p_status => 'closed'), '{"total": 0, "issues": []}'::jsonb,
                      'closed');
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, 'android')), '1:3/2 3:1/1', 'android');
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, null, '1.5.0')), '2:4/1', '1.5.0');
  -- D2: k3 of issue 1, k4..k7 of issue 2.
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from + interval '1 day', v_from + interval '2 days')),
                      '2:4/1 1:1/1', 'D2');
  -- Search: every issue's subtitle is 'StateError: Bad state: No element'.
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, p_query => 'ISSUE 1')), '1:3/2',
                      'search by title, any case');
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, p_query => 'stateerror')),
                      '2:4/1 1:3/2 3:1/1', 'search by exception type, in the subtitle');
  v := public.crashlytics_dash_issues(v_from, v_to, p_limit => 1, p_query => 'issue');
  perform test.expect(row(v ->> 'total', test.issue_list(v))::text, '(3,2:4/1)', 'a search pages');
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, p_status => 'regressed', p_query => 'issue')),
                      '3:1/1', 'a search within a status');
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, p_query => 'issue_1')), '',
                      '_ is literal');
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, p_query => '%')), '', '% is literal');
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, p_query => '!')), '', '! is literal');
  perform test.expect(test.issue_list(public.crashlytics_dash_issues(v_from, v_to, p_query => ' ')), '2:4/1 1:3/2 3:1/1',
                      'a blank search is none');
  perform test.expect_error(format('select public.crashlytics_dash_issues(%L, %L, p_query => %L)', v_from, v_to,
                                   repeat('x', 201)), '22023');
  perform test.act_as('postgres');
end
$$;

\echo '== an issue: its numbers, breakdowns and latest crash, with the symbolicated trace; its crashes'
do $$
declare
  v_from timestamptz := '2026-03-01T00:00:00Z';
  v_to timestamptz := '2026-03-04T00:00:00Z';
  v_one bigint := test.issue_id('1');
  v jsonb;
begin
  perform test.as_admin();
  -- Issue 1 in R: k1 (A, D1), k3 (A, D2), k2 (B, D3, the latest).
  v := public.crashlytics_dash_issue(v_one, v_from, v_to);
  perform test.expect(v - 'issue' - 'crash', '{"crashes": 3, "users": 2,
    "daily": [{"day": "2026-03-01", "crashes": 1}, {"day": "2026-03-02", "crashes": 1}, {"day": "2026-03-03", "crashes": 1}],
    "versions": [{"value": "1.4.0", "crashes": 3}],
    "devices": [{"value": "Pixel 8", "crashes": 2}, {"value": "Pixel 7", "crashes": 1}],
    "os_versions": [{"value": "15 (API 35)", "crashes": 2}, {"value": "14 (API 34)", "crashes": 1}],
    "platforms": [{"value": "android", "crashes": 3}], "github_repo": null}'::jsonb, 'issue 1 in R');
  perform test.act_as('postgres');
  perform test.expect(v -> 'issue', to_jsonb(test.issue(repeat('1', 64))), 'its row');
  perform test.expect(v -> 'crash', (select to_jsonb(c) from public.crashlytics_crashes c where c.id = md5('k2')::uuid),
                      'its latest crash, whole');
  perform test.expect(row(v -> 'crash' ->> 'symbolicated_stack_trace', v -> 'crash' -> 'logs' -> 0 ->> 'message',
                          v -> 'crash' -> 'keys' ->> 'screen')::text,
                      '("readable trace","tapped checkout",cart)', 'with its symbolicated trace, logs and keys');
  perform test.as_admin();

  perform test.expect(public.crashlytics_dash_issue(v_one, v_from, v_to, p_crash_id => md5('k1')::uuid) -> 'crash' ->> 'id',
                      md5('k1')::uuid::text, 'another crash of it');
  perform test.expect(public.crashlytics_dash_issue(v_one, v_from, v_to, 'android', '1.4.0', md5('k3')::uuid) -> 'crash' ->> 'id',
                      md5('k3')::uuid::text, 'another crash of it, with filters');
  perform test.expect_error(format('select public.crashlytics_dash_issue(%s, %L, %L, p_crash_id => %L)',
                                   v_one, v_from, v_to, md5('k4')::uuid), 'P0002');
  perform test.expect(public.crashlytics_dash_issue(test.issue_id('2'), v_from, v_to, 'ios') -> 'crash' ->> 'id',
                      md5('k7')::uuid::text, 'the latest crash of issue 2');
  -- Issue 3 since February: z1 (D, 1.3.0), z2 (B, 1.4.0); a tie sorts by value.
  v := public.crashlytics_dash_issue(test.issue_id('3'), '2026-02-01T00:00:00Z', v_to);
  perform test.expect(row(v -> 'crashes', v -> 'users', v -> 'versions', v -> 'devices', v -> 'crash' ->> 'id')::text,
                      row(2, 2, '[{"value": "1.3.0", "crashes": 1}, {"value": "1.4.0", "crashes": 1}]'::jsonb,
                          '[{"value": "Pixel 6", "crashes": 1}, {"value": "Pixel 7", "crashes": 1}]'::jsonb,
                          md5('z2')::uuid)::text,
                      'issue 3 since February');
  -- None in the range.
  v := public.crashlytics_dash_issue(v_one, '2026-02-01T00:00:00Z', '2026-02-02T00:00:00Z');
  perform test.expect(v - 'issue', '{"crashes": 0, "users": 0, "daily": [{"day": "2026-02-01", "crashes": 0}],
                                     "versions": [], "devices": [], "os_versions": [], "platforms": [], "crash": null,
                                     "github_repo": null}'::jsonb,
                      'issue 1 when it had no crash');
  perform test.act_as('postgres');
  update public.crashlytics_settings set github_repo = 'acme/shop';
  perform test.expect_error('update public.crashlytics_settings set github_repo = ''acme/shop/issues''', '23514');
  perform test.expect_error('update public.crashlytics_settings set github_repo = ''acme/..''', '23514');
  perform test.expect_error('update public.crashlytics_settings set github_repo = ''a_b/shop''', '23514');
  perform test.as_admin();
  perform test.expect(public.crashlytics_dash_issue(v_one, v_from, v_to) ->> 'github_repo', 'acme/shop', 'the GitHub repository');
  perform test.act_as('postgres');
  update public.crashlytics_settings set github_repo = null;
  perform test.as_admin();

  -- Newest first: k2, k3, k1.
  v := public.crashlytics_dash_issue_crashes(v_one, v_from, v_to);
  perform test.expect(row(v ->> 'total', (select string_agg(c ->> 'id', ' ') from jsonb_array_elements(v -> 'crashes') c))::text,
                      row(3, md5('k2')::uuid || ' ' || md5('k3')::uuid || ' ' || md5('k1')::uuid)::text, 'its crashes');
  perform test.expect(v -> 'crashes' -> 0,
                      jsonb_build_object('id', md5('k2')::uuid, 'occurred_at', '2026-03-03T08:10:00Z'::timestamptz,
                                         'fatal', true, 'kind', 'dart', 'exception_type', 'StateError',
                                         'message', 'Bad state: No element', 'app_version', '1.4.0', 'app_build', '1',
                                         'platform', 'android', 'os_version', '14 (API 34)', 'model', 'Pixel 7',
                                         'install_id', md5('B')::uuid, 'session_id', md5('s5')::uuid, 'user_id', null,
                                         'symbolicated', true),
                      'a crash in the list');
  perform test.expect((v -> 'crashes' -> 1 -> 'symbolicated'), 'false'::jsonb, 'one not symbolicated');
  v := public.crashlytics_dash_issue_crashes(v_one, v_from, v_to, p_limit => 2, p_offset => 1);
  perform test.expect(row(v ->> 'total', (select string_agg(c ->> 'id', ' ') from jsonb_array_elements(v -> 'crashes') c))::text,
                      row(3, md5('k3')::uuid || ' ' || md5('k1')::uuid)::text, 'its crashes, paged');
  perform test.expect(public.crashlytics_dash_issue_crashes(v_one, v_from, v_to, 'ios'), '{"total": 0, "crashes": []}'::jsonb,
                      'none on iOS');
  perform test.act_as('postgres');
end
$$;

\echo '== status and notes change, and nothing else'
do $$
declare
  v_two bigint := test.issue_id('2');
  v_before jsonb := to_jsonb(test.issue(repeat('2', 64)));
  v jsonb;
begin
  perform test.as_admin();
  v := public.crashlytics_dash_set_issue(v_two, null, 'looked at it');
  perform test.expect(v, v_before || '{"notes": "looked at it"}', 'notes');
  v := public.crashlytics_dash_set_issue(v_two, 'muted');
  perform test.expect(v, v_before || '{"status": "muted", "notes": "looked at it"}', 'muted, notes kept');
  v := public.crashlytics_dash_set_issue(v_two, 'closed');
  perform test.expect(v, v_before || jsonb_build_object('status', 'closed', 'closed_at', now(), 'notes', 'looked at it'),
                      'closed now');
  perform test.act_as('postgres');
  update public.crashlytics_issues set closed_at = now() - interval '1 day' where id = v_two;
  perform test.as_admin();
  v := public.crashlytics_dash_set_issue(v_two, 'closed', 'again');
  perform test.expect(v, v_before || jsonb_build_object('status', 'closed', 'closed_at', now() - interval '1 day', 'notes', 'again'),
                      'closed again: still closed since then');
  v := public.crashlytics_dash_set_issue(v_two, 'open', '');
  perform test.expect(v, v_before, 'open, notes cleared: as it was');
  perform test.act_as('postgres');
  perform test.expect(to_jsonb(test.issue(repeat('2', 64))), v_before, 'what is stored');

  perform test.as_admin();
  v := public.crashlytics_dash_set_issue(v_two, null, repeat('n', 10000));
  perform test.expect(char_length(v ->> 'notes'), 10000, '10000 characters of notes');
  perform test.expect_error(format('select public.crashlytics_dash_set_issue(%s, null, %L)', v_two, repeat('n', 10001)), '22023');
  perform test.expect_error(format('select public.crashlytics_dash_set_issue(%s, ''regressed'')', v_two), '22023');
  perform test.expect_error(format('select public.crashlytics_dash_set_issue(%s, ''fixed'')', v_two), '22023');
  perform test.expect_error('select public.crashlytics_dash_set_issue(999999, ''closed'')', 'P0002');
  v := public.crashlytics_dash_set_issue(v_two, null, '');
  -- A regressed issue reopened forgets when it was closed.
  v := public.crashlytics_dash_set_issue(test.issue_id('3'), 'open');
  perform test.expect(row(v ->> 'status', v ->> 'closed_at', v ->> 'crash_count')::text, '(open,,2)', 'issue 3 reopened');
  perform test.act_as('postgres');
  perform test.expect(to_jsonb(test.issue(repeat('2', 64))), v_before, 'issue 2 after the refused calls');
  perform test.expect_counts_true();
end
$$;

-- =============================================================================
-- Settings
-- =============================================================================

\echo '== the source link template is saved and cleared; anything else is refused'
do $$
declare
  v_url text := 'https://github.com/acme/shop/blob/v{version}/lib/{path}#L{line}';
  v_all text := 'https://git.acme.dev/{package}/{revision}/{version}+{build}/{path}?plain=1#lines-{line}';
  v_long text := 'https://github.com/{path}#L{line}';
  v_before jsonb;
  v jsonb;
begin
  perform test.act_as('postgres');
  update public.crashlytics_settings set retention_days = 90, max_calls_per_minute = 60, source_url_template = null;
  perform test.as_admin();
  v_before := public.crashlytics_dash_settings();
  perform test.expect(v_before, '{"retention_days": 90, "max_calls_per_minute": 60, "source_url_template": null,
                                 "live_enabled": false}'::jsonb, 'the settings');
  v := public.crashlytics_dash_set_settings(jsonb_build_object('source_url_template', v_all));
  perform test.expect(v, v_before || jsonb_build_object('source_url_template', v_all), 'every placeholder');
  v_long := v_long || repeat('x', 2048 - char_length(v_long));
  v := public.crashlytics_dash_set_settings(jsonb_build_object('source_url_template', v_long));
  perform test.expect(v ->> 'source_url_template', v_long, '2048 characters');
  v := public.crashlytics_dash_set_settings(jsonb_build_object('source_url_template', v_url));
  perform test.expect(v ->> 'source_url_template', v_url, 'saved');

  foreach v in array array[
    'null', '[]', '"source_url_template"',
    '{"source_url_template": null}', '{"source_url_template": 1}',
    '{"source_url_template": "http://github.com/acme/shop/blob/v{version}/lib/{path}#L{line}"}',
    '{"source_url_template": "javascript:alert(1)//{path}{line}"}',
    '{"source_url_template": "https://{package}.acme.dev/{path}#L{line}"}',
    '{"source_url_template": "https://github.com{path}/#L{line}"}',
    '{"source_url_template": "https:///{path}#L{line}"}',
    '{"source_url_template": "https://github.com/acme/shop/blob/v{version}#L{line}"}',
    '{"source_url_template": "https://github.com/acme/shop/blob/v{version}/lib/{path}"}',
    '{"source_url_template": "https://github.com/acme/shop/blob/v{verison}/lib/{path}#L{line}"}',
    '{"source_url_template": "https://github.com/acme/shop/blob/v{}/lib/{path}#L{line}"}',
    '{"source_url_template": "https://github.com/acme/shop/blob/{version/lib/{path}#L{line}"}',
    '{"source_url_templat": ""}', '{"retention_days": 1}', '{"max_calls_per_minute": 1}', '{"live_enabled": true}',
    '{"source_url_template": "", "retention_days": 1}']::jsonb[]
    || jsonb_build_object('source_url_template', v_long || 'x') loop
    perform test.expect_error(format('select public.crashlytics_dash_set_settings(%L)', v), '22023');
  end loop;
  perform test.expect_error('select public.crashlytics_dash_set_settings(null)', '22023');
  perform test.expect(public.crashlytics_dash_set_settings('{}'), v_before || jsonb_build_object('source_url_template', v_url),
                      'nothing changed by the refused calls, nor by no key');
  perform test.expect(public.crashlytics_dash_set_settings('{"source_url_template": ""}'), v_before, 'cleared');

  -- By hand too, a template cannot leave https or let a crash name the host.
  perform test.act_as('postgres');
  perform test.expect_error('update public.crashlytics_settings set source_url_template = ''http://github.com/''', '23514');
  perform test.expect_error('update public.crashlytics_settings set source_url_template = ''https://{package}/''', '23514');
end
$$;

-- =============================================================================
-- Alerts
-- =============================================================================

\echo '== alert targets: added, changed without their URL, tested and deleted; the URL and the headers never come back'
do $$
declare
  v_id bigint;
  v_url text := 'https://ci.acme.dev/hook?key=s3cret-x9Zk';
  v_set text := 'select public.crashlytics_dash_set_alert_target(%s)';
  v_args text;
  v jsonb;
begin
  truncate net.calls, net._http_response;
  perform test.as_admin();
  v_id := public.crashlytics_dash_set_alert_target(p_name => 'mail', p_kind => 'webhook', p_url => v_url,
                                                    p_headers => '{"Authorization": "Bearer t0ken"}') ->> 'id';
  v := public.crashlytics_dash_alert_targets();
  perform test.expect(v, jsonb_build_object(
    'pg_net', true, 'threshold_job', false, 'dashboard_url', null, 'max_alerts_per_hour', 30, 'capped', 0,
    'alerts', '[]'::jsonb,
    'targets', jsonb_build_array(jsonb_build_object(
      'id', v_id, 'name', 'mail', 'kind', 'webhook', 'url', 'https://ci.acme.dev/…x9Zk', 'has_headers', true,
      'events', '["new", "regressed", "velocity", "trace"]'::jsonb, 'fatal_only', false, 'enabled', true))), 'the new target');

  perform public.crashlytics_dash_set_alert_target(v_id, p_name => 'e-mail', p_events => '{new}', p_fatal_only => true,
                                                   p_enabled => false);
  perform test.expect(public.crashlytics_dash_alert_targets() #> '{targets,0}',
                      (v #> '{targets,0}') || '{"name": "e-mail", "events": ["new"], "fatal_only": true, "enabled": false}',
                      'changed');
  perform test.act_as('postgres');
  perform test.expect((select row(url, headers)::text from public.crashlytics_alert_targets),
                      row(v_url, '{"Authorization": "Bearer t0ken"}'::jsonb)::text, 'the URL and the headers, kept');
  perform test.as_admin();

  foreach v_args in array array[
    'p_name => ''x''', 'p_name => ''x'', p_kind => ''webhook''', 'p_kind => ''webhook'', p_url => ''https://acme.dev/''',
    'p_name => ''x'', p_kind => ''email'', p_url => ''https://acme.dev/''',
    'p_name => ''x'', p_kind => ''webhook'', p_url => ''https://localhost/''',
    'p_name => '''', p_kind => ''webhook'', p_url => ''https://acme.dev/''',
    format('%s, p_name => %L', v_id, repeat('x', 101)), format('%s, p_kind => ''slack''', v_id),
    format('%s, p_events => ''{}''', v_id), format('%s, p_events => ''{new,crash}''', v_id),
    format('%s, p_events => ''{null}''', v_id),
    format('%s, p_headers => ''[]''', v_id), format('%s, p_headers => ''null''', v_id),
    format('%s, p_headers => ''{"a": 1}''', v_id), format('%s, p_headers => ''{"a b": "1"}''', v_id),
    -- The headers would go to a host they were not set for.
    format('%s, p_url => ''https://evil.dev/''', v_id)] loop
    perform test.expect_error(format(v_set, v_args), '22023');
  end loop;
  perform test.expect_error(format(v_set, '-1, p_name => ''x'''), 'P0002');
  perform test.expect_error('select public.crashlytics_dash_test_alert_target(-1)', 'P0002');
  perform test.expect_error('select public.crashlytics_dash_delete_alert_target(-1)', 'P0002');
  perform public.crashlytics_dash_set_alert_target(v_id, p_url => 'https://ci.acme.dev/other');
  perform public.crashlytics_dash_set_alert_target(v_id, p_url => 'https://hooks.slack.com/services/T0/B0/abcd',
                                                   p_kind => 'slack', p_headers => '{}', p_enabled => true);

  perform test.expect(public.crashlytics_dash_test_alert_target(v_id), '{"status": "sent"}'::jsonb, 'the test');
  perform test.act_as('postgres');
  perform test.expect((select row(url, headers, split_part(body ->> 'text', E'\n', 2))::text from net.calls),
                      row('https://hooks.slack.com/services/T0/B0/abcd', '{}'::jsonb, 'Test alert from the dashboard')::text,
                      'what it sent');
  perform test.expect((select count(*) from public.crashlytics_alerts), 0::bigint, 'it is not logged');

  -- A real one, answered by Slack, and one over the cap.
  update public.crashlytics_settings set max_alerts_per_hour = 1;
  perform test.ingest(jsonb_build_array(test.item('crash', jsonb_build_object('fingerprint', repeat('8', 64), 'fatal', true)),
                                        test.item('crash', jsonb_build_object('fingerprint', repeat('9', 64), 'fatal', true))),
                      md5('alerts')::uuid);
  insert into net._http_response (id, status_code, created)
  select request_id, s, c from public.crashlytics_alerts,
         -- The second is from before pg_net's ids started over.
         (values (404, now()), (200, now() - interval '1 hour')) r(s, c) where status = 'sent';
  perform test.as_admin();
  v := public.crashlytics_dash_alert_targets();
  perform test.expect((select string_agg(concat_ws(' ', a ->> 'title', a ->> 'target', a ->> 'event', a ->> 'status',
                                                   a ->> 'status_code'), ', ' order by n)
                         from jsonb_array_elements(v -> 'alerts') with ordinality x(a, n)),
                      'cart.dart - CartPage.build e-mail new capped, cart.dart - CartPage.build e-mail new sent 404', 'the alerts');
  perform test.expect(v ->> 'capped', '1', 'how many were over the cap');
  perform test.expect(v::text !~ 'T0/B0|s3cret|t0ken', true, 'no secret in the answer');

  -- One of a trace, which has no issue.
  perform test.act_as('postgres');
  with r as (
    insert into public.crashlytics_trace_alerts (kind, name, percentile, threshold_ms) values ('app_start', 'cold_start', 90, 3000)
    returning id
  )
  insert into public.crashlytics_alerts (trace_alert_id, target_id, event, status) select id, v_id, 'trace', 'no_sender' from r;
  perform test.as_admin();
  perform test.expect((public.crashlytics_dash_alert_targets() #> '{alerts,0}') - 'id' - 'created_at',
                      '{"issue_id": null, "title": "app_start cold_start p90", "target": "e-mail", "event": "trace",
                        "status": "no_sender", "status_code": null, "error_msg": null}'::jsonb, 'the alert of a trace');

  -- Held back in two hours, then sent: tried again, unlike the new issue above.
  perform test.act_as('postgres');
  insert into public.crashlytics_alerts (trace_alert_id, target_id, event, status, created_at)
  select id, v_id, 'trace', 'capped', now() - h * interval '1 hour' from public.crashlytics_trace_alerts, generate_series(1, 2) h;
  perform test.as_admin();
  perform test.expect(public.crashlytics_dash_alert_targets() ->> 'capped', '2', 'the new issue, and the trace once');
  perform test.act_as('postgres');
  insert into public.crashlytics_alerts (trace_alert_id, target_id, event, status)
  select id, v_id, 'trace', 'sent' from public.crashlytics_trace_alerts;
  perform test.as_admin();
  perform test.expect(public.crashlytics_dash_alert_targets() ->> 'capped', '1', 'the trace was sent later');

  -- pg_cron without the job, with one of another name, and with that one paused.
  perform test.act_as('postgres');
  create schema cron;
  create table cron.job (command text, active boolean);
  insert into cron.job values ('select public.crashlytics_prune()', true);
  perform test.as_admin();
  perform test.expect(public.crashlytics_dash_alert_targets() ->> 'threshold_job', 'false', 'pg_cron without the job');
  perform test.act_as('postgres');
  insert into cron.job values ('select public.crashlytics_threshold_alerts();', true);
  perform test.as_admin();
  perform test.expect(public.crashlytics_dash_alert_targets() ->> 'threshold_job', 'true', 'the job');
  perform test.act_as('postgres');
  update cron.job set active = false where command like '%threshold%';
  perform test.as_admin();
  perform test.expect(public.crashlytics_dash_alert_targets() ->> 'threshold_job', 'false', 'the job, paused');
  perform test.act_as('postgres');
  drop schema cron cascade;
  perform test.as_admin();

  perform public.crashlytics_dash_delete_alert_target(v_id);
  v := public.crashlytics_dash_alert_targets();
  perform test.expect(row(v -> 'targets', v -> 'alerts')::text, row('[]'::jsonb, '[]'::jsonb)::text, 'deleted, with its alerts');

  -- The rest of this file counts only the fixture.
  perform test.act_as('postgres');
  delete from public.crashlytics_trace_alerts;
  delete from public.crashlytics_crashes where install_id = md5('alerts')::uuid;
  delete from public.crashlytics_issues where fingerprint in (repeat('8', 64), repeat('9', 64));
  delete from public.crashlytics_installs where install_id = md5('alerts')::uuid;
  update public.crashlytics_settings set max_alerts_per_hour = 30;
end
$$;

-- =============================================================================
-- Analytics
-- =============================================================================

\echo '== events: per day, per name, paged; an event: per day and its parameters'
do $$
declare
  v_from timestamptz := '2026-03-01T00:00:00Z';
  v_to timestamptz := '2026-03-04T00:00:00Z';
begin
  perform test.as_admin();
  -- In R: purchase by A (D1, D2), B (D1), C (D2); screen_view by A (D3), B
  -- (D3), C (D2). E's and F's are in February.
  perform test.expect(public.crashlytics_dash_events(v_from, v_to), '{"events": 7, "users": 3,
    "daily": [{"day": "2026-03-01", "events": 2, "users": 2}, {"day": "2026-03-02", "events": 3, "users": 2},
              {"day": "2026-03-03", "events": 2, "users": 2}],
    "total": 2, "names": [{"name": "purchase", "events": 4, "users": 3, "key_event": false},
                         {"name": "screen_view", "events": 3, "users": 3, "key_event": false}]}'::jsonb,
                      'events in R');
  perform test.expect(public.crashlytics_dash_events(v_from, v_to, p_limit => 1, p_offset => 1) - 'daily' - 'events' - 'users',
                      '{"total": 2, "names": [{"name": "screen_view", "events": 3, "users": 3, "key_event": false}]}'::jsonb, 'the second page');
  perform test.expect(public.crashlytics_dash_events(v_from, v_to, 'android'), '{"events": 5, "users": 2,
    "daily": [{"day": "2026-03-01", "events": 2, "users": 2}, {"day": "2026-03-02", "events": 1, "users": 1},
              {"day": "2026-03-03", "events": 2, "users": 2}],
    "total": 2, "names": [{"name": "purchase", "events": 3, "users": 2, "key_event": false},
                         {"name": "screen_view", "events": 2, "users": 2, "key_event": false}]}'::jsonb,
                      'events in R on android');

  -- purchase in R: {10 BRL} A, {20 BRL} A, {10 USD} B, {30 BRL first} C.
  -- Parameters by how many events have them, then by name; values the same.
  perform test.expect(public.crashlytics_dash_event('purchase', v_from, v_to), '{"name": "purchase", "events": 4, "users": 3,
    "daily": [{"day": "2026-03-01", "events": 2, "users": 2}, {"day": "2026-03-02", "events": 2, "users": 2},
              {"day": "2026-03-03", "events": 0, "users": 0}],
    "params": [{"key": "currency", "events": 4, "values": [{"value": "BRL", "events": 3}, {"value": "USD", "events": 1}]},
               {"key": "value", "events": 4, "values": [{"value": 10, "events": 2}, {"value": 20, "events": 1},
                                                        {"value": 30, "events": 1}]},
               {"key": "first", "events": 1, "values": [{"value": true, "events": 1}]}]}'::jsonb,
                      'purchase in R');
  perform test.expect(public.crashlytics_dash_event('purchase', v_from, v_to, 'ios', '1.5.0') -> 'params',
                      '[{"key": "currency", "events": 1, "values": [{"value": "BRL", "events": 1}]},
                        {"key": "first", "events": 1, "values": [{"value": true, "events": 1}]},
                        {"key": "value", "events": 1, "values": [{"value": 30, "events": 1}]}]'::jsonb,
                      'purchase in R on iOS');
  perform test.expect(public.crashlytics_dash_event('refund', v_from, v_from + interval '1 day'),
                      '{"name": "refund", "events": 0, "users": 0, "daily": [{"day": "2026-03-01", "events": 0, "users": 0}],
                        "params": []}'::jsonb, 'an event never sent');
  perform test.act_as('postgres');
end
$$;

\echo '== key events: only an admin marks one, once; the list marks and filters them, the overview has their conversion rate'
do $$
declare
  v_from timestamptz := '2026-03-01T00:00:00Z';
  v_to timestamptz := '2026-03-04T00:00:00Z';
begin
  perform test.act_as('authenticated', md5('bob')::uuid);
  perform test.expect_error('select public.crashlytics_dash_set_key_event(''purchase'', true)', '42501');
  perform test.act_as('postgres');
  perform test.expect((select key_events from public.crashlytics_settings), '{}'::text[], 'no key event yet');

  perform test.as_admin();
  perform public.crashlytics_dash_set_key_event('purchase', true);
  perform public.crashlytics_dash_set_key_event('purchase', true);
  perform test.expect(public.crashlytics_dash_set_key_event('refund', true), '{"key_events": ["purchase", "refund"]}'::jsonb,
                      'marked, once each');
  perform test.expect_error('select public.crashlytics_dash_set_key_event(null, true)', '22023');
  perform test.expect_error('select public.crashlytics_dash_set_key_event(''refund'', null)', '22023');
  perform test.expect_error('select public.crashlytics_dash_set_key_event(''not a name'', true)', '22023');

  perform test.expect(public.crashlytics_dash_events(v_from, v_to) -> 'names',
                      '[{"name": "purchase", "events": 4, "users": 3, "key_event": true},
                        {"name": "screen_view", "events": 3, "users": 3, "key_event": false}]'::jsonb, 'the list marks them');
  perform test.expect(public.crashlytics_dash_events(v_from, v_to, p_key_only => true) - 'daily',
                      '{"events": 7, "users": 3, "total": 2,
                        "names": [{"name": "purchase", "events": 4, "users": 3, "key_event": true},
                                  {"name": "refund", "events": 0, "users": 0, "key_event": true}]}'::jsonb,
                      'only them, also with no event in R');

  -- purchase in R: A, B and C, the three active users.
  perform test.expect(public.crashlytics_dash_overview(v_from, v_to) -> 'key_events',
                      '[{"name": "purchase", "events": 4, "users": 3, "rate": 1},
                        {"name": "refund", "events": 0, "users": 0, "rate": 0}]'::jsonb, 'conversion in R');
  perform test.expect(public.crashlytics_dash_overview(v_from, v_to, 'android') -> 'key_events' -> 0,
                      '{"name": "purchase", "events": 3, "users": 2, "rate": 1}'::jsonb, 'conversion on android');
  -- From 02-01: A, B, C and D (s7) active, E's and F's purchases too, but
  -- neither had a session: 3 of 4, not 5 of 4.
  perform test.expect(public.crashlytics_dash_overview('2026-02-01T00:00:00Z', v_to) -> 'key_events' -> 0,
                      '{"name": "purchase", "events": 6, "users": 5, "rate": 0.75}'::jsonb, 'conversion of active users only');
  -- 02-02: F's purchase, and nobody active.
  perform test.expect(public.crashlytics_dash_overview('2026-02-02T00:00:00Z', '2026-02-03T00:00:00Z') -> 'key_events' -> 0,
                      '{"name": "purchase", "events": 1, "users": 1, "rate": null}'::jsonb, 'no rate without active users');

  perform public.crashlytics_dash_set_key_event('refund', false);
  perform test.expect(public.crashlytics_dash_set_key_event('purchase', false), '{"key_events": []}'::jsonb, 'unmarked');
  perform test.act_as('postgres');
end
$$;

\echo '== user properties of the installs active in the range'
do $$
declare
  v_from timestamptz := '2026-03-01T00:00:00Z';
  v_to timestamptz := '2026-03-04T00:00:00Z';
begin
  perform test.as_admin();
  -- Active in R: A (plan pro, level 3), B (free), C (pro).
  perform test.expect(public.crashlytics_dash_user_properties(v_from, v_to), '{"users": 3, "properties": [
    {"name": "plan", "users": 3, "values": [{"value": "pro", "users": 2}, {"value": "free", "users": 1}]},
    {"name": "level", "users": 1, "values": [{"value": "3", "users": 1}]}]}'::jsonb, 'in R');
  perform test.expect(public.crashlytics_dash_user_properties(v_from, v_to, 'android'), '{"users": 2, "properties": [
    {"name": "plan", "users": 2, "values": [{"value": "free", "users": 1}, {"value": "pro", "users": 1}]},
    {"name": "level", "users": 1, "values": [{"value": "3", "users": 1}]}]}'::jsonb, 'in R on android');
  -- February: D (a session, pro); E and F have only events, so are not active.
  perform test.expect(public.crashlytics_dash_user_properties('2026-02-01T00:00:00Z', v_from), '{"users": 1, "properties": [
    {"name": "plan", "users": 1, "values": [{"value": "pro", "users": 1}]}]}'::jsonb,
                      'in February');
  perform test.expect(public.crashlytics_dash_user_properties(v_from, v_to, 'web'), '{"users": 0, "properties": []}'::jsonb,
                      'none');
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Performance
-- =============================================================================

\echo '== performance: per trace, percentiles, errors and frames; a trace: per day, version, attribute and metric'
do $$
declare
  v_from timestamptz := '2026-03-01T00:00:00Z';
  v_to timestamptz := '2026-03-04T00:00:00Z';
  v_http text := 'GET api.example.com/items/*';
begin
  perform test.as_admin();
  -- percentile_cont(f) of n sorted values is at position f * (n - 1),
  -- interpolated between its neighbours.
  -- http [100, 200, 300, 400, 500]: p50 at 2: 300; p90 at 3.6: 400 + 0.6 * 100
  --   = 460; p95 at 3.8: 480. Errors: "404" and "0" (no response).
  -- custom [50, 70, 90, 110]: p50 at 1.5: 80; p90 at 2.7: 90 + 0.7 * 20 = 104;
  --   p95 at 2.85: 107.
  -- screen [1000, 3000]: p50 2000, p90 2800, p95 2900; frames 60 + 180,
  --   3 + 9, 0 + 1.
  -- Most traces first; F's http trace is in February.
  perform test.expect(public.crashlytics_dash_performance(v_from, v_to), jsonb_build_object('total', 4, 'traces', jsonb_build_array(
    jsonb_build_object('kind', 'http', 'name', v_http, 'count', 5, 'p50', 300, 'p90', 460, 'p95', 480, 'errors', 2,
                       'frames_total', null, 'frames_slow', null, 'frames_frozen', null),
    '{"kind": "custom", "name": "checkout", "count": 4, "p50": 80, "p90": 104, "p95": 107, "errors": null,
      "frames_total": null, "frames_slow": null, "frames_frozen": null}'::jsonb,
    '{"kind": "screen", "name": "/cart", "count": 2, "p50": 2000, "p90": 2800, "p95": 2900, "errors": null,
      "frames_total": 240, "frames_slow": 12, "frames_frozen": 1}'::jsonb,
    '{"kind": "app_start", "name": "cold_start", "count": 1, "p50": 800, "p90": 800, "p95": 800, "errors": null,
      "frames_total": null, "frames_slow": null, "frames_frozen": null}'::jsonb)), 'performance in R');
  -- Android: http [100, 200, 300, 500]: p50 at 1.5: 250; p90 at 2.7: 300 +
  -- 0.7 * 200 = 440; p95 at 2.85: 470; one error ("404"). A tie in count
  -- sorts by kind.
  perform test.expect((select string_agg(format('%s:%s:%s/%s/%s:%s', t ->> 'kind', t ->> 'count', t ->> 'p50', t ->> 'p90',
                                                t ->> 'p95', coalesce(t ->> 'errors', '-')), ' ')
                         from jsonb_array_elements(public.crashlytics_dash_performance(v_from, v_to, 'android') -> 'traces') t),
                      'custom:4:80.000/104.000/107.000:- http:4:250.000/440.000/470.000:1 '
                      || 'app_start:1:800.000/800.000/800.000:- screen:1:1000.000/1000.000/1000.000:-',
                      'performance in R on android');
  perform test.expect((select string_agg(t ->> 'kind', ' ')
                         from jsonb_array_elements(public.crashlytics_dash_performance(v_from, v_to, p_limit => 2, p_offset => 1)
                                                     -> 'traces') t),
                      'custom screen', 'the second page of two');
  perform test.expect(public.crashlytics_dash_performance(v_from, v_to, p_kind => 'http') -> 'total', '1'::jsonb, 'http only');

  -- D1 [100, 300]: 200, 280, 290. D2 [200, 400]: 300, 380, 390. D3 [500].
  -- 1.4.0 [100, 200, 300, 500] as on android; 1.5.0 [400].
  -- response_bytes [1000, 2000, 3000, 5000] (the "0" one has none): sum
  -- 11000; p50 at 1.5: 2500; p90 at 2.7: 3000 + 0.7 * 2000 = 4400; p95 at
  -- 2.85: 4700.
  perform test.expect(public.crashlytics_dash_trace('http', v_http, v_from, v_to),
                      jsonb_build_object('kind', 'http', 'name', v_http) || '{"count": 5, "p50": 300, "p90": 460, "p95": 480,
    "daily": [{"day": "2026-03-01", "count": 2, "p50": 200, "p90": 280, "p95": 290},
              {"day": "2026-03-02", "count": 2, "p50": 300, "p90": 380, "p95": 390},
              {"day": "2026-03-03", "count": 1, "p50": 500, "p90": 500, "p95": 500}],
    "versions": [{"value": "1.4.0", "count": 4, "p50": 250, "p90": 440, "p95": 470},
                 {"value": "1.5.0", "count": 1, "p50": 400, "p90": 400, "p95": 400}],
    "attributes": [{"key": "host", "count": 5, "values": [{"value": "api.example.com", "count": 5}]},
                   {"key": "method", "count": 5, "values": [{"value": "GET", "count": 5}]},
                   {"key": "status", "count": 5, "values": [{"value": "200", "count": 3}, {"value": "0", "count": 1},
                                                            {"value": "404", "count": 1}]},
                   {"key": "error", "count": 1, "values": [{"value": "SocketException", "count": 1}]}],
    "metrics": [{"key": "response_bytes", "count": 4, "sum": 11000, "p50": 2500, "p90": 4400, "p95": 4700}]}'::jsonb,
                      'the http trace in R');
  perform test.expect(public.crashlytics_dash_trace('screen', '/cart', v_from, v_to) -> 'metrics',
                      '[{"key": "frames_frozen", "count": 2, "sum": 1, "p50": 0.5, "p90": 0.9, "p95": 0.95},
                        {"key": "frames_slow", "count": 2, "sum": 12, "p50": 6, "p90": 8.4, "p95": 8.7},
                        {"key": "frames_total", "count": 2, "sum": 240, "p50": 120, "p90": 168, "p95": 174}]'::jsonb,
                      'the screen trace''s metrics');
  perform test.expect(public.crashlytics_dash_trace('http', 'GET nowhere', v_from, v_from + interval '1 day'),
                      '{"kind": "http", "name": "GET nowhere", "count": 0, "p50": null, "p90": null, "p95": null,
                        "daily": [{"day": "2026-03-01", "count": 0, "p50": null, "p90": null, "p95": null}],
                        "versions": [], "attributes": [], "metrics": []}'::jsonb, 'a trace never sent');
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Views
-- =============================================================================

\echo '== the views give the numbers the functions give for one day with the same filters'
do $$
declare
  v_rows jsonb;
  v_row jsonb;
  v_day timestamptz;
  v jsonb;
begin
  -- Rows by hand. Sessions per day, platform and version: 02-10 (s7), 03-01
  -- (s1, s4), 03-02 android (s2), 03-02 ios (s6), 03-03 (s3, s5), 03-04 (s8).
  v_rows := (select jsonb_agg(to_jsonb(w) order by w.day, w.platform) from public.crashlytics_crash_free_daily w);
  perform test.expect((select string_agg(format('%s %s %s:%s/%s %s/%s %s', r ->> 'day', r ->> 'platform', r ->> 'users',
                                                r ->> 'crash_free_users', r ->> 'crash_free_users_rate', r ->> 'sessions',
                                                r ->> 'crash_free_sessions', r ->> 'crash_free_sessions_rate'), ', ')
                         from jsonb_array_elements(v_rows) r),
                      '2026-02-10 android 1:1/1.000000 1/1 1.000000, 2026-03-01 android 2:1/0.500000 2/1 0.500000, '
                      || '2026-03-02 android 1:1/1.000000 1/1 1.000000, 2026-03-02 ios 1:1/1.000000 1/1 1.000000, '
                      || '2026-03-03 android 2:1/0.500000 2/1 0.500000, 2026-03-04 android 1:0/0.000000 1/0 0.000000',
                      'crash_free_daily');
  perform test.as_admin();
  for v_row in select * from jsonb_array_elements(v_rows) loop
    v_day := (v_row ->> 'day')::date::timestamp at time zone 'UTC';
    v := public.crashlytics_dash_overview(v_day, v_day + interval '1 day', v_row ->> 'platform', v_row ->> 'app_version');
    perform test.expect(jsonb_build_object('users', v -> 'crash_free_users', 'sessions', v -> 'crash_free_sessions'),
                        jsonb_build_object('users', jsonb_build_object('total', v_row -> 'users', 'crash_free', v_row -> 'crash_free_users',
                                                                       'rate', v_row -> 'crash_free_users_rate'),
                                           'sessions', jsonb_build_object('total', v_row -> 'sessions',
                                                                          'crash_free', v_row -> 'crash_free_sessions',
                                                                          'rate', v_row -> 'crash_free_sessions_rate')),
                        format('crash_free_daily %s', v_row));
  end loop;
  perform test.act_as('postgres');

  -- Installs with a session that started that day: 02-10 (D), 03-01 (A, B),
  -- 03-02 android (A), 03-02 ios (C), 03-03 (A, B), 03-04 (E).
  v_rows := (select jsonb_agg(to_jsonb(w) order by w.day, w.platform) from public.crashlytics_dau w);
  perform test.expect((select string_agg(format('%s %s %s', r ->> 'day', r ->> 'platform', r ->> 'active_users'), ', ')
                         from jsonb_array_elements(v_rows) r),
                      '2026-02-10 android 1, 2026-03-01 android 2, 2026-03-02 android 1, 2026-03-02 ios 1, '
                      || '2026-03-03 android 2, 2026-03-04 android 1', 'dau');
  perform test.as_admin();
  for v_row in select * from jsonb_array_elements(v_rows) loop
    v_day := (v_row ->> 'day')::date::timestamp at time zone 'UTC';
    v := public.crashlytics_dash_overview(v_day, v_day + interval '1 day', v_row ->> 'platform', v_row ->> 'app_version');
    perform test.expect(jsonb_build_array(v -> 'dau', v -> 'daily' -> 0 -> 'active_users'),
                        jsonb_build_array(v_row -> 'active_users', v_row -> 'active_users'), format('dau %s', v_row));
  end loop;
  perform test.act_as('postgres');

  v_rows := (select jsonb_agg(to_jsonb(w) order by w.day, w.name, w.platform) from public.crashlytics_event_counts_daily w);
  perform test.expect((select string_agg(format('%s %s %s %s/%s', r ->> 'day', r ->> 'name', r ->> 'platform', r ->> 'events',
                                                r ->> 'users'), ', ')
                         from jsonb_array_elements(v_rows) r),
                      '2026-02-01 purchase android 1/1, 2026-02-02 purchase android 1/1, 2026-03-01 purchase android 2/2, '
                      || '2026-03-02 purchase android 1/1, 2026-03-02 purchase ios 1/1, 2026-03-02 screen_view ios 1/1, '
                      || '2026-03-03 screen_view android 2/2', 'event_counts_daily');
  perform test.as_admin();
  for v_row in select * from jsonb_array_elements(v_rows) loop
    v_day := (v_row ->> 'day')::date::timestamp at time zone 'UTC';
    v := public.crashlytics_dash_event(v_row ->> 'name', v_day, v_day + interval '1 day', v_row ->> 'platform', v_row ->> 'app_version');
    perform test.expect(jsonb_build_array(v -> 'events', v -> 'users'), jsonb_build_array(v_row -> 'events', v_row -> 'users'),
                        format('event_counts_daily %s', v_row));
  end loop;
  perform test.act_as('postgres');

  v_rows := (select jsonb_agg(to_jsonb(w) order by w.day, w.kind, w.platform) from public.crashlytics_trace_percentiles_daily w);
  perform test.expect((select string_agg(format('%s %s %s %s %s/%s/%s', r ->> 'day', r ->> 'kind', r ->> 'platform',
                                                r ->> 'count', r ->> 'p50', r ->> 'p90', r ->> 'p95'), ', ')
                         from jsonb_array_elements(v_rows) r),
                      '2026-02-20 http android 1 10000.000/10000.000/10000.000, '
                      || '2026-03-01 app_start android 1 800.000/800.000/800.000, '
                      || '2026-03-01 http android 2 200.000/280.000/290.000, '
                      || '2026-03-01 screen android 1 1000.000/1000.000/1000.000, '
                      || '2026-03-02 http android 1 200.000/200.000/200.000, 2026-03-02 http ios 1 400.000/400.000/400.000, '
                      || '2026-03-02 screen ios 1 3000.000/3000.000/3000.000, '
                      || '2026-03-03 custom android 4 80.000/104.000/107.000, 2026-03-03 http android 1 500.000/500.000/500.000',
                      'trace_percentiles_daily');
  perform test.as_admin();
  for v_row in select * from jsonb_array_elements(v_rows) loop
    v_day := (v_row ->> 'day')::date::timestamp at time zone 'UTC';
    v := public.crashlytics_dash_trace(v_row ->> 'kind', v_row ->> 'name', v_day, v_day + interval '1 day', v_row ->> 'platform',
                                       v_row ->> 'app_version');
    perform test.expect(jsonb_build_object('count', v -> 'count', 'p50', v -> 'p50', 'p90', v -> 'p90', 'p95', v -> 'p95'),
                        jsonb_build_object('count', v_row -> 'count', 'p50', v_row -> 'p50', 'p90', v_row -> 'p90', 'p95', v_row -> 'p95'),
                        format('trace_percentiles_daily %s', v_row));
  end loop;
  perform test.act_as('postgres');

  -- Every issue: 2 (4 crashes, C), 1 (3, A and B), 3 (2, D and B), 4 (1, E).
  v_rows := (select jsonb_agg(to_jsonb(w)) from public.crashlytics_top_issues w);
  perform test.expect((select string_agg(format('%s:%s/%s', right(r ->> 'title', 1), r ->> 'crashes', r ->> 'users'), ' ')
                         from jsonb_array_elements(v_rows) r),
                      '2:4/1 1:3/2 3:2/2 4:1/1', 'top_issues');
  perform test.as_admin();
  perform test.expect((select jsonb_agg(i - 'fingerprint' - 'crash_count' - 'closed_at' - 'notes')
                         from jsonb_array_elements(public.crashlytics_dash_issues('2026-01-01T00:00:00Z', '2026-04-01T00:00:00Z')
                                                     -> 'issues') i),
                      v_rows, 'top_issues and the issues of a range that holds them all');
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Caps
-- =============================================================================

\echo '== at most 200 rows a page, 10 values a parameter'
do $$
declare
  v_from timestamptz := '2026-06-01T00:00:00Z';
  v jsonb;
begin
  -- 201 names once each, and level_up 12 times: level 1 twice, 2 to 11 once.
  perform test.dash_ingest('G', 'android', '1.4.0', 'Pixel 6', '13 (API 33)',
    (select jsonb_agg(test.dash_event(null, '2026-06-01T10:00:00Z', 'n' || lpad(n::text, 3, '0'), '{}')) from generate_series(1, 201) n)
    || (select jsonb_agg(test.dash_event(null, '2026-06-01T10:00:00Z', 'level_up', jsonb_build_object('level', greatest(n - 1, 1))))
          from generate_series(1, 12) n));
  perform test.as_admin();
  v := public.crashlytics_dash_events(v_from, v_from + interval '1 day', p_limit => 1000);
  perform test.expect(row(v ->> 'total', jsonb_array_length(v -> 'names'), v -> 'names' -> 0 ->> 'name',
                          v -> 'names' -> 199 ->> 'name')::text,
                      '(202,200,level_up,n199)', 'a page of 1000 is one of 200');
  v := public.crashlytics_dash_event('level_up', v_from, v_from + interval '1 day') -> 'params' -> 0;
  perform test.expect(row(v ->> 'events', jsonb_array_length(v -> 'values'), v -> 'values' -> 0, v -> 'values' -> 9)::text,
                      row(12, 10, '{"value": 1, "events": 2}'::jsonb, '{"value": 10, "events": 1}'::jsonb)::text,
                      'the 10 most frequent values');
  perform test.act_as('postgres');
end
$$;

\echo '== metric sums are numeric: two metrics of 1e308 add up without overflowing'
do $$
declare
  v_from timestamptz := '2026-07-01T00:00:00Z';
  v jsonb;
begin
  perform test.dash_ingest('H', 'android', '1.4.0', 'Pixel 6', '13 (API 33)', jsonb_build_array(
    test.dash_trace('2026-07-01T10:00:00Z', 'screen', '/big', 10,
                    '{"frames_total": 1e308, "frames_slow": 1e308, "frames_frozen": 1e308, "bytes": 1e308}'),
    test.dash_trace('2026-07-01T11:00:00Z', 'screen', '/big', 20,
                    '{"frames_total": 1e308, "frames_slow": 1e308, "frames_frozen": 1e308, "bytes": 1e308}')));
  perform test.as_admin();
  v := public.crashlytics_dash_performance(v_from, v_from + interval '1 day') -> 'traces' -> 0;
  perform test.expect(jsonb_build_array(v -> 'frames_total', v -> 'frames_slow', v -> 'frames_frozen'),
                      jsonb_build_array(2e308, 2e308, 2e308), 'the sums of the screen metrics');
  v := public.crashlytics_dash_trace('screen', '/big', v_from, v_from + interval '1 day') -> 'metrics';
  perform test.expect((select jsonb_agg(jsonb_build_array(m ->> 'key', m -> 'sum', m -> 'p50') order by m ->> 'key')
                         from jsonb_array_elements(v) m),
                      jsonb_build_array(jsonb_build_array('bytes', 2e308, 1e308),
                                        jsonb_build_array('frames_frozen', 2e308, 1e308),
                                        jsonb_build_array('frames_slow', 2e308, 1e308),
                                        jsonb_build_array('frames_total', 2e308, 1e308)),
                      'the sums and medians of the metrics');
  perform test.act_as('postgres');
end
$$;

\echo 'All dashboard SQL tests passed.'
