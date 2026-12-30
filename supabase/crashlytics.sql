-- supabase_crashlytics: the database side.
--
-- Run this whole file in the SQL editor or as a migration. It is re-runnable:
-- running it again changes nothing that is already right. It runs in one
-- transaction: a failure leaves nothing half-installed, and no one can use
-- the new tables before they are locked down.
--
-- Apps never touch the tables. The Dart package sends what it recorded as one
-- call per batch:
--   select crashlytics_ingest('{"v": 1, "install_id": "<uuid>", "app": {...}, "device": {...}, "items": [...]}');
--   -- {"accepted": 498, "duplicates": 0, "rejected": [{"index": 3, "reason": "event name"}], "retry_after_s": null}
-- It checks every item on its own and stores the good ones once: a batch sent
-- again after a lost response counts as duplicates and stores nothing twice.
-- Crashes are grouped into issues by fingerprint. A batch that is not one at
-- all is refused with SQLSTATE 22023 ('crashlytics: <reason>'), which the app
-- drops instead of sending again. An install may call it max_calls_per_minute
-- times a minute; past that it stores nothing and retry_after_s says when to
-- try again. docs/contract.md in the package has the shape of every item.
--
-- Who sees the data:
--   - Server code with the service role key reads every table.
--   - The dashboard reads through the crashlytics_dash_* functions, for the
--     signed-in users you make admins:
--       insert into crashlytics_admins (user_id) values ('<auth.users id>');
--   - Nobody else: anon and authenticated have no privilege on any table, and
--     the user_id an app sets is never trusted for anything.
--
-- Countries: each install has the country of its latest call, from
-- crashlytics_geoip if you load a country database into it (docs/database.md
-- has a recipe), else from its locale. The IP is never stored.
--
-- Settings, one row:
--   update crashlytics_settings set retention_days = 30, max_calls_per_minute = 120;
-- With github_repo ('owner/name'), an issue's page opens a GitHub issue
-- prefilled from it in that repository:
--   update crashlytics_settings set github_repo = 'acme/shop';
-- source_url_template, which links stack frames to your repository, is set on
-- the dashboard's Settings page, and key_events, the events that count as a
-- conversion, on its Analytics page.
--
-- Alerts: a new issue and a closed one that regresses are sent to every row of
-- crashlytics_alert_targets, a Slack or Discord webhook or any HTTPS endpoint,
-- through pg_net (enable it under Database > Extensions). Add one here, or on
-- the dashboard's Settings page:
--   insert into crashlytics_alert_targets (name, kind, url)
--   values ('mobile team', 'slack', 'https://hooks.slack.com/services/...');
-- With dashboard_url, each alert links to its issue:
--   update crashlytics_settings set dashboard_url = 'https://<your dashboard>/';
-- crashlytics_alerts logs each one. An issue is sent to a target once an hour
-- at most, and all alerts together max_alerts_per_hour times (default 30).
-- crashlytics_threshold_alerts() alerts, once an hour at most for each, when
-- an issue crashes velocity_percent of a version's sessions of the last hour
-- (default 1), once there are velocity_min_sessions (default 100), and when a
-- trace is slower than a rule of yours:
--   insert into crashlytics_trace_alerts (kind, name, percentile, threshold_ms)
--   values ('app_start', 'cold_start', 90, 3000);
-- Where pg_cron exists this script schedules it every 5 minutes as the job
-- 'crashlytics_alerts'; elsewhere call it yourself.
--
-- Live view: with live_enabled, each call of crashlytics_ingest is also sent to
-- the dashboard's Live page, through Supabase Realtime. Every message counts
-- against your plan's Realtime quota, so turn it off when you are done testing:
--   update crashlytics_settings set live_enabled = true;
--
-- Symbolication: `dart run supabase_crashlytics:symbolize`, with the service
-- role key, reads crashlytics_unsymbolicated() and hands each readable trace
-- to crashlytics_symbolicate(), which moves the crash to the issue of its new
-- fingerprint.
--
-- Retention: crashlytics_prune() deletes the installs not seen for
-- retention_days (default 90), the events, traces, sessions and crashes older
-- than that, then the issues left with no crash, and the older alerts. Where
-- pg_cron exists this script schedules it daily as the job
-- 'crashlytics_prune'; elsewhere call it yourself.

begin;

-- =============================================================================
-- Tables
-- =============================================================================

-- One row.
create table if not exists public.crashlytics_settings (
  id                   boolean primary key default true check (id),
  -- How many days crashlytics_prune keeps.
  retention_days       integer not null default 90 check (retention_days >= 1),
  -- Calls of crashlytics_ingest per install and minute.
  max_calls_per_minute integer not null default 60 check (max_calls_per_minute >= 1)
);
insert into public.crashlytics_settings default values on conflict do nothing;

create table if not exists public.crashlytics_installs (
  install_id             uuid primary key,
  first_seen_at          timestamptz not null default now(),
  last_seen_at           timestamptz not null default now(),
  -- What the app set, as of its latest item: a label, never an identity.
  user_id                text,
  -- The Supabase user of the latest call made signed in.
  auth_user_id           uuid,
  platform               text,
  os_version             text,
  model                  text,
  manufacturer           text,
  locale                 text,
  app_version            text,
  app_build              text,
  -- User properties, {"plan": "pro"}: at most 25.
  properties             jsonb not null default '{}',
  -- The rate limit: calls since the window started. A window is a minute.
  rate_window_started_at timestamptz,
  rate_window_calls      integer not null default 0
);
-- As crashlytics_country found it for the latest call; null when unknown. No
-- check: a value it refused would lose the batch.
alter table public.crashlytics_installs add column if not exists country text;
create index if not exists crashlytics_installs_last_seen_at_idx on public.crashlytics_installs (last_seen_at);

-- No foreign key to sessions on the tables below: a session can arrive after
-- its events, or never (the app drops sessions before crashes when its queue
-- is full).
create table if not exists public.crashlytics_sessions (
  id           uuid primary key,
  install_id   uuid not null,
  started_at   timestamptz not null,
  -- Only moves forward.
  last_seen_at timestamptz not null,
  app_version  text,
  app_build    text,
  platform     text,
  user_id      text,
  -- A fatal crash of this session arrived, before or after this row.
  crashed      boolean not null default false,
  received_at  timestamptz not null default now()
);
-- Not last_seen_at: an index on it would make every session update non-HOT.
create index if not exists crashlytics_sessions_started_at_idx on public.crashlytics_sessions (started_at);

create table if not exists public.crashlytics_events (
  id          uuid primary key,
  install_id  uuid not null,
  session_id  uuid,
  name        text not null,
  params      jsonb not null default '{}',
  user_id     text,
  app_version text,
  platform    text,
  -- The app's clock, never more than 24 hours ahead of the server's.
  occurred_at timestamptz not null,
  received_at timestamptz not null default now()
);
create index if not exists crashlytics_events_name_occurred_at_idx on public.crashlytics_events (name, occurred_at);
create index if not exists crashlytics_events_occurred_at_idx on public.crashlytics_events (occurred_at);

create table if not exists public.crashlytics_issues (
  id            bigint generated always as identity primary key,
  fingerprint   text not null unique,
  -- From the issue's first crash.
  title         text not null,
  subtitle      text,
  kind          text not null,
  -- Any of its crashes was fatal.
  fatal         boolean not null default false,
  -- A closed issue that gets a new crash becomes regressed; muted stays muted.
  status        text not null default 'open' check (status in ('open', 'closed', 'regressed', 'muted')),
  first_seen_at timestamptz not null,
  last_seen_at  timestamptz not null,
  first_version text,
  last_version  text,
  -- Always the number of its rows in crashlytics_crashes: an issue that has
  -- none is deleted.
  crash_count   bigint not null default 0,
  closed_at     timestamptz,
  notes         text
);

create table if not exists public.crashlytics_crashes (
  id                       uuid primary key,
  issue_id                 bigint not null references public.crashlytics_issues (id) on delete cascade,
  install_id               uuid not null,
  session_id               uuid,
  user_id                  text,
  fatal                    boolean not null,
  kind                     text not null,
  -- Replaced by crashlytics_symbolicate when it is given one.
  exception_type           text not null,
  message                  text,
  reason                   text,
  -- As sent, also after symbolication.
  stack_trace              text,
  -- These four are replaced by crashlytics_symbolicate.
  frames                   jsonb not null default '[]',
  fingerprint              text not null,
  title                    text not null,
  subtitle                 text,
  obfuscated               boolean not null default false,
  build_id                 text,
  keys                     jsonb not null default '{}',
  logs                     jsonb not null default '[]',
  symbolicated_stack_trace text,
  app_version              text,
  app_build                text,
  platform                 text,
  os_version               text,
  model                    text,
  occurred_at              timestamptz not null,
  received_at              timestamptz not null default now()
);
-- Columns added after the first version go here, not in create table, so
-- that running this file again upgrades a table an earlier version made.

-- The app package the client fingerprinted the crash with (its in-app
-- frames), for the symbolize command to fingerprint it again the same way.
alter table public.crashlytics_crashes
  add column if not exists app_package text check (char_length(app_package) <= 256);

-- The repository the dashboard opens a prefilled GitHub issue in, 'owner/name'
-- by GitHub's rules for both; null hides the button.
alter table public.crashlytics_settings
  add column if not exists github_repo text
    check (github_repo ~ '^[A-Za-z0-9-]{1,39}/[A-Za-z0-9_.-]{1,100}$' and split_part(github_repo, '/', 2) not in ('.', '..'));

-- The commit the app was built from (CrashlyticsOptions.sourceRevision).
alter table public.crashlytics_crashes
  add column if not exists app_revision text check (char_length(app_revision) <= 64);

-- Where the dashboard links a stack frame to, such as
-- https://github.com/acme/shop/blob/v{version}/lib/{path}#L{line}. The host
-- holds no placeholder: crashes fill them, and must not choose the site.
alter table public.crashlytics_settings
  add column if not exists source_url_template text
    check (source_url_template ~ '^https://[^/?#{}[:space:]]+/' and char_length(source_url_template) <= 2048);

-- How long the app was in the foreground in the session. Only moves forward;
-- 0 from app versions that do not send it.
alter table public.crashlytics_sessions
  add column if not exists engagement_ms bigint not null default 0;

-- The events that count as a conversion.
alter table public.crashlytics_settings
  add column if not exists key_events text[] not null default '{}';

-- Where the dashboard is, for the link of an alert: ?issue=<id> or
-- ?page=performance goes after it.
alter table public.crashlytics_settings
  add column if not exists dashboard_url text
    check (dashboard_url ~ '^https?://[^?#[:space:]]+$' and char_length(dashboard_url) <= 2048);
-- Alerts sent per hour, to all targets together: anyone with the anon key can
-- make new issues.
alter table public.crashlytics_settings
  add column if not exists max_alerts_per_hour integer not null default 30 check (max_alerts_per_hour >= 0);
-- The share of an app version's sessions of the last hour that the fatal
-- crashes of one issue have to reach to alert, and how many sessions the
-- version needs for that.
alter table public.crashlytics_settings
  add column if not exists velocity_percent numeric not null default 1
    check (velocity_percent > 0 and velocity_percent <= 100),
  add column if not exists velocity_min_sessions integer not null default 100 check (velocity_min_sessions >= 1);

-- Whether crashlytics_ingest broadcasts what it stores to the Live page.
alter table public.crashlytics_settings
  add column if not exists live_enabled boolean not null default false;

create index if not exists crashlytics_crashes_issue_id_occurred_at_idx on public.crashlytics_crashes (issue_id, occurred_at);
create index if not exists crashlytics_crashes_occurred_at_idx on public.crashlytics_crashes (occurred_at);
-- For marking a session crashed when its row arrives after its fatal crash.
create index if not exists crashlytics_crashes_fatal_session_id_idx on public.crashlytics_crashes (session_id) where fatal;
-- crashlytics_unsymbolicated pages through it by (occurred_at, id). The
-- index of earlier versions had occurred_at alone.
drop index if exists public.crashlytics_crashes_unsymbolicated_idx;
create index if not exists crashlytics_crashes_unsymbolicated_page_idx on public.crashlytics_crashes (occurred_at, id)
  where obfuscated and symbolicated_stack_trace is null;

create table if not exists public.crashlytics_traces (
  id          uuid primary key,
  install_id  uuid not null,
  session_id  uuid,
  kind        text not null,
  name        text not null,
  duration_ms double precision not null,
  attributes  jsonb not null default '{}',
  metrics     jsonb not null default '{}',
  app_version text,
  platform    text,
  occurred_at timestamptz not null,
  received_at timestamptz not null default now()
);
create index if not exists crashlytics_traces_kind_name_occurred_at_idx on public.crashlytics_traces (kind, name, occurred_at);
create index if not exists crashlytics_traces_occurred_at_idx on public.crashlytics_traces (occurred_at);

-- Who may use the dashboard.
create table if not exists public.crashlytics_admins (
  user_id uuid primary key references auth.users (id) on delete cascade
);

-- The country of each range of IP addresses, both ends included. Empty until
-- you load a country database; the ranges must not overlap.
create table if not exists public.crashlytics_geoip (
  ip_from inet primary key,
  ip_to   inet not null,
  -- ISO 3166-1 alpha-2; ZZ is a range of no country.
  country text not null check (country ~ '^[A-Z]{2}$')
);

-- No policies on purpose: apps reach the data only through the functions
-- below. service_role too, then only what it needs: it reads, and changes
-- nothing by hand, so crash_count stays true.
alter table public.crashlytics_settings enable row level security;
alter table public.crashlytics_installs enable row level security;
alter table public.crashlytics_sessions enable row level security;
alter table public.crashlytics_events enable row level security;
alter table public.crashlytics_issues enable row level security;
alter table public.crashlytics_crashes enable row level security;
alter table public.crashlytics_traces enable row level security;
alter table public.crashlytics_admins enable row level security;
alter table public.crashlytics_geoip enable row level security;
revoke all on table
  public.crashlytics_settings, public.crashlytics_installs, public.crashlytics_sessions, public.crashlytics_events,
  public.crashlytics_issues, public.crashlytics_crashes, public.crashlytics_traces, public.crashlytics_admins,
  public.crashlytics_geoip
  from public, anon, authenticated, service_role;
revoke all on sequence public.crashlytics_issues_id_seq from public, anon, authenticated, service_role;
grant select on table
  public.crashlytics_settings, public.crashlytics_installs, public.crashlytics_sessions, public.crashlytics_events,
  public.crashlytics_issues, public.crashlytics_crashes, public.crashlytics_traces, public.crashlytics_admins,
  public.crashlytics_geoip
  to service_role;

-- =============================================================================
-- Validation
-- =============================================================================

-- These never raise, whatever JSON they get: an item that fails one is
-- skipped and reported, and the rest of its batch is stored. Types are
-- checked, never cast: a number where a string belongs is refused. And they
-- never print a number: ->> and #>> print every digit (1e131071 is 131072
-- bytes), so text is read only from a value known to be a string, in a case
-- branch after the check, since Postgres may evaluate either side of an or
-- first; numbers are compared as jsonb or numeric.

create or replace function public.crashlytics_is_uuid(p_value jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select case when jsonb_typeof(p_value) = 'string'
              then p_value #>> '{}' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
              else false
         end
$$;

-- A JSON null (or nothing), or a string of at most p_max_chars characters.
create or replace function public.crashlytics_str_ok(p_value jsonb, p_max_chars integer)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select case coalesce(jsonb_typeof(p_value), 'null')
    when 'null' then true
    when 'string' then char_length(p_value #>> '{}') <= p_max_chars
    else false
  end
$$;

-- A JSON number that a double holds, so that whoever reads it as one later
-- cannot fail on it.
create or replace function public.crashlytics_number_ok(p_value jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select case when jsonb_typeof(p_value) = 'number'
              then abs(p_value::numeric) = 0 or abs(p_value::numeric) between 1e-307 and 1e308
              else false
         end
$$;

-- An ISO 8601 time with an offset, as the app sends it
-- ("2026-12-11T14:03:07.123456Z", "...-03:00"), or null when it is anything
-- else. A time more than 24 hours ahead of the server's clock is now().
-- [0-9], never \d: in an ICU database \d also matches the digits of other
-- scripts, which the casts below raise on. The match fixes where each field
-- is, so substr reads them; a regexp_match per call cost about 1 ms.
create or replace function public.crashlytics_at(p_value jsonb)
returns timestamptz
language sql
stable
set search_path = ''
as $$
  select case
    when jsonb_typeof(p_value) is distinct from 'string' then null
    when not (p_value #>> '{}')
             ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|[+-](0[0-9]|1[0-4])(:?[0-5][0-9])?)$'
      then null
    -- Checked before the cast, which raises on them.
    when substr(p_value #>> '{}', 1, 4)::int = 0
      or substr(p_value #>> '{}', 6, 2)::int not between 1 and 12
      or substr(p_value #>> '{}', 12, 2)::int > 23
      or substr(p_value #>> '{}', 15, 2)::int > 59
      or substr(p_value #>> '{}', 18, 2)::int > 59 then null
    when substr(p_value #>> '{}', 9, 2)::int
           not between 1 and extract(day from make_date(substr(p_value #>> '{}', 1, 4)::int,
                                                       substr(p_value #>> '{}', 6, 2)::int, 1)
                                               + interval '1 month - 1 day') then null
    when (p_value #>> '{}')::timestamptz > now() + interval '24 hours' then now()
    else (p_value #>> '{}')::timestamptz
  end
$$;

-- A flat JSON object (or null, or nothing) of at most p_max_keys keys, each
-- matching p_key_pattern, whose values have one of the JSON types p_types;
-- strings of at most p_max_chars characters, numbers that a double holds.
create or replace function public.crashlytics_map_ok(p_map jsonb, p_max_keys integer, p_key_pattern text,
                                                     p_types text[], p_max_chars integer)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select case
    when coalesce(jsonb_typeof(p_map), 'null') = 'null' then true
    when jsonb_typeof(p_map) <> 'object' then false
    else (select count(*) <= p_max_keys
                 and coalesce(bool_and(e.key ~ p_key_pattern
                                       and jsonb_typeof(e.value) = any (p_types)
                                       and case jsonb_typeof(e.value)
                                             when 'string' then char_length(e.value #>> '{}') <= p_max_chars
                                             when 'number' then public.crashlytics_number_ok(e.value)
                                             else true
                                           end), true)
            from jsonb_each(p_map) e)
  end
$$;

-- At most 256 frames, each an object whose known fields have their type, and
-- every number in them one a double holds, also under keys this does not
-- know: frames are stored as sent, and read back whole.
create or replace function public.crashlytics_frames_ok(p_frames jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select case
    when coalesce(jsonb_typeof(p_frames), 'null') = 'null' then true
    when jsonb_typeof(p_frames) <> 'array' then false
    when jsonb_array_length(p_frames) > 256 then false
    when jsonb_path_exists(p_frames, '$.** ? (@.type() == "number" && !(@ == 0 || (@.abs() >= 1e-307 && @.abs() <= 1e308)))')
      then false
    else not exists (
      select from jsonb_array_elements(p_frames) f
       where case
         when jsonb_typeof(f) <> 'object' then true
         else exists (select from unnest(array['symbol', 'file', 'package', 'module', 'address', 'offset']) k
                       where coalesce(jsonb_typeof(f -> k), 'null') not in ('string', 'null'))
           or coalesce(jsonb_typeof(f -> 'line'), 'null') not in ('number', 'null')
           or coalesce(jsonb_typeof(f -> 'column'), 'null') not in ('number', 'null')
           or coalesce(jsonb_typeof(f -> 'in_app'), 'null') not in ('boolean', 'null')
       end)
  end
$$;

-- An app object: version, build, package and revision, each a string or null.
create or replace function public.crashlytics_app_ok(p_app jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select case
    when jsonb_typeof(p_app) is distinct from 'object' then false
    else public.crashlytics_str_ok(p_app -> 'version', 256)
     and public.crashlytics_str_ok(p_app -> 'build', 256)
     and public.crashlytics_str_ok(p_app -> 'package', 256)
     and public.crashlytics_str_ok(p_app -> 'revision', 64)
  end
$$;

-- A device object: one of the six platforms, and the rest strings or null.
create or replace function public.crashlytics_device_ok(p_device jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select case
    when jsonb_typeof(p_device) is distinct from 'object' then false
    else coalesce(p_device -> 'platform' in ('"android"', '"ios"', '"web"', '"macos"', '"windows"', '"linux"'), false)
     and public.crashlytics_str_ok(p_device -> 'os_version', 256)
     and public.crashlytics_str_ok(p_device -> 'model', 256)
     and public.crashlytics_str_ok(p_device -> 'manufacturer', 256)
     and public.crashlytics_str_ok(p_device -> 'locale', 256)
  end
$$;

-- Why crashlytics_ingest skips an item, or null when it is valid. The reason
-- names the field: 'at', 'event name', 'crash stack_trace', ...
-- case, not and/or: Postgres may evaluate either side of an or first, and the
-- casts raise on, and ->> prints, what the earlier branches keep out.
create or replace function public.crashlytics_item_error(p_item jsonb)
returns text
language sql
stable
set search_path = ''
as $$
  select case
    when jsonb_typeof(p_item) is distinct from 'object' then 'not an object'
    when not coalesce(p_item -> 'type' in ('"session"', '"event"', '"user_property"', '"crash"', '"trace"'), false)
      then 'type'
    when not public.crashlytics_is_uuid(p_item -> 'id') then 'id'
    when coalesce(jsonb_typeof(p_item -> 'session_id'), 'null') <> 'null'
         and not public.crashlytics_is_uuid(p_item -> 'session_id') then 'session_id'
    when public.crashlytics_at(p_item -> 'at') is null then 'at'
    when not public.crashlytics_str_ok(p_item -> 'user_id', 256) then 'user_id'
    when coalesce(jsonb_typeof(p_item -> 'app'), 'null') <> 'null' and not public.crashlytics_app_ok(p_item -> 'app') then 'app'

    when p_item ->> 'type' = 'session' then case
      when (p_item ->> 'session_id')::uuid is distinct from (p_item ->> 'id')::uuid then 'session session_id'
      when public.crashlytics_at(p_item -> 'last_seen_at') is null then 'session last_seen_at'
      -- App versions from before it send none.
      when coalesce(jsonb_typeof(p_item -> 'engagement_ms'), 'null') = 'null' then null
      when not public.crashlytics_number_ok(p_item -> 'engagement_ms') then 'session engagement_ms'
      -- Up to the largest bigint.
      when (p_item -> 'engagement_ms')::numeric not between 0 and 9223372036854775807 then 'session engagement_ms'
    end

    when p_item ->> 'type' = 'event' then case
      when jsonb_typeof(p_item -> 'name') is distinct from 'string' then 'event name'
      when p_item ->> 'name' !~ '^[A-Za-z][A-Za-z0-9_]{0,39}$' then 'event name'
      when not public.crashlytics_map_ok(p_item -> 'params', 25, '^[A-Za-z][A-Za-z0-9_]{0,39}$',
                                         '{string,number,boolean}', 100) then 'event params'
    end

    when p_item ->> 'type' = 'user_property' then case
      when jsonb_typeof(p_item -> 'name') is distinct from 'string' then 'user_property name'
      when p_item ->> 'name' !~ '^[A-Za-z][A-Za-z0-9_]{0,23}$' then 'user_property name'
      -- Present: a null value removes the property, a missing one is a bug.
      when not p_item ? 'value' or not public.crashlytics_str_ok(p_item -> 'value', 36) then 'user_property value'
    end

    -- Sizes in KiB are bytes of UTF-8; a null octet_length passes.
    when p_item ->> 'type' = 'crash' then case
      when jsonb_typeof(p_item -> 'fatal') is distinct from 'boolean' then 'crash fatal'
      when not coalesce(p_item -> 'kind' in ('"dart"', '"flutter"', '"jvm"', '"nsexception"', '"signal"', '"anr"'), false)
        then 'crash kind'
      when jsonb_typeof(p_item -> 'exception_type') is distinct from 'string' then 'crash exception_type'
      when char_length(p_item ->> 'exception_type') > 1024 then 'crash exception_type'
      when coalesce(jsonb_typeof(p_item -> 'message'), 'null') not in ('string', 'null') then 'crash message'
      when octet_length(p_item ->> 'message') > 4096 then 'crash message'
      when coalesce(jsonb_typeof(p_item -> 'reason'), 'null') not in ('string', 'null') then 'crash reason'
      when octet_length(p_item ->> 'reason') > 4096 then 'crash reason'
      when coalesce(jsonb_typeof(p_item -> 'stack_trace'), 'null') not in ('string', 'null') then 'crash stack_trace'
      when octet_length(p_item ->> 'stack_trace') > 131072 then 'crash stack_trace'
      when not public.crashlytics_frames_ok(p_item -> 'frames') then 'crash frames'
      when jsonb_typeof(p_item -> 'fingerprint') is distinct from 'string' then 'crash fingerprint'
      when p_item ->> 'fingerprint' !~ '^[0-9a-f]{64}$' then 'crash fingerprint'
      when jsonb_typeof(p_item -> 'title') is distinct from 'string' then 'crash title'
      when char_length(p_item ->> 'title') > 200 then 'crash title'
      when not public.crashlytics_str_ok(p_item -> 'subtitle', 200) then 'crash subtitle'
      when coalesce(jsonb_typeof(p_item -> 'obfuscated'), 'null') not in ('boolean', 'null') then 'crash obfuscated'
      when not public.crashlytics_str_ok(p_item -> 'build_id', 128) then 'crash build_id'
      when not public.crashlytics_map_ok(p_item -> 'keys', 64, '^.{0,64}$', '{string,number,boolean}', 1024) then 'crash keys'
      when coalesce(jsonb_typeof(p_item -> 'logs'), 'null') = 'null' then null
      when jsonb_typeof(p_item -> 'logs') <> 'array' then 'crash logs'
      when jsonb_array_length(p_item -> 'logs') > 64 then 'crash logs'
      -- Stored as sent too, as frames are.
      when jsonb_path_exists(p_item -> 'logs',
                             '$.** ? (@.type() == "number" && !(@ == 0 || (@.abs() >= 1e-307 && @.abs() <= 1e308)))')
        then 'crash logs'
      when exists (select from jsonb_array_elements(p_item -> 'logs') l
                    where case
                      when jsonb_typeof(l) <> 'object' then true
                      when jsonb_typeof(l -> 'message') is distinct from 'string' then true
                      else char_length(l ->> 'message') > 1024 or public.crashlytics_at(l -> 'at') is null
                    end) then 'crash logs'
    end

    when p_item ->> 'type' = 'trace' then case
      when not coalesce(p_item -> 'kind' in ('"custom"', '"http"', '"screen"', '"app_start"'), false) then 'trace kind'
      when jsonb_typeof(p_item -> 'name') is distinct from 'string' then 'trace name'
      when char_length(p_item ->> 'name') > 100 then 'trace name'
      when not public.crashlytics_number_ok(p_item -> 'duration_ms') then 'trace duration_ms'
      when (p_item -> 'duration_ms')::numeric < 0 then 'trace duration_ms'
      -- '' matches any key.
      when not public.crashlytics_map_ok(p_item -> 'attributes', 16, '', '{string}', 100) then 'trace attributes'
      when not public.crashlytics_map_ok(p_item -> 'metrics', 32, '', '{number}', null) then 'trace metrics'
    end
  end
$$;

-- The signed-in user, or null: also when the request has no JWT, and when
-- its sub is not a uuid (Firebase Auth, Clerk, Auth0), where auth.uid() raises.
create or replace function public.crashlytics_auth_uid()
returns uuid
language plpgsql
stable
set search_path = ''
as $$
begin
  return auth.uid();
exception when others then
  return null;
end;
$$;

-- The country of the request's IP in crashlytics_geoip, or else the region of
-- p_locale ('pt_BR' is BR), or null. The Supabase Platform sets
-- cf-connecting-ip on every request; without it, or with one that is not an
-- IP, the locale decides. The IP is read here and stored nowhere.
create or replace function public.crashlytics_country(p_locale text)
returns text
language plpgsql
stable
set search_path = ''
as $$
declare
  v_ip inet;
  v_country text;
begin
  begin
    v_ip := (nullif(current_setting('request.headers', true), '')::jsonb ->> 'cf-connecting-ip')::inet;
  exception when others then
    null;
  end;
  -- Ranges do not overlap: only the last to start by the IP can hold it. By
  -- the primary key.
  select case when g.ip_to >= v_ip then nullif(g.country, 'ZZ') end into v_country
    from public.crashlytics_geoip g
   where g.ip_from <= v_ip
   order by g.ip_from desc
   limit 1;
  return coalesce(v_country, substring(p_locale from '^[a-z]{2,3}(?:[_-][A-Z][a-z]{3})?[_-]([A-Z]{2})$'));
end;
$$;

-- =============================================================================
-- Alerts
-- =============================================================================

-- Whether an alert target of p_kind may have this address: a webhook of Slack
-- or Discord, or for 'webhook' any https:// address whose host is a name with
-- a dot, so not localhost, an IP or a name inside the database's network: the
-- database makes the requests.
create or replace function public.crashlytics_alert_url_ok(p_kind text, p_url text)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select char_length(p_url) <= 2048 and p_url !~ '[[:space:]]'
     and case p_kind
           when 'slack' then p_url ~ '^https://hooks\.slack\.com/'
           when 'discord' then p_url ~ '^https://discord(app)?\.com/api/webhooks/'
           when 'webhook' then p_url ~ '^https://([A-Za-z0-9-]+\.)+[A-Za-z][A-Za-z0-9-]*(:[0-9]{1,5})?([/?]|$)'
                           and p_url !~* '^https://[^/?:]*\.localhost([:/?]|$)'
           else false
         end
$$;

-- Where alerts go. Its own table, not columns of crashlytics_settings: a
-- webhook's URL is a secret, and so are the headers.
create table if not exists public.crashlytics_alert_targets (
  id         bigint generated always as identity primary key,
  name       text not null check (char_length(name) between 1 and 100),
  kind       text not null check (kind in ('slack', 'discord', 'webhook')),
  url        text not null,
  -- Sent as HTTP headers, such as {"Authorization": "Bearer ..."}.
  headers    jsonb not null default '{}'
             check (jsonb_typeof(headers) = 'object'
                    and public.crashlytics_map_ok(headers, 20, '^[A-Za-z0-9_-]{1,100}$', '{string}', 4096)),
  events     text[] not null default '{new,regressed}'
             check (cardinality(events) > 0 and events <@ '{new,regressed}'),
  -- Of the new and regressed issues, only those with a fatal crash.
  fatal_only boolean not null default false,
  enabled    boolean not null default true,
  created_at timestamptz not null default now(),
  check (public.crashlytics_alert_url_ok(kind, url))
);

-- Every alert, sent or not.
create table if not exists public.crashlytics_alerts (
  id         bigint generated always as identity primary key,
  issue_id   bigint not null references public.crashlytics_issues (id) on delete cascade,
  target_id  bigint not null references public.crashlytics_alert_targets (id) on delete cascade,
  event      text not null check (event in ('new', 'regressed')),
  -- sent: handed to pg_net. Not sent: throttled (the same issue went to this
  -- target within the hour), capped (max_alerts_per_hour), no_sender (pg_net
  -- is not installed), error.
  status     text not null check (status in ('sent', 'throttled', 'capped', 'no_sender', 'error')),
  -- The id of pg_net's row in net._http_response.
  request_id bigint,
  created_at timestamptz not null default now()
);
create index if not exists crashlytics_alerts_issue_target_idx
  on public.crashlytics_alerts (issue_id, target_id, created_at);
create index if not exists crashlytics_alerts_created_at_idx on public.crashlytics_alerts (created_at);
-- For the cap: a flood of new issues leaves many capped rows, never many sent.
create index if not exists crashlytics_alerts_sent_at_idx on public.crashlytics_alerts (created_at) where status = 'sent';

-- The traces to alert on: when the percentile of their durations in the last
-- hour is above threshold_ms for an app version. Edited in SQL.
create table if not exists public.crashlytics_trace_alerts (
  id           bigint generated always as identity primary key,
  kind         text not null check (kind in ('custom', 'http', 'screen', 'app_start')),
  name         text not null,
  -- Those of the Performance page.
  percentile   integer not null check (percentile in (50, 90, 95)),
  threshold_ms integer not null check (threshold_ms >= 0),
  -- Traces the version needs in the hour. Of fewer than 20, the p95 is little
  -- more than the slowest one.
  min_count    integer not null default 20 check (min_count >= 1),
  unique (kind, name, percentile)
);

-- The events of crashlytics_threshold_alerts. A target from before them keeps
-- the events it has: what it receives must know an alert without an issue.
alter table public.crashlytics_alert_targets
  drop constraint if exists crashlytics_alert_targets_events_check,
  add constraint crashlytics_alert_targets_events_check
    check (cardinality(events) > 0 and events <@ '{new,regressed,velocity,trace}'),
  alter column events set default '{new,regressed,velocity,trace}';
alter table public.crashlytics_alerts
  add column if not exists trace_alert_id bigint references public.crashlytics_trace_alerts (id) on delete cascade,
  alter column issue_id drop not null,
  drop constraint if exists crashlytics_alerts_event_check,
  add constraint crashlytics_alerts_event_check
    check (case when event = 'trace' then trace_alert_id is not null
                else event in ('new', 'regressed', 'velocity') and issue_id is not null end);

-- As the other tables, but service_role cannot read the targets: the
-- symbolize command runs in CI with that key.
alter table public.crashlytics_alert_targets enable row level security;
alter table public.crashlytics_alerts enable row level security;
alter table public.crashlytics_trace_alerts enable row level security;
revoke all on table public.crashlytics_alert_targets, public.crashlytics_alerts, public.crashlytics_trace_alerts
  from public, anon, authenticated, service_role;
revoke all on sequence public.crashlytics_alert_targets_id_seq, public.crashlytics_alerts_id_seq,
  public.crashlytics_trace_alerts_id_seq
  from public, anon, authenticated, service_role;
grant select on table public.crashlytics_alerts, public.crashlytics_trace_alerts to service_role;

-- What is posted to a target of p_kind (docs/contract.md, section 3.1).
-- p_crash is the issue's latest crash, p_link its page on the dashboard or
-- null. Whoever has the anon key writes the title and the subtitle, so they
-- are escaped: they cannot ping a channel or hide a link behind other text.
-- Versions are cut so that a message stays within the limits of Slack (3000
-- characters a block) and Discord (1024 a field). p_rule is what
-- crashlytics_threshold_alerts found: for 'velocity' {"app_version",
-- "fatal_crashes", "sessions", "percent", "threshold_percent"}, for 'trace',
-- which has no issue or crash, {"kind", "name", "percentile", "threshold_ms",
-- "value_ms", "app_version", "count"}.
-- The signature before p_rule: replaced, not overloaded.
drop function if exists public.crashlytics_alert_body(text, text, public.crashlytics_issues, public.crashlytics_crashes, text);
create or replace function public.crashlytics_alert_body(p_kind text, p_event text, p_issue public.crashlytics_issues,
                                                          p_crash public.crashlytics_crashes, p_link text,
                                                          p_rule jsonb default null)
returns jsonb
language plpgsql
immutable
set search_path = ''
set timezone = 'UTC'
as $$
declare
  v_what text := case when p_event = 'velocity' then 'Issue crashing many sessions'
                      when p_event = 'trace' then 'Slow trace'
                      when p_event = 'regressed' then 'Regressed issue'
                      when p_issue.fatal then 'New fatal issue'
                      else 'New non-fatal issue' end;
  v_title text := case when p_event = 'trace' then concat(p_rule ->> 'kind', ' ', p_rule ->> 'name') else p_issue.title end;
  v_version text := nullif(btrim(concat(left(coalesce(p_crash.app_version, p_rule ->> 'app_version'), 64),
                                        ' (' || left(p_crash.app_build, 64) || ')')), '');
  v_rule text := case p_event
    when 'velocity' then format('%s fatal crashes in %s sessions of this version in the last hour: %s%%, the alert is at %s%%.',
                                p_rule ->> 'fatal_crashes', p_rule ->> 'sessions', p_rule ->> 'percent',
                                p_rule ->> 'threshold_percent')
    when 'trace' then format('p%s of %s traces in the last hour: %s ms, the alert is above %s ms.', p_rule ->> 'percentile',
                             p_rule ->> 'count', p_rule ->> 'value_ms', p_rule ->> 'threshold_ms') end;
  v_note text := case when p_crash.obfuscated and p_crash.symbolicated_stack_trace is null
                      then 'From an obfuscated build, not symbolicated yet.' end;
  v_text text;
begin
  if p_kind = 'slack' then
    v_text := concat_ws(E'\n', v_title, p_issue.subtitle,
                        nullif(concat_ws(' · ', p_crash.platform, v_version, 'crashes: ' || p_issue.crash_count), ''),
                        v_rule, v_note);
    v_text := v_what || E'\n' || replace(replace(replace(v_text, '&', '&amp;'), '<', '&lt;'), '>', '&gt;');
    -- verbatim: Slack links no bare address or channel name in it.
    return jsonb_build_object(
      'text', v_text,
      'blocks', jsonb_build_array(jsonb_build_object(
          'type', 'section', 'text', jsonb_build_object('type', 'mrkdwn', 'text', v_text, 'verbatim', true)))
        || case when p_link is null then '[]' else jsonb_build_array(jsonb_build_object(
          'type', 'section', 'text', jsonb_build_object(
            'type', 'mrkdwn', 'text', '<' || replace(p_link, '&', '&amp;') || '|Open in the dashboard>'))) end);
  elsif p_kind = 'discord' then
    return jsonb_build_object(
      'embeds', jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
        'title', v_what,
        'url', p_link,
        'description', concat_ws(E'\n', regexp_replace(concat_ws(E'\n', v_title, p_issue.subtitle),
                                                       '([\\*_~`|<>\[\]()#])', '\\\1', 'g'), v_rule, v_note),
        'fields', (select jsonb_agg(jsonb_build_object('name', f.name, 'value', f.value, 'inline', true) order by f.n)
                     from (values (1, 'Platform', p_crash.platform), (2, 'Version', v_version),
                                  (3, 'Crashes', p_issue.crash_count::text)) f(n, name, value)
                    where f.value is not null)))),
      'allowed_mentions', '{"parse": []}'::jsonb);
  elsif p_event = 'trace' then
    return jsonb_build_object('v', 1, 'event', p_event, 'trace', p_rule, 'url', p_link);
  end if;
  return jsonb_build_object(
    'v', 1,
    'event', p_event,
    'issue', jsonb_build_object(
      'id', p_issue.id, 'title', p_issue.title, 'subtitle', p_issue.subtitle, 'kind', p_issue.kind,
      'fatal', p_issue.fatal, 'status', p_issue.status, 'first_version', p_issue.first_version,
      'last_version', p_issue.last_version, 'crash_count', p_issue.crash_count),
    'crash', jsonb_build_object(
      'id', p_crash.id, 'platform', p_crash.platform, 'app_version', p_crash.app_version, 'app_build', p_crash.app_build,
      'os_version', p_crash.os_version, 'model', p_crash.model, 'occurred_at', p_crash.occurred_at),
    'url', p_link)
    || case when p_event = 'velocity' then jsonb_build_object('velocity', p_rule) else '{}' end;
end;
$$;

-- Hands p_body to pg_net, which posts it once the transaction commits, so
-- never for a crash that was rolled back. Returns pg_net's request id, or null
-- when it is not installed.
create or replace function public.crashlytics_alert_send(p_target public.crashlytics_alert_targets, p_body jsonb)
returns bigint
language plpgsql
set search_path = ''
as $$
begin
  if to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is null then
    return null;
  end if;
  return net.http_post(url := p_target.url, body := p_body, headers := p_target.headers, timeout_milliseconds := 5000);
end;
$$;

-- Whether max_alerts_per_hour alerts were sent in the last hour, to all
-- targets together. Locks the settings until the transaction ends, so that
-- calls at the same time cannot each send the last alert of the hour: call it
-- after every other lock of crashlytics_ingest and crashlytics_symbolicate, so
-- that it cannot deadlock them.
create or replace function public.crashlytics_alerts_capped()
returns boolean
language plpgsql
set search_path = ''
as $$
declare
  v_max integer;
begin
  select s.max_alerts_per_hour into v_max from public.crashlytics_settings s for no key update;
  -- crashlytics_alerts_sent_at_idx
  return (select count(*) from public.crashlytics_alerts a
           where a.status = 'sent' and a.created_at > now() - interval '1 hour') >= v_max;
end;
$$;

-- Alerts every target that wants the event, and logs what became of each.
-- Whatever fails here, the crash that caused it is stored.
create or replace function public.crashlytics_issue_alert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  -- Null when all that happened is that the issue became fatal.
  v_change text := case when old.crash_count = 0 then 'new'
                        when new.status = 'regressed' and old.status <> 'regressed' then 'regressed' end;
  v_event text;
  v_target public.crashlytics_alert_targets;
  v_crash public.crashlytics_crashes;
  v_status text;
  v_request bigint;
begin
  for v_target in select * from public.crashlytics_alert_targets t
                   where t.enabled and (new.fatal or not t.fatal_only)
                     -- To a fatal_only target, an issue is new at its first
                     -- fatal crash.
                     and (v_change = any (t.events)
                          or t.fatal_only and not old.fatal and 'new' = any (t.events))
                   order by t.id
                     for key share loop
    v_event := case when v_change = any (v_target.events) then v_change else 'new' end;
    v_request := null;
    begin
      if exists (select from public.crashlytics_alerts a
                  where a.issue_id = new.id and a.target_id = v_target.id and a.status = 'sent'
                    and a.event <> 'velocity' and a.created_at > now() - interval '1 hour') then
        v_status := 'throttled';
      elsif public.crashlytics_alerts_capped() then
        v_status := 'capped';
      else
        -- crashlytics_crashes_issue_id_occurred_at_idx, backwards.
        select * into v_crash from public.crashlytics_crashes c
         where c.issue_id = new.id order by c.occurred_at desc, c.id desc limit 1;
        v_request := public.crashlytics_alert_send(v_target, public.crashlytics_alert_body(
          v_target.kind, v_event, new, v_crash,
          (select s.dashboard_url from public.crashlytics_settings s) || '?issue=' || new.id));
        v_status := case when v_request is null then 'no_sender' else 'sent' end;
      end if;
    exception when others then
      raise warning 'crashlytics: alert for issue % to target % failed: %', new.id, v_target.id, sqlerrm;
      v_status := 'error';
      v_request := null;
    end;
    insert into public.crashlytics_alerts (issue_id, target_id, event, status, request_id)
    values (new.id, v_target.id, v_event, v_status, v_request);
  end loop;
  return null;
exception when others then
  raise warning 'crashlytics: alerts for issue % failed: %', new.id, sqlerrm;
  return null;
end;
$$;

-- Not on insert: crashlytics_ingest inserts an issue with no crashes, counts
-- them, and deletes it again when every one was a duplicate. And not on any
-- update: each crash updates its issue. An issue that becomes fatal later
-- alerts the fatal_only targets, unless it is closed (the crash is from before
-- that) or muted.
create or replace trigger crashlytics_issue_alert
  after update of crash_count, status, fatal on public.crashlytics_issues
  for each row
  when ((old.crash_count = 0 and new.crash_count > 0)
        or (new.status = 'regressed' and old.status is distinct from 'regressed')
        or (new.fatal and not old.fatal and new.status not in ('closed', 'muted')))
  execute function public.crashlytics_issue_alert();

-- Alerts on what the last hour adds up to, for pg_cron to call:
--   velocity: an open or regressed issue whose fatal crashes in an app version
--     reach velocity_percent of the sessions the version started, once it has
--     velocity_min_sessions of them.
--   trace: a rule of crashlytics_trace_alerts whose percentile is above its
--     threshold_ms in an app version with min_count of the traces.
-- When several versions are over, the alert is of the one with the most
-- crashes or traces. Each issue and each rule is sent to a target once an hour
-- at most. One that could not be sent is tried again at the next call, and
-- logged once an hour, not at every call.
create or replace function public.crashlytics_threshold_alerts()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_from timestamptz := now() - interval '1 hour';
  v_settings public.crashlytics_settings;
  v_hits jsonb;
  v_hit record;
  v_target public.crashlytics_alert_targets;
  v_issue public.crashlytics_issues;
  v_crash public.crashlytics_crashes;
  v_capped boolean;
  v_logged text[];
  v_status text;
  v_request bigint;
begin
  select * into v_settings from public.crashlytics_settings s;

  -- Up to now(): a device whose clock is ahead must not count for a day.
  with sessions as (
    -- crashlytics_sessions_started_at_idx
    select s.app_version, count(*) as n
      from public.crashlytics_sessions s
     where s.started_at > v_from and s.started_at <= now()
     group by s.app_version
    having count(*) >= v_settings.velocity_min_sessions
  ), crashes as (
    -- crashlytics_crashes_occurred_at_idx
    select c.issue_id, c.app_version, count(*) as n
      from public.crashlytics_crashes c
     where c.fatal and c.occurred_at > v_from and c.occurred_at <= now()
     group by c.issue_id, c.app_version
  ), velocity as (
    select distinct on (c.issue_id) c.issue_id, c.app_version, c.n as crashes, s.n as sessions
      from crashes c
      join sessions s on s.app_version is not distinct from c.app_version
      join public.crashlytics_issues i on i.id = c.issue_id and i.status in ('open', 'regressed')
     where c.n * 100 >= v_settings.velocity_percent * s.n
     order by c.issue_id, c.n desc, c.app_version
  ), traces as (
    -- crashlytics_traces_kind_name_occurred_at_idx
    select r.id, r.kind, r.name, r.percentile, r.threshold_ms, t.app_version, count(*) as n,
           percentile_cont(r.percentile / 100.0) within group (order by t.duration_ms) as ms
      from public.crashlytics_trace_alerts r
      join public.crashlytics_traces t on t.kind = r.kind and t.name = r.name
                                      and t.occurred_at > v_from and t.occurred_at <= now()
     group by r.id, t.app_version
    having count(*) >= r.min_count
  ), slow as (
    select distinct on (t.id) t.* from traces t where t.ms > t.threshold_ms order by t.id, t.n desc, t.app_version
  )
  select jsonb_agg(h) into v_hits
    from (select 'velocity' as event, v.issue_id, null::bigint as trace_alert_id,
                 jsonb_build_object('app_version', v.app_version, 'fatal_crashes', v.crashes, 'sessions', v.sessions,
                                    'percent', trim_scale(round(v.crashes * 100.0 / v.sessions, 2)),
                                    'threshold_percent', v_settings.velocity_percent) as rule
            from velocity v
          union all
          select 'trace', null, t.id,
                 jsonb_build_object('kind', t.kind, 'name', t.name, 'percentile', t.percentile, 'threshold_ms', t.threshold_ms,
                                    'value_ms', trim_scale(round(t.ms::numeric, 3)), 'app_version', t.app_version, 'count', t.n)
            from slow t) h;

  -- The alerts below refer to the issues. Locked before the settings and in
  -- fingerprint order, as crashlytics_symbolicate and crashlytics_prune do.
  perform 1 from public.crashlytics_issues i
   where i.id in (select (h ->> 'issue_id')::bigint from jsonb_array_elements(v_hits) h)
   order by i.fingerprint
     for key share;

  for v_hit in select * from jsonb_to_recordset(v_hits) h(event text, issue_id bigint, trace_alert_id bigint, rule jsonb) loop
    -- Both null for a trace.
    select * into v_issue from public.crashlytics_issues i where i.id = v_hit.issue_id;
    -- Deleted since.
    continue when not found and v_hit.event = 'velocity';
    -- crashlytics_crashes_issue_id_occurred_at_idx, backwards.
    select * into v_crash from public.crashlytics_crashes c
     where c.issue_id = v_hit.issue_id and c.fatal and c.app_version is not distinct from v_hit.rule ->> 'app_version'
     order by c.occurred_at desc, c.id desc limit 1;
    for v_target in select * from public.crashlytics_alert_targets t
                     where t.enabled and v_hit.event = any (t.events)
                     order by t.id
                       for key share loop
      -- Its lock first: a call at the same time has logged what it sent.
      v_capped := public.crashlytics_alerts_capped();
      select array_agg(a.status) into v_logged
        from public.crashlytics_alerts a
       where a.target_id = v_target.id and a.event = v_hit.event
         and (a.issue_id = v_hit.issue_id or a.trace_alert_id = v_hit.trace_alert_id)
         and a.created_at > v_from;
      continue when 'sent' = any (v_logged);
      v_request := null;
      begin
        if v_capped then
          v_status := 'capped';
        else
          v_request := public.crashlytics_alert_send(v_target, public.crashlytics_alert_body(
            v_target.kind, v_hit.event, v_issue, v_crash,
            v_settings.dashboard_url || coalesce('?issue=' || v_hit.issue_id, '?page=performance'), v_hit.rule));
          v_status := case when v_request is null then 'no_sender' else 'sent' end;
        end if;
      exception when others then
        raise warning 'crashlytics: % alert to target % failed: %', v_hit.event, v_target.id, sqlerrm;
        v_status := 'error';
        v_request := null;
      end;
      continue when v_status = any (v_logged);
      insert into public.crashlytics_alerts (issue_id, trace_alert_id, target_id, event, status, request_id)
      values (v_hit.issue_id, v_hit.trace_alert_id, v_target.id, v_hit.event, v_status, v_request);
    end loop;
  end loop;
end;
$$;

-- =============================================================================
-- Ingest
-- =============================================================================

-- See the top of this file and docs/contract.md, section 2. rejected[] holds
-- the 0-based index of each skipped item and why; accepted + duplicates +
-- rejected is the number of items. A duplicate is an item already stored:
-- an id seen before, a session whose last_seen_at does not move forward, a
-- user property already set to that value.
create or replace function public.crashlytics_ingest(p_batch jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_items    jsonb := p_batch -> 'items';
  v_app      jsonb := p_batch -> 'app';
  v_device   jsonb := p_batch -> 'device';
  v_install  uuid;
  v_calls    integer;
  v_window   timestamptz;
  v_props    jsonb;
  -- Per item, 1-based: whether it passed crashlytics_item_error.
  v_ok       boolean[];
  v_rejected jsonb;
  -- The user_id of the latest valid item, JSON null included; SQL null when
  -- no item is valid.
  v_user     jsonb;
  -- {"<fingerprint>": <issue id>} for this batch's crashes.
  v_issues   jsonb;
  v_accepted integer := 0;
  v_count    integer;
  r          record;
begin
  if jsonb_typeof(p_batch) is distinct from 'object' then
    raise exception 'crashlytics: batch is not an object' using errcode = '22023';
  -- 2 MiB of jsonb as stored, never of its text: a number prints every digit
  -- (1e131071 is 8 bytes sent and 131072 printed), so measuring the text
  -- made a few KB of request build hundreds of MB. The stored form is at most
  -- about 1.9 times the client's compact JSON (traces of 32 metrics of small
  -- numbers), under its 900 KiB. And never a compressed size, which
  -- pg_column_size gives for a batch read from a table: || '{}' returns it
  -- decompressed, and returns the one PostgREST builds as it is.
  elsif pg_column_size(p_batch || '{}') > 2097152 then
    raise exception 'crashlytics: batch larger than 2 MiB' using errcode = '22023';
  elsif p_batch -> 'v' is distinct from '1' then
    raise exception 'crashlytics: unknown v' using errcode = '22023';
  elsif not public.crashlytics_is_uuid(p_batch -> 'install_id') then
    raise exception 'crashlytics: no valid install_id' using errcode = '22023';
  elsif jsonb_typeof(v_items) is distinct from 'array' then
    raise exception 'crashlytics: no items' using errcode = '22023';
  elsif jsonb_array_length(v_items) = 0 then
    raise exception 'crashlytics: no items' using errcode = '22023';
  elsif jsonb_array_length(v_items) > 500 then
    raise exception 'crashlytics: more than 500 items' using errcode = '22023';
  elsif not public.crashlytics_app_ok(v_app) then
    raise exception 'crashlytics: invalid app' using errcode = '22023';
  elsif not public.crashlytics_device_ok(v_device) then
    raise exception 'crashlytics: invalid device' using errcode = '22023';
  end if;
  v_install := (p_batch ->> 'install_id')::uuid;

  -- Rate limit. The insert waits for a concurrent first call of the same
  -- install instead of failing, and the update then counts every call once:
  -- it holds the install's row until this call ends, so calls of one install
  -- take turns from here on.
  insert into public.crashlytics_installs (install_id) values (v_install) on conflict (install_id) do nothing;
  update public.crashlytics_installs i
     set rate_window_calls = case when i.rate_window_started_at > now() - interval '1 minute'
                                  then i.rate_window_calls + 1 else 1 end,
         rate_window_started_at = case when i.rate_window_started_at > now() - interval '1 minute'
                                       then i.rate_window_started_at else now() end
   where i.install_id = v_install
  returning i.rate_window_calls, i.rate_window_started_at, i.properties into v_calls, v_window, v_props;
  if v_calls > coalesce((select s.max_calls_per_minute from public.crashlytics_settings s), 60) then
    return jsonb_build_object('accepted', 0, 'duplicates', 0, 'rejected', '[]'::jsonb,
                              'retry_after_s', greatest(1, ceil(extract(epoch from v_window + interval '1 minute' - now())))::integer);
  end if;

  -- Materialized: computed once per item, not once per use below.
  with checked as materialized (
    select i.e, i.n, public.crashlytics_item_error(i.e) as reason
      from jsonb_array_elements(v_items) with ordinality as i(e, n)
  )
  select coalesce(jsonb_agg(jsonb_build_object('index', c.n - 1, 'reason', c.reason) order by c.n)
                    filter (where c.reason is not null), '[]'),
         array_agg(c.reason is null order by c.n),
         (array_agg(coalesce(c.e -> 'user_id', 'null') order by public.crashlytics_at(c.e -> 'at') desc, c.n desc)
            filter (where c.reason is null))[1]
    into v_rejected, v_ok, v_user
    from checked c;

  -- User properties, in the order the app set them.
  for r in select i.n, i.e ->> 'name' as name, i.e -> 'value' as value
             from jsonb_array_elements(v_items) with ordinality as i(e, n)
            where v_ok[i.n::int] and i.e -> 'type' = '"user_property"'
            order by i.n loop
    if r.value = 'null' then
      if v_props ? r.name then
        v_props := v_props - r.name;
        v_accepted := v_accepted + 1;
      end if;
    elsif v_props -> r.name = r.value then
      null;
    elsif not v_props ? r.name and (select count(*) from jsonb_object_keys(v_props)) >= 25 then
      v_rejected := v_rejected || jsonb_build_array(jsonb_build_object('index', r.n - 1, 'reason', 'user_property limit'));
      v_ok[r.n::int] := false;
    else
      v_props := v_props || jsonb_build_object(r.name, r.value);
      v_accepted := v_accepted + 1;
    end if;
  end loop;

  -- Sessions. The app sends a session again each time it is seen, so a batch
  -- may hold it more than once: the latest wins. Never another install's.
  insert into public.crashlytics_sessions as s
         (id, install_id, started_at, last_seen_at, engagement_ms, app_version, app_build, platform, user_id, crashed)
  select x.id, v_install, x.started_at, greatest(x.started_at, x.last_seen_at), x.engagement_ms,
         x.app ->> 'version', x.app ->> 'build', v_device ->> 'platform', x.user_id,
         -- Its fatal crash may have come first, in this batch or an earlier one.
         exists (select from public.crashlytics_crashes c
                  where c.session_id = x.id and c.fatal and c.install_id = v_install)
    from (select distinct on (id)
                 (i.e ->> 'id')::uuid as id,
                 public.crashlytics_at(i.e -> 'at') as started_at,
                 public.crashlytics_at(i.e -> 'last_seen_at') as last_seen_at,
                 coalesce((i.e ->> 'engagement_ms')::numeric::bigint, 0) as engagement_ms,
                 i.e ->> 'user_id' as user_id,
                 case when jsonb_typeof(i.e -> 'app') = 'object' then i.e -> 'app' else v_app end as app
            from jsonb_array_elements(v_items) with ordinality as i(e, n)
           where v_ok[i.n::int] and i.e -> 'type' = '"session"'
           order by id, last_seen_at desc, i.n desc) x
   order by x.id
  on conflict (id) do update
     set last_seen_at = excluded.last_seen_at, engagement_ms = greatest(s.engagement_ms, excluded.engagement_ms),
         user_id = excluded.user_id, crashed = s.crashed or excluded.crashed
   where s.install_id = excluded.install_id and s.last_seen_at < excluded.last_seen_at;
  get diagnostics v_count = row_count;
  v_accepted := v_accepted + v_count;

  -- The sessions of this batch's fatal crashes, before any issue is locked:
  -- ingest, prune and symbolicate lock rows in one order (installs, sessions,
  -- issues by fingerprint, crashes), so that none of them deadlock. A crash
  -- sent again marks nothing new; one whose session comes later is marked
  -- when the session is inserted, above.
  update public.crashlytics_sessions s
     set crashed = true
   where s.id in (select (i.e ->> 'session_id')::uuid
                    from jsonb_array_elements(v_items) with ordinality as i(e, n)
                   where v_ok[i.n::int] and i.e -> 'type' = '"crash"' and (i.e ->> 'fatal')::boolean)
     and s.install_id = v_install
     and not s.crashed;

  insert into public.crashlytics_events (id, install_id, session_id, name, params, user_id, app_version, platform, occurred_at)
  select (i.e ->> 'id')::uuid, v_install, (i.e ->> 'session_id')::uuid, i.e ->> 'name',
         coalesce(nullif(i.e -> 'params', 'null'), '{}'), i.e ->> 'user_id',
         (case when jsonb_typeof(i.e -> 'app') = 'object' then i.e -> 'app' else v_app end) ->> 'version',
         v_device ->> 'platform', public.crashlytics_at(i.e -> 'at')
    from jsonb_array_elements(v_items) with ordinality as i(e, n)
   where v_ok[i.n::int] and i.e -> 'type' = '"event"'
  on conflict (id) do nothing;
  get diagnostics v_count = row_count;
  v_accepted := v_accepted + v_count;

  insert into public.crashlytics_traces
         (id, install_id, session_id, kind, name, duration_ms, attributes, metrics, app_version, platform, occurred_at)
  select (i.e ->> 'id')::uuid, v_install, (i.e ->> 'session_id')::uuid, i.e ->> 'kind', i.e ->> 'name',
         (i.e -> 'duration_ms')::double precision,
         coalesce(nullif(i.e -> 'attributes', 'null'), '{}'), coalesce(nullif(i.e -> 'metrics', 'null'), '{}'),
         (case when jsonb_typeof(i.e -> 'app') = 'object' then i.e -> 'app' else v_app end) ->> 'version',
         v_device ->> 'platform', public.crashlytics_at(i.e -> 'at')
    from jsonb_array_elements(v_items) with ordinality as i(e, n)
   where v_ok[i.n::int] and i.e -> 'type' = '"trace"'
  on conflict (id) do nothing;
  get diagnostics v_count = row_count;
  v_accepted := v_accepted + v_count;

  -- Crashes. First the issue of each fingerprint, made with no crashes if it
  -- is new, and locked in fingerprint order, then the crashes.
  with crashes as (
    select i.e ->> 'fingerprint' as fingerprint, i.e ->> 'title' as title, i.e ->> 'subtitle' as subtitle,
           i.e ->> 'kind' as kind, public.crashlytics_at(i.e -> 'at') as at, i.n,
           (case when jsonb_typeof(i.e -> 'app') = 'object' then i.e -> 'app' else v_app end) ->> 'version' as version
      from jsonb_array_elements(v_items) with ordinality as i(e, n)
     where v_ok[i.n::int] and i.e -> 'type' = '"crash"'
  ), issues as (
    insert into public.crashlytics_issues as s
           (fingerprint, title, subtitle, kind, first_seen_at, last_seen_at, first_version, last_version)
    select f.fingerprint, f.title, f.subtitle, f.kind, f.at, f.at, f.version, f.version
      from (select distinct on (c.fingerprint) c.* from crashes c order by c.fingerprint, c.at, c.n) f
     order by f.fingerprint
    -- Not do nothing: this locks the issue, and returns its id.
    on conflict (fingerprint) do update set fingerprint = excluded.fingerprint
    returning s.id, s.fingerprint
  )
  select jsonb_object_agg(i.fingerprint, i.id) into v_issues from issues i;

  -- Then the crashes, and only those new here move their issue: a duplicate
  -- counts nothing twice and reopens nothing.
  with added as (
    insert into public.crashlytics_crashes
           (id, issue_id, install_id, session_id, user_id, fatal, kind, exception_type, message, reason, stack_trace,
            frames, fingerprint, title, subtitle, obfuscated, build_id, keys, logs,
            app_version, app_build, app_package, app_revision, platform, os_version, model, occurred_at)
    select (c.e ->> 'id')::uuid, (v_issues ->> (c.e ->> 'fingerprint'))::bigint, v_install,
           (c.e ->> 'session_id')::uuid, c.e ->> 'user_id', (c.e ->> 'fatal')::boolean, c.e ->> 'kind',
           c.e ->> 'exception_type', c.e ->> 'message', c.e ->> 'reason', c.e ->> 'stack_trace',
           coalesce(nullif(c.e -> 'frames', 'null'), '[]'), c.e ->> 'fingerprint', c.e ->> 'title', c.e ->> 'subtitle',
           coalesce((c.e ->> 'obfuscated')::boolean, false), c.e ->> 'build_id',
           coalesce(nullif(c.e -> 'keys', 'null'), '{}'), coalesce(nullif(c.e -> 'logs', 'null'), '[]'),
           c.app ->> 'version', c.app ->> 'build', c.app ->> 'package', c.app ->> 'revision',
           v_device ->> 'platform', v_device ->> 'os_version', v_device ->> 'model', public.crashlytics_at(c.e -> 'at')
      from (select i.e, case when jsonb_typeof(i.e -> 'app') = 'object' then i.e -> 'app' else v_app end as app
              from jsonb_array_elements(v_items) with ordinality as i(e, n)
             where v_ok[i.n::int] and i.e -> 'type' = '"crash"') c
    on conflict (id) do nothing
    returning issue_id, fatal, occurred_at, app_version
  ), counted as (
    select a.issue_id, count(*) as crashes, bool_or(a.fatal) as fatal,
           min(a.occurred_at) as first_at, (array_agg(a.app_version order by a.occurred_at))[1] as first_version,
           max(a.occurred_at) as last_at, (array_agg(a.app_version order by a.occurred_at desc))[1] as last_version
      from added a
     group by a.issue_id
  ), bumped as (
    -- A crash from an older version can arrive late: first and last only
    -- move outward.
    update public.crashlytics_issues s
       set crash_count = s.crash_count + c.crashes,
           fatal = s.fatal or c.fatal,
           first_seen_at = least(s.first_seen_at, c.first_at),
           first_version = case when c.first_at < s.first_seen_at then c.first_version else s.first_version end,
           last_seen_at = greatest(s.last_seen_at, c.last_at),
           last_version = case when c.last_at >= s.last_seen_at then c.last_version else s.last_version end,
           -- Not for crashes from before it was closed (a native report read
           -- late, a batch kept offline): the fix may well be in.
           status = case when s.status = 'closed' and coalesce(c.last_at >= s.closed_at, true) then 'regressed'
                         else s.status end
      from counted c
     where s.id = c.issue_id
  )
  select count(*) into v_count from added;
  v_accepted := v_accepted + v_count;
  -- An issue made above for crashes that all turned out to be duplicates
  -- (crashlytics_symbolicate had moved them to another issue).
  delete from public.crashlytics_issues s
   where s.id in (select value::bigint from jsonb_each_text(v_issues)) and s.crash_count = 0;

  update public.crashlytics_installs i
     set last_seen_at = now(),
         user_id = case when v_user is null then i.user_id else v_user #>> '{}' end,
         auth_user_id = coalesce(public.crashlytics_auth_uid(), i.auth_user_id),
         platform = v_device ->> 'platform',
         os_version = v_device ->> 'os_version',
         model = v_device ->> 'model',
         manufacturer = v_device ->> 'manufacturer',
         locale = v_device ->> 'locale',
         country = public.crashlytics_country(v_device ->> 'locale'),
         app_version = v_app ->> 'version',
         app_build = v_app ->> 'build',
         properties = v_props
   where i.install_id = v_install;

  -- The Live page (docs/contract.md, section 3.3). Not for a call of only
  -- duplicates: they were broadcast when they were stored. Whatever fails here,
  -- the batch is stored.
  -- shortcut: one message per call, and one over the plan's payload limit (256
  -- KB on Free) may not arrive; split it if the Live page misses large batches.
  if v_accepted > 0 and (select s.live_enabled from public.crashlytics_settings s)
     and to_regprocedure('realtime.send(jsonb,text,text,boolean)') is not null then
    begin
      perform realtime.send(
        jsonb_build_object('install_id', v_install, 'platform', v_device -> 'platform', 'items', (
          select jsonb_agg(jsonb_build_object(
                   'id', i.e -> 'id', 'type', i.e -> 'type',
                   -- Only what was checked: an unknown key can hold anything.
                   'name', case i.e ->> 'type' when 'crash' then i.e -> 'exception_type'
                                               when 'session' then null else i.e -> 'name' end,
                   'params', case i.e ->> 'type' when 'event' then i.e -> 'params' end,
                   'app_version', (case when jsonb_typeof(i.e -> 'app') = 'object' then i.e -> 'app' else v_app end) -> 'version',
                   'at', public.crashlytics_at(i.e -> 'at')) order by i.n)
            from jsonb_array_elements(v_items) with ordinality as i(e, n)
           where v_ok[i.n::int])),
        'items', 'crashlytics:live', true);
    exception when others then
      raise warning 'crashlytics: the live broadcast failed: %', sqlerrm;
    end;
  end if;

  return jsonb_build_object(
    'accepted', v_accepted,
    'duplicates', jsonb_array_length(v_items) - jsonb_array_length(v_rejected) - v_accepted,
    'rejected', (select coalesce(jsonb_agg(x order by (x ->> 'index')::int), '[]')
                   from jsonb_array_elements(v_rejected) x),
    'retry_after_s', null);
end;
$$;

-- =============================================================================
-- Admins
-- =============================================================================

create or replace function public.crashlytics_is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select from public.crashlytics_admins a where a.user_id = public.crashlytics_auth_uid())
$$;

-- =============================================================================
-- Symbolication
-- =============================================================================

-- The signatures of earlier versions, without paging and without
-- p_exception_type: replaced, not overloaded.
drop function if exists public.crashlytics_unsymbolicated(text, integer);
drop function if exists public.crashlytics_symbolicate(uuid, text, jsonb, text, text, text);

-- The crashes whose frames have no symbols yet, of one build (build_id) or of
-- all, ordered by (occurred_at, id). For the symbolize command, with the
-- service role key. Pages: pass the occurred_at and id of the last crash of a
-- page to get the crashes after it, so a crash that cannot be symbolicated
-- does not come back on every page. p_after_occurred_at alone is after every
-- crash at that time.
create or replace function public.crashlytics_unsymbolicated(p_build_id text default null, p_limit integer default 100,
                                                             p_after_occurred_at timestamptz default null,
                                                             p_after_id uuid default null)
returns setof public.crashlytics_crashes
language sql
stable
set search_path = ''
as $$
  -- crashlytics_crashes_unsymbolicated_page_idx, from the cursor on. coalesce,
  -- not an or: a row comparison the index can start from.
  select c.*
    from public.crashlytics_crashes c
   where c.obfuscated and c.symbolicated_stack_trace is null
     and (c.occurred_at, c.id) > (coalesce(p_after_occurred_at, '-infinity'),
                                  coalesce(p_after_id, 'ffffffff-ffff-ffff-ffff-ffffffffffff'))
     and (p_build_id is null or c.build_id = p_build_id)
   order by c.occurred_at, c.id
   limit p_limit
$$;

-- Stores the readable trace of a crash (at most 128 KiB) with its frames,
-- fingerprint, title and subtitle recomputed from it, and its exception_type
-- when p_exception_type is given (retrace renames a class), and moves the
-- crash to the issue of that fingerprint, made if new. The old issue counts
-- one crash less and is deleted when it has none left. Returns the crash's
-- issue. Running it again with the same arguments changes nothing more.
create or replace function public.crashlytics_symbolicate(p_crash_id uuid, p_stack_trace text, p_frames jsonb,
                                                          p_fingerprint text, p_title text, p_subtitle text,
                                                          p_exception_type text default null)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_crash public.crashlytics_crashes;
  v_old_issue bigint;
  v_fingerprint text;
  v_issue bigint;
begin
  if p_stack_trace is null then
    raise exception 'crashlytics: no stack_trace' using errcode = '22023';
  elsif octet_length(p_stack_trace) > 131072 then
    raise exception 'crashlytics: stack_trace larger than 128 KiB' using errcode = '22023';
  elsif jsonb_typeof(p_frames) is distinct from 'array' or not public.crashlytics_frames_ok(p_frames) then
    raise exception 'crashlytics: invalid frames' using errcode = '22023';
  elsif p_fingerprint is null or p_fingerprint !~ '^[0-9a-f]{64}$' then
    raise exception 'crashlytics: invalid fingerprint' using errcode = '22023';
  elsif p_title is null then
    raise exception 'crashlytics: no title' using errcode = '22023';
  elsif char_length(p_title) > 200 then
    raise exception 'crashlytics: title longer than 200 characters' using errcode = '22023';
  elsif char_length(p_subtitle) > 200 then
    raise exception 'crashlytics: subtitle longer than 200 characters' using errcode = '22023';
  elsif char_length(p_exception_type) > 1024 then
    raise exception 'crashlytics: exception_type longer than 1024 characters' using errcode = '22023';
  end if;

  select * into v_crash from public.crashlytics_crashes c where c.id = p_crash_id;
  if not found then
    raise exception 'crashlytics: no crash %', p_crash_id using errcode = 'P0002';
  end if;
  v_old_issue := v_crash.issue_id;

  -- The old and the new issue (made if new), in fingerprint order, then the
  -- crash: the order crashlytics_ingest and crashlytics_prune lock them in.
  for v_fingerprint in select distinct f
                         from unnest(array[(select s.fingerprint from public.crashlytics_issues s where s.id = v_old_issue),
                                           p_fingerprint]) f
                        order by f loop
    if v_fingerprint = p_fingerprint then
      insert into public.crashlytics_issues as s
             (fingerprint, title, subtitle, kind, first_seen_at, last_seen_at, first_version, last_version)
      values (p_fingerprint, p_title, p_subtitle, v_crash.kind, v_crash.occurred_at, v_crash.occurred_at,
              v_crash.app_version, v_crash.app_version)
      on conflict (fingerprint) do update set fingerprint = excluded.fingerprint
      returning s.id into v_issue;
    else
      perform 1 from public.crashlytics_issues s where s.fingerprint = v_fingerprint for update;
    end if;
  end loop;
  select * into v_crash from public.crashlytics_crashes c where c.id = p_crash_id for update;
  if not found then
    raise exception 'crashlytics: no crash %', p_crash_id using errcode = 'P0002';
  elsif v_crash.issue_id <> v_old_issue then
    -- Another call moved it meanwhile: the issue locked above is not its own.
    raise exception 'crashlytics: crash % moved meanwhile, call again', p_crash_id using errcode = '40001';
  end if;

  update public.crashlytics_crashes c
     set issue_id = v_issue, symbolicated_stack_trace = p_stack_trace, frames = p_frames,
         fingerprint = p_fingerprint, title = p_title, subtitle = p_subtitle,
         exception_type = coalesce(p_exception_type, c.exception_type)
   where c.id = p_crash_id;

  if v_issue <> v_crash.issue_id then
    -- As crashlytics_ingest counts a new crash: a crash of an obfuscated build
    -- reaches its readable issue only here, so this is where it regresses.
    update public.crashlytics_issues s
       set crash_count = s.crash_count + 1,
           fatal = s.fatal or v_crash.fatal,
           first_seen_at = least(s.first_seen_at, v_crash.occurred_at),
           first_version = case when v_crash.occurred_at < s.first_seen_at then v_crash.app_version else s.first_version end,
           last_seen_at = greatest(s.last_seen_at, v_crash.occurred_at),
           last_version = case when v_crash.occurred_at >= s.last_seen_at then v_crash.app_version else s.last_version end,
           status = case when s.status = 'closed' and coalesce(v_crash.occurred_at >= s.closed_at, true) then 'regressed'
                         else s.status end
     where s.id = v_issue;
    update public.crashlytics_issues s set crash_count = s.crash_count - 1 where s.id = v_crash.issue_id;
    delete from public.crashlytics_issues s where s.id = v_crash.issue_id and s.crash_count <= 0;
  end if;
  return v_issue;
end;
$$;

-- =============================================================================
-- Retention
-- =============================================================================

-- Deletes the installs not seen for retention_days (their user properties
-- with them), and the events, traces, sessions (by when they started) and
-- crashes older than that, then the issues left with no crash, and the alerts
-- older than that. An issue keeps its first and last seen: they say when, not
-- how many.
create or replace function public.crashlytics_prune()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cutoff timestamptz := now() - make_interval(days => coalesce((select s.retention_days from public.crashlytics_settings s), 90));
  v_issues bigint[];
  v_counts bigint[];
begin
  -- crashlytics_installs_last_seen_at_idx. An install that calls again is
  -- inserted again, as new.
  delete from public.crashlytics_installs i where i.last_seen_at < v_cutoff;
  delete from public.crashlytics_sessions s where s.started_at < v_cutoff;
  delete from public.crashlytics_events e where e.occurred_at < v_cutoff;
  delete from public.crashlytics_traces t where t.occurred_at < v_cutoff;

  -- The issues of the crashes to delete before the crashes, in fingerprint
  -- order: the order crashlytics_ingest and crashlytics_symbolicate lock
  -- them in.
  perform 1 from public.crashlytics_issues s
   where s.id in (select c.issue_id from public.crashlytics_crashes c where c.occurred_at < v_cutoff)
   order by s.fingerprint
     for update;
  with gone as (
    delete from public.crashlytics_crashes c where c.occurred_at < v_cutoff returning c.issue_id
  )
  select array_agg(g.issue_id), array_agg(g.crashes) into v_issues, v_counts
    from (select gone.issue_id, count(*) as crashes from gone group by gone.issue_id) g;

  -- Relative, so that a crash ingested meanwhile still counts. shortcut: a
  -- crash crashlytics_symbolicate moved since the lock above counts where it
  -- is now, an issue locked only here, out of order; a deadlock with an
  -- ingest of that issue is possible, and the retry of either fixes it.
  update public.crashlytics_issues s
     set crash_count = s.crash_count - u.crashes
    from unnest(v_issues, v_counts) as u(id, crashes)
   where s.id = u.id;
  delete from public.crashlytics_issues s where s.id = any (v_issues) and s.crash_count <= 0;
  -- After the issues, whose alerts go with them.
  delete from public.crashlytics_alerts a where a.created_at < v_cutoff;
end;
$$;

-- =============================================================================
-- Who may call what
-- =============================================================================

-- Older Supabase projects grant execute on new functions to anon,
-- authenticated and service_role by default, so revoking from public alone is
-- not enough. service_role too: the grants below give back what it needs, so
-- it has the same in a project with default grants and in one without. The
-- validation helpers run inside the functions below, as their owner, so
-- nobody needs them.
revoke all on function
  public.crashlytics_is_uuid(jsonb),
  public.crashlytics_str_ok(jsonb, integer),
  public.crashlytics_number_ok(jsonb),
  public.crashlytics_at(jsonb),
  public.crashlytics_map_ok(jsonb, integer, text, text[], integer),
  public.crashlytics_frames_ok(jsonb),
  public.crashlytics_app_ok(jsonb),
  public.crashlytics_device_ok(jsonb),
  public.crashlytics_item_error(jsonb),
  public.crashlytics_auth_uid(),
  public.crashlytics_country(text),
  public.crashlytics_alert_url_ok(text, text),
  public.crashlytics_alert_body(text, text, public.crashlytics_issues, public.crashlytics_crashes, text, jsonb),
  public.crashlytics_alert_send(public.crashlytics_alert_targets, jsonb),
  public.crashlytics_alerts_capped(),
  public.crashlytics_issue_alert(),
  public.crashlytics_threshold_alerts(),
  public.crashlytics_ingest(jsonb),
  public.crashlytics_is_admin(),
  public.crashlytics_unsymbolicated(text, integer, timestamptz, uuid),
  public.crashlytics_symbolicate(uuid, text, jsonb, text, text, text, text),
  public.crashlytics_prune()
  from public, anon, authenticated, service_role;

grant execute on function public.crashlytics_ingest(jsonb) to anon, authenticated;
grant execute on function public.crashlytics_is_admin() to authenticated;
grant execute on function
  public.crashlytics_unsymbolicated(text, integer, timestamptz, uuid),
  public.crashlytics_symbolicate(uuid, text, jsonb, text, text, text, text),
  public.crashlytics_prune(),
  public.crashlytics_threshold_alerts()
  to service_role;

-- =============================================================================
-- Scheduled jobs
-- =============================================================================

-- Only where pg_cron is installed: plain Postgres has no cron schema. Run this
-- script again after enabling it. The jobs have fixed names and are replaced,
-- so running the script again never makes a second one of either.
do $install$
begin
  if to_regclass('cron.job') is null
     or to_regprocedure('cron.schedule(text,text,text)') is null
     or to_regprocedure('cron.unschedule(bigint)') is null then
    return;
  end if;

  perform cron.unschedule(jobid) from cron.job where jobname in ('crashlytics_prune', 'crashlytics_alerts');
  perform cron.schedule('crashlytics_prune', '17 3 * * *', 'select public.crashlytics_prune()');
  perform cron.schedule('crashlytics_alerts', '*/5 * * * *', 'select public.crashlytics_threshold_alerts()');
end
$install$;

-- =============================================================================
-- Live view
-- =============================================================================

-- Who may use the topic crashlytics:live: the admins. Only where Supabase
-- Realtime is installed: plain Postgres has no realtime schema. The first policy
-- lets them in; the restrictive ones keep everyone else out, also when the
-- project has a policy that opens every topic to its users. Two of them, because
-- a policy that calls crashlytics_is_admin() fails for a role that may not call
-- it, on every topic: only authenticated may.
do $install$
begin
  if to_regclass('realtime.messages') is null
     or to_regprocedure('realtime.send(jsonb,text,text,boolean)') is null then
    return;
  end if;

  drop policy if exists crashlytics_live_admins on realtime.messages;
  create policy crashlytics_live_admins on realtime.messages for select to authenticated
    using (topic = 'crashlytics:live' and (select public.crashlytics_is_admin()));
  drop policy if exists crashlytics_live_only_admins on realtime.messages;
  create policy crashlytics_live_only_admins on realtime.messages as restrictive to authenticated
    using (topic <> 'crashlytics:live' or (select public.crashlytics_is_admin()));
  drop policy if exists crashlytics_live_only_authenticated on realtime.messages;
  create policy crashlytics_live_only_authenticated on realtime.messages as restrictive to public
    using (topic <> 'crashlytics:live' or current_user = 'authenticated');
end
$install$;

-- =============================================================================
-- Dashboard
-- =============================================================================

-- What example/dashboard reads, for the signed-in users in crashlytics_admins;
-- anyone else gets 42501. Each crashlytics_dash_* function but
-- crashlytics_dash_set_issue, _settings, _set_settings, _set_key_event and
-- those of the alert targets takes a range [p_from, p_to) of at most 400 days
-- (22023 otherwise) and the optional filters p_platform and p_app_version,
-- which every row matches by its own platform and app version. Users are
-- installs. Days are UTC days, and a daily series has an entry for every day
-- the range touches. Lists take p_limit (capped at 200) and p_offset, and
-- "total" is their length before paging. Each comment names the index its
-- queries read through; the platform and version filters are checked on the
-- rows found. Active users are installs with a session that started then:
-- the events table is the largest, and reading it for a 30-day MAU on every
-- Overview load would be the slowest query here.
-- shortcut: crashlytics_dash_events, _event, _performance and _trace read
-- every event or trace of the range through its index, and _overview the key
-- events; add daily rollup tables when that gets slow.

-- 42501 unless the caller is in crashlytics_admins.
create or replace function public.crashlytics_require_admin()
returns void
language plpgsql
stable
set search_path = ''
as $$
begin
  if not public.crashlytics_is_admin() then
    raise exception 'crashlytics: not an admin' using errcode = '42501';
  end if;
end;
$$;

-- 22023 unless p_from is before p_to, by at most 400 days.
create or replace function public.crashlytics_check_range(p_from timestamptz, p_to timestamptz)
returns void
language plpgsql
immutable
set search_path = ''
as $$
begin
  if p_from is null or p_to is null or p_from >= p_to then
    raise exception 'crashlytics: invalid range' using errcode = '22023';
  elsif p_to - p_from > interval '400 days' then
    raise exception 'crashlytics: range longer than 400 days' using errcode = '22023';
  end if;
end;
$$;

-- p_limit, at most 200; 22023 for a limit under 1 or an offset under 0.
create or replace function public.crashlytics_page_limit(p_limit integer, p_offset integer)
returns integer
language plpgsql
immutable
set search_path = ''
as $$
begin
  if p_limit is null or p_limit < 1 or p_offset is null or p_offset < 0 then
    raise exception 'crashlytics: invalid page' using errcode = '22023';
  end if;
  return least(p_limit, 200);
end;
$$;

-- Every UTC day [p_from, p_to) touches.
create or replace function public.crashlytics_days(p_from timestamptz, p_to timestamptz)
returns setof date
language sql
stable
set search_path = ''
as $$
  select d::date
    from generate_series(date_trunc('day', p_from at time zone 'UTC'),
                         date_trunc('day', (p_to - interval '1 microsecond') at time zone 'UTC'), interval '1 day') d
$$;

-- {"p50", "p90", "p95"} from percentile_cont(array[0.5, 0.9, 0.95]), to three
-- decimals, so that the numbers are the same wherever they are read.
create or replace function public.crashlytics_percentiles(p double precision[])
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select jsonb_build_object('p50', round(p[1]::numeric, 3), 'p90', round(p[2]::numeric, 3), 'p95', round(p[3]::numeric, 3))
$$;

-- The Overview page.
--   crash_free_users: of the installs with a session that started in the
--     range, those with no fatal crash in the range.
--   crash_free_sessions: of the sessions that started in the range, those
--     not crashed.
--   engagement_ms: how long the app was in the foreground in the sessions
--     that started in the range, on average per session and per user (of the
--     crash_free_users total), to the millisecond; null when there are none.
--   rate: crash_free / total to six decimals, null when total is 0.
--   dau, wau, mau: installs with a session that started in the 24 hours,
--     7 days or 30 days before p_to, whatever p_from is.
--   crashes, fatal_crashes: crashes in the range.
--   new_issues: issues first seen in the range; regressed_issues: issues
--     regressed now. Both count only issues with a crash in the range.
--   daily: per day, active_users (as dau), users and crash_free_users,
--     sessions and crash_free_sessions, crashes, counted within the day.
--   countries: per country of the install as it is now (null when unknown),
--     users, crash_free_users and sessions in the range, most users first.
--   key_events: each of crashlytics_settings.key_events, the most frequent
--     first: its events in the range and their users; rate is the share of
--     the crash_free_users total that is among those users.
-- {"crash_free_users": {"total": 3, "crash_free": 1, "rate": 0.333333},
--  "crash_free_sessions": {"total": 6, "crash_free": 4, "rate": 0.666667},
--  "engagement_ms": {"per_session": 40000, "per_user": 80000},
--  "dau": 2, "wau": 3, "mau": 5, "crashes": 8, "fatal_crashes": 2, "new_issues": 2, "regressed_issues": 1,
--  "daily": [{"day": "2026-03-01", "active_users": 2, "users": 2, "crash_free_users": 1,
--             "sessions": 2, "crash_free_sessions": 1, "crashes": 2}, ...],
--  "countries": [{"country": "US", "users": 2, "crash_free_users": 0, "sessions": 5}, ...],
--  "key_events": [{"name": "purchase", "events": 4, "users": 3, "rate": 1.000000}]}
create or replace function public.crashlytics_dash_overview(p_from timestamptz, p_to timestamptz,
                                                            p_platform text default null, p_app_version text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
begin
  perform public.crashlytics_require_admin();
  perform public.crashlytics_check_range(p_from, p_to);
  return (
    with sessions as (
      -- crashlytics_sessions_started_at_idx
      select s.install_id, s.crashed, s.engagement_ms, (s.started_at at time zone 'UTC')::date as day
        from public.crashlytics_sessions s
       where s.started_at >= p_from and s.started_at < p_to
         and (p_platform is null or s.platform = p_platform)
         and (p_app_version is null or s.app_version = p_app_version)
    ), crashes as (
      -- crashlytics_crashes_occurred_at_idx
      select c.install_id, c.issue_id, c.fatal, (c.occurred_at at time zone 'UTC')::date as day
        from public.crashlytics_crashes c
       where c.occurred_at >= p_from and c.occurred_at < p_to
         and (p_platform is null or c.platform = p_platform)
         and (p_app_version is null or c.app_version = p_app_version)
    ), active as (
      -- From 30 days before p_to for mau, or from p_from when that is earlier.
      -- crashlytics_sessions_started_at_idx
      select s.install_id, s.started_at as at
        from public.crashlytics_sessions s
       where s.started_at >= least(p_from, p_to - interval '30 days') and s.started_at < p_to
         and (p_platform is null or s.platform = p_platform)
         and (p_app_version is null or s.app_version = p_app_version)
    ), users as (
      select count(*) as total, count(*) filter (where f.install_id is null) as crash_free
        from (select distinct s.install_id from sessions s) u
        left join (select distinct c.install_id from crashes c where c.fatal) f using (install_id)
    ), daily_users as (
      select u.day, count(*) as users, count(*) filter (where f.install_id is null) as crash_free
        from (select distinct s.day, s.install_id from sessions s) u
        left join (select distinct c.day, c.install_id from crashes c where c.fatal) f using (day, install_id)
       group by u.day
    ), key_events as (
      -- crashlytics_events_name_occurred_at_idx
      select k.name, count(e.install_id) as events, count(distinct e.install_id) as users,
             count(distinct s.install_id) as active_users
        from (select distinct unnest(c.key_events) as name from public.crashlytics_settings c) k
        left join public.crashlytics_events e
          on e.name = k.name and e.occurred_at >= p_from and e.occurred_at < p_to
             and (p_platform is null or e.platform = p_platform)
             and (p_app_version is null or e.app_version = p_app_version)
        left join (select distinct s.install_id from sessions s) s on s.install_id = e.install_id
       group by k.name
    )
    select jsonb_build_object(
             'crash_free_users', (select jsonb_build_object('total', u.total, 'crash_free', u.crash_free,
                                                            'rate', round(u.crash_free::numeric / nullif(u.total, 0), 6))
                                    from users u),
             'crash_free_sessions', (select jsonb_build_object('total', s.total, 'crash_free', s.crash_free,
                                                               'rate', round(s.crash_free::numeric / nullif(s.total, 0), 6))
                                       from (select count(*) as total, count(*) filter (where not s.crashed) as crash_free
                                               from sessions s) s),
             'engagement_ms', (select jsonb_build_object('per_session', round(avg(s.engagement_ms)),
                                                         'per_user', round(sum(s.engagement_ms) / (select nullif(u.total, 0) from users u)))
                                 from sessions s),
             'dau', a.dau, 'wau', a.wau, 'mau', a.mau,
             'crashes', (select count(*) from crashes),
             'fatal_crashes', (select count(*) from crashes c where c.fatal),
             -- By their key.
             'new_issues', (select count(*) from public.crashlytics_issues i
                             where i.id in (select c.issue_id from crashes c)
                               and i.first_seen_at >= p_from and i.first_seen_at < p_to),
             'regressed_issues', (select count(*) from public.crashlytics_issues i
                                   where i.id in (select c.issue_id from crashes c) and i.status = 'regressed'),
             'daily', (select jsonb_agg(jsonb_build_object('day', d.day, 'active_users', coalesce(da.users, 0),
                                                           'users', coalesce(du.users, 0),
                                                           'crash_free_users', coalesce(du.crash_free, 0),
                                                           'sessions', coalesce(ds.sessions, 0),
                                                           'crash_free_sessions', coalesce(ds.crash_free, 0),
                                                           'crashes', coalesce(dc.crashes, 0))
                                        order by d.day)
                         from public.crashlytics_days(p_from, p_to) d(day)
                         left join (select (x.at at time zone 'UTC')::date as day, count(distinct x.install_id) as users
                                      from active x where x.at >= p_from group by 1) da using (day)
                         left join daily_users du using (day)
                         left join (select s.day, count(*) as sessions, count(*) filter (where not s.crashed) as crash_free
                                      from sessions s group by s.day) ds using (day)
                         left join (select c.day, count(*) as crashes from crashes c group by c.day) dc using (day)),
             -- The installs by their key.
             'countries', (select coalesce(jsonb_agg(to_jsonb(n) order by n.users desc, n.sessions desc, n.country), '[]')
                             from (select i.country, count(*) as users,
                                          count(*) filter (where f.install_id is null) as crash_free_users,
                                          sum(u.sessions) as sessions
                                     from (select s.install_id, count(*) as sessions from sessions s group by s.install_id) u
                                     left join public.crashlytics_installs i using (install_id)
                                     left join (select distinct c.install_id from crashes c where c.fatal) f using (install_id)
                                    group by i.country) n),
             'key_events', coalesce((select jsonb_agg(jsonb_build_object(
                                              'name', k.name, 'events', k.events, 'users', k.users,
                                              'rate', round(k.active_users::numeric / nullif(u.total, 0), 6))
                                            order by k.events desc, k.name)
                                       from key_events k cross join users u), '[]'))
      from (select count(distinct x.install_id) filter (where x.at >= p_to - interval '24 hours') as dau,
                   count(distinct x.install_id) filter (where x.at >= p_to - interval '7 days') as wau,
                   count(distinct x.install_id) filter (where x.at >= p_to - interval '30 days') as mau
              from active x) a
  );
end;
$$;

-- The Crashes page: the issues with a crash in the range, p_status (open,
-- closed, regressed, muted) or all, sorted by p_sort: 'crashes' (most crashes
-- in the range first, then most users) or 'users' (the other way round),
-- then the latest seen. Each is the issue's row with crashes and users in the
-- range; crash_count is of all time. p_query (at most 200 characters, blank
-- for none) keeps the issues whose title (`<file> - <symbol>`) or subtitle
-- (`<exception_type>: <message>`) contains it, case-insensitively and with
-- % and _ taken literally.
-- {"total": 3, "issues": [{"id": 2, "fingerprint": "…", "title": "…", "subtitle": "…", "kind": "dart", "fatal": false,
--   "status": "open", "first_seen_at": "…", "last_seen_at": "…", "first_version": "1.5.0", "last_version": "1.5.0",
--   "crash_count": 4, "closed_at": null, "notes": null, "crashes": 4, "users": 1}, ...]}
-- The signature before p_query: replaced, not overloaded.
drop function if exists public.crashlytics_dash_issues(timestamptz, timestamptz, text, text, text, text, integer, integer);
create or replace function public.crashlytics_dash_issues(p_from timestamptz, p_to timestamptz,
                                                          p_platform text default null, p_app_version text default null,
                                                          p_status text default null, p_sort text default 'crashes',
                                                          p_limit integer default 50, p_offset integer default 0,
                                                          p_query text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  v_limit integer;
  v_query text := nullif(btrim(p_query), '');
begin
  perform public.crashlytics_require_admin();
  perform public.crashlytics_check_range(p_from, p_to);
  v_limit := public.crashlytics_page_limit(p_limit, p_offset);
  if p_status is not null and p_status not in ('open', 'closed', 'regressed', 'muted') then
    raise exception 'crashlytics: invalid status' using errcode = '22023';
  elsif p_sort is null or p_sort not in ('crashes', 'users') then
    raise exception 'crashlytics: invalid sort' using errcode = '22023';
  elsif char_length(v_query) > 200 then
    raise exception 'crashlytics: query longer than 200 characters' using errcode = '22023';
  end if;
  -- A LIKE pattern: ! escapes, so the query's own !, % and _ match themselves.
  v_query := '%' || replace(replace(replace(v_query, '!', '!!'), '%', '!%'), '_', '!_') || '%';
  return (
    with counted as (
      -- crashlytics_crashes_occurred_at_idx, then the issues by their key.
      select c.issue_id, count(*) as crashes, count(distinct c.install_id) as users
        from public.crashlytics_crashes c
       where c.occurred_at >= p_from and c.occurred_at < p_to
         and (p_platform is null or c.platform = p_platform)
         and (p_app_version is null or c.app_version = p_app_version)
       group by c.issue_id
    ), listed as (
      select to_jsonb(i) || jsonb_build_object('crashes', c.crashes, 'users', c.users) as issue,
             row_number() over (order by case when p_sort = 'users' then c.users else c.crashes end desc,
                                         case when p_sort = 'users' then c.crashes else c.users end desc,
                                         i.last_seen_at desc, i.id desc) as n
        from counted c
        join public.crashlytics_issues i on i.id = c.issue_id
       where (p_status is null or i.status = p_status)
         and (v_query is null or i.title ilike v_query escape '!' or i.subtitle ilike v_query escape '!')
    )
    select jsonb_build_object('total', count(*),
                              'issues', coalesce(jsonb_agg(l.issue order by l.n)
                                                   filter (where l.n > p_offset and l.n - p_offset <= v_limit), '[]'))
      from listed l
  );
end;
$$;

-- An issue's page. Its crashes in the range: how many, of how many users,
-- per day, and the ten most frequent app versions, device models, OS versions
-- and platforms. crash is the crash p_crash_id (of this issue, at any time)
-- or else the latest in the range, null when there is none: every column,
-- with its keys, logs and symbolicated_stack_trace (null until symbolicated).
-- github_repo is crashlytics_settings.github_repo. P0002 for an issue that
-- does not exist, or a crash not of it.
-- {"issue": {…the issue's row…}, "crashes": 3, "users": 2, "daily": [{"day": "2026-03-01", "crashes": 1}, ...],
--  "versions": [{"value": "1.4.0", "crashes": 3}], "devices": [{"value": "Pixel 8", "crashes": 2}, ...],
--  "os_versions": [...], "platforms": [...], "crash": {…the crash's row…}, "github_repo": "acme/shop"}
create or replace function public.crashlytics_dash_issue(p_issue_id bigint, p_from timestamptz, p_to timestamptz,
                                                         p_platform text default null, p_app_version text default null,
                                                         p_crash_id uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  v_issue jsonb;
  v_crash jsonb;
begin
  perform public.crashlytics_require_admin();
  perform public.crashlytics_check_range(p_from, p_to);
  select to_jsonb(i) into v_issue from public.crashlytics_issues i where i.id = p_issue_id;
  if v_issue is null then
    raise exception 'crashlytics: no issue %', p_issue_id using errcode = 'P0002';
  end if;
  if p_crash_id is not null then
    select to_jsonb(c) into v_crash from public.crashlytics_crashes c where c.id = p_crash_id and c.issue_id = p_issue_id;
    if v_crash is null then
      raise exception 'crashlytics: no crash % in issue %', p_crash_id, p_issue_id using errcode = 'P0002';
    end if;
  else
    -- crashlytics_crashes_issue_id_occurred_at_idx, backwards.
    select to_jsonb(c) into v_crash
      from public.crashlytics_crashes c
     where c.issue_id = p_issue_id and c.occurred_at >= p_from and c.occurred_at < p_to
       and (p_platform is null or c.platform = p_platform)
       and (p_app_version is null or c.app_version = p_app_version)
     order by c.occurred_at desc, c.id desc
     limit 1;
  end if;
  return (
    with crashes as (
      -- crashlytics_crashes_issue_id_occurred_at_idx
      select c.install_id, c.app_version, c.model, c.os_version, c.platform, (c.occurred_at at time zone 'UTC')::date as day
        from public.crashlytics_crashes c
       where c.issue_id = p_issue_id and c.occurred_at >= p_from and c.occurred_at < p_to
         and (p_platform is null or c.platform = p_platform)
         and (p_app_version is null or c.app_version = p_app_version)
    )
    select jsonb_build_object(
             'issue', v_issue,
             'crashes', (select count(*) from crashes),
             'users', (select count(distinct c.install_id) from crashes c),
             'daily', (select jsonb_agg(jsonb_build_object('day', d.day, 'crashes', coalesce(n.crashes, 0)) order by d.day)
                         from public.crashlytics_days(p_from, p_to) d(day)
                         left join (select c.day, count(*) as crashes from crashes c group by c.day) n using (day)),
             'crash', v_crash,
             'github_repo', (select s.github_repo from public.crashlytics_settings s))
        || '{"versions": [], "devices": [], "os_versions": [], "platforms": []}'
        || coalesce((select jsonb_object_agg(b.key, b.items)
                       from (select b.key, jsonb_agg(jsonb_build_object('value', b.value, 'crashes', b.crashes) order by b.n) as items
                               from (select b.key, b.value, count(*) as crashes,
                                            row_number() over (partition by b.key order by count(*) desc, b.value) as n
                                       from crashes c,
                                            unnest(array['versions', 'devices', 'os_versions', 'platforms'],
                                                   array[c.app_version, c.model, c.os_version, c.platform]) as b(key, value)
                                      group by b.key, b.value) b
                              where b.n <= 10
                              group by b.key) b), '{}')
  );
end;
$$;

-- An issue's crashes in the range, newest first, without their traces (the
-- issue's page shows one whole with p_crash_id). P0002 for an issue that does
-- not exist.
-- {"total": 3, "crashes": [{"id": "…", "occurred_at": "…", "fatal": true, "kind": "dart", "exception_type": "StateError",
--   "message": "…", "app_version": "1.4.0", "app_build": "37", "platform": "android", "os_version": "…", "model": "…",
--   "install_id": "…", "session_id": "…", "user_id": null, "symbolicated": true}, ...]}
create or replace function public.crashlytics_dash_issue_crashes(p_issue_id bigint, p_from timestamptz, p_to timestamptz,
                                                                 p_platform text default null, p_app_version text default null,
                                                                 p_limit integer default 50, p_offset integer default 0)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  v_limit integer;
begin
  perform public.crashlytics_require_admin();
  perform public.crashlytics_check_range(p_from, p_to);
  v_limit := public.crashlytics_page_limit(p_limit, p_offset);
  if not exists (select from public.crashlytics_issues i where i.id = p_issue_id) then
    raise exception 'crashlytics: no issue %', p_issue_id using errcode = 'P0002';
  end if;
  return (
    with listed as (
      -- crashlytics_crashes_issue_id_occurred_at_idx. Only these columns: the
      -- traces are too big to sort.
      select jsonb_build_object('id', c.id, 'occurred_at', c.occurred_at, 'fatal', c.fatal, 'kind', c.kind,
                                'exception_type', c.exception_type, 'message', c.message, 'app_version', c.app_version,
                                'app_build', c.app_build, 'platform', c.platform, 'os_version', c.os_version,
                                'model', c.model, 'install_id', c.install_id, 'session_id', c.session_id,
                                'user_id', c.user_id, 'symbolicated', c.symbolicated_stack_trace is not null) as crash,
             row_number() over (order by c.occurred_at desc, c.id desc) as n
        from public.crashlytics_crashes c
       where c.issue_id = p_issue_id and c.occurred_at >= p_from and c.occurred_at < p_to
         and (p_platform is null or c.platform = p_platform)
         and (p_app_version is null or c.app_version = p_app_version)
    )
    select jsonb_build_object('total', count(*),
                              'crashes', coalesce(jsonb_agg(l.crash order by l.n)
                                                    filter (where l.n > p_offset and l.n - p_offset <= v_limit), '[]'))
      from listed l
  );
end;
$$;

-- Sets an issue's status (open, closed or muted; regressed is only ever set
-- by a new crash) and notes; null leaves either as it is, notes '' clears
-- them. closed_at is now() when the issue becomes closed and null when it
-- becomes open or muted. Nothing else changes: crash_count is
-- crashlytics_ingest's. Returns the issue's row; P0002 for one that does not
-- exist.
create or replace function public.crashlytics_dash_set_issue(p_issue_id bigint, p_status text default null,
                                                             p_notes text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  v_issue jsonb;
begin
  perform public.crashlytics_require_admin();
  if p_status is not null and p_status not in ('open', 'closed', 'muted') then
    raise exception 'crashlytics: invalid status' using errcode = '22023';
  elsif char_length(p_notes) > 10000 then
    raise exception 'crashlytics: notes longer than 10000 characters' using errcode = '22023';
  end if;
  update public.crashlytics_issues i
     set status = coalesce(p_status, i.status),
         closed_at = case when p_status is null or p_status = i.status then i.closed_at
                          when p_status = 'closed' then now()
                     end,
         notes = case when p_notes is null then i.notes else nullif(p_notes, '') end
   where i.id = p_issue_id
  returning to_jsonb(i) into v_issue;
  if v_issue is null then
    raise exception 'crashlytics: no issue %', p_issue_id using errcode = 'P0002';
  end if;
  return v_issue;
end;
$$;

-- The settings, for every admin to read: a secret never goes in here.
-- {"retention_days": 90, "max_calls_per_minute": 60, "source_url_template": null, "live_enabled": false}
create or replace function public.crashlytics_dash_settings()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  perform public.crashlytics_require_admin();
  return (select jsonb_build_object('retention_days', s.retention_days, 'max_calls_per_minute', s.max_calls_per_minute,
                                    'source_url_template', s.source_url_template, 'live_enabled', s.live_enabled)
            from public.crashlytics_settings s);
end;
$$;

-- Changes the settings p_settings has, and returns them all as
-- crashlytics_dash_settings does. Only source_url_template: retention_days
-- deletes data, max_calls_per_minute shapes ingest and live_enabled uses the
-- Realtime quota, so those are changed in SQL. '' clears it. 22023 for any other
-- key, and for a template that is not https, has no {path} or {line}, or has an
-- unknown placeholder.
create or replace function public.crashlytics_dash_set_settings(p_settings jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_key text;
  v_template text;
begin
  perform public.crashlytics_require_admin();
  if jsonb_typeof(p_settings) is distinct from 'object' then
    raise exception 'crashlytics: settings is not an object' using errcode = '22023';
  end if;
  select k into v_key from jsonb_object_keys(p_settings) k where k <> 'source_url_template' limit 1;
  if found then
    raise exception 'crashlytics: setting "%" cannot be changed here', v_key using errcode = '22023';
  end if;
  if p_settings ? 'source_url_template' then
    if jsonb_typeof(p_settings -> 'source_url_template') <> 'string' then
      raise exception 'crashlytics: source_url_template is not a string' using errcode = '22023';
    end if;
    -- Null, which passes every check below, when it is cleared.
    v_template := nullif(p_settings ->> 'source_url_template', '');
    if v_template !~ '^https://[^/?#{}[:space:]]+/' then
      raise exception 'crashlytics: source_url_template must start with https://, a host and /' using errcode = '22023';
    elsif char_length(v_template) > 2048 then
      raise exception 'crashlytics: source_url_template longer than 2048 characters' using errcode = '22023';
    elsif strpos(v_template, '{path}') = 0 or strpos(v_template, '{line}') = 0 then
      raise exception 'crashlytics: source_url_template needs {path} and {line}' using errcode = '22023';
    elsif regexp_replace(v_template, '\{(version|build|package|path|line|revision)\}', '', 'g') ~ '[{}]' then
      raise exception 'crashlytics: source_url_template takes only {version}, {build}, {package}, {path}, {line} and {revision}'
        using errcode = '22023';
    end if;
    update public.crashlytics_settings s set source_url_template = v_template where s.id;
  end if;
  return public.crashlytics_dash_settings();
end;
$$;

-- Marks the event p_name as a key event, or not (p_key false). 22023 for a
-- name no event can have.
-- {"key_events": ["purchase"]}
create or replace function public.crashlytics_dash_set_key_event(p_name text, p_key boolean)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_result jsonb;
begin
  perform public.crashlytics_require_admin();
  if (p_name ~ '^[A-Za-z][A-Za-z0-9_]{0,39}$') is not true then
    raise exception 'crashlytics: invalid event name' using errcode = '22023';
  elsif p_key is null then
    raise exception 'crashlytics: p_key is null' using errcode = '22023';
  end if;
  update public.crashlytics_settings s
     set key_events = array_remove(s.key_events, p_name) || case when p_key then array[p_name] else '{}' end
   where s.id
  returning jsonb_build_object('key_events', s.key_events) into v_result;
  return v_result;
end;
$$;

-- The alert targets, oldest first, and the 50 latest alerts. A target's url is
-- its scheme, host and last 4 characters, and has_headers says whether it has
-- any: neither is ever returned whole. status_code and error_msg are what
-- pg_net got for the alert, null when it has nothing (it keeps responses for
-- 6 hours). capped is the number of alerts of the last 24 hours that
-- max_alerts_per_hour held back, a velocity or trace one once however often it
-- was tried, and not when it was sent later; pg_net is false when it is not installed, and
-- threshold_job when no active job of pg_cron calls
-- crashlytics_threshold_alerts. An alert of a trace has a null issue_id, and the
-- trace and the percentile as its title.
-- {"pg_net": true, "threshold_job": true, "dashboard_url": null, "max_alerts_per_hour": 30, "capped": 0,
--  "targets": [{"id": 1, "name": "mobile team", "kind": "slack", "url": "https://hooks.slack.com/…x9Zk", "has_headers": false,
--               "events": ["new", "regressed", "velocity", "trace"], "fatal_only": false, "enabled": true}, ...],
--  "alerts": [{"id": 7, "issue_id": 42, "title": "cart.dart - CartPage.build", "target": "mobile team", "event": "new",
--              "status": "sent", "created_at": "2026-03-01T10:30:00+00:00", "status_code": 200, "error_msg": null}, ...]}
create or replace function public.crashlytics_dash_alert_targets()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  -- {"<alert id>": {"status_code": ..., "error_msg": ...}}
  v_responses jsonb := '{}';
  v_threshold_job boolean := false;
begin
  perform public.crashlytics_require_admin();
  if to_regclass('cron.job') is not null then
    -- By its command: the job may be one of their own, with another name.
    v_threshold_job := exists (select from cron.job j
                                where j.active and j.command like '%crashlytics_threshold_alerts%');
  end if;
  if to_regclass('net._http_response') is not null then
    -- created: pg_net's ids start over when its tables are emptied.
    select coalesce(jsonb_object_agg(a.id, jsonb_build_object('status_code', r.status_code, 'error_msg', r.error_msg)), '{}')
      into v_responses
      from (select * from public.crashlytics_alerts a order by a.id desc limit 50) a
      join net._http_response r on r.id = a.request_id and r.created >= a.created_at;
  end if;
  return (
    select jsonb_build_object(
             'pg_net', to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is not null,
             'threshold_job', v_threshold_job,
             'dashboard_url', s.dashboard_url,
             'max_alerts_per_hour', s.max_alerts_per_hour,
             -- A threshold alert is tried again: count it once, and not when it was sent after.
             'capped', (select count(distinct (a.target_id, a.event, a.issue_id, a.trace_alert_id,
                                               case when a.event in ('new', 'regressed') then a.id end))
                          from public.crashlytics_alerts a
                         where a.status = 'capped' and a.created_at > now() - interval '24 hours'
                           and not exists (select from public.crashlytics_alerts s
                                            where a.event in ('velocity', 'trace') and s.status = 'sent'
                                              and s.created_at >= a.created_at
                                              and s.target_id = a.target_id and s.event = a.event
                                              and s.issue_id is not distinct from a.issue_id
                                              and s.trace_alert_id is not distinct from a.trace_alert_id)),
             'targets', (select coalesce(jsonb_agg(jsonb_build_object(
                                  'id', t.id, 'name', t.name, 'kind', t.kind,
                                  'url', substring(t.url from '^https://[^/?]+') || '/…' || right(t.url, 4),
                                  'has_headers', t.headers <> '{}', 'events', t.events, 'fatal_only', t.fatal_only,
                                  'enabled', t.enabled) order by t.id), '[]')
                           from public.crashlytics_alert_targets t),
             'alerts', (select coalesce(jsonb_agg(jsonb_build_object(
                                 'id', a.id, 'issue_id', a.issue_id,
                                 'title', coalesce(i.title, concat(r.kind, ' ', r.name, ' p', r.percentile)),
                                 'target', t.name, 'event', a.event,
                                 'status', a.status, 'created_at', a.created_at, 'status_code', null, 'error_msg', null)
                                 || coalesce(v_responses -> a.id::text, '{}') order by a.id desc), '[]')
                          from (select * from public.crashlytics_alerts a order by a.id desc limit 50) a
                          left join public.crashlytics_issues i on i.id = a.issue_id
                          left join public.crashlytics_trace_alerts r on r.id = a.trace_alert_id
                          join public.crashlytics_alert_targets t on t.id = a.target_id))
      from public.crashlytics_settings s
  );
end;
$$;

-- Adds an alert target (p_id null: p_name, p_kind and p_url are required) or
-- changes the one of p_id, where null leaves a field as it is, so that nobody
-- has to read a url back to change the rest. The headers are kept only for
-- the host they were set for: a new one needs p_headers too ('{}' for none),
-- or any admin could have them sent to a server of theirs. Returns
-- {"id": 1}. 22023 for a field that is not valid, P0002 for a target that
-- does not exist.
create or replace function public.crashlytics_dash_set_alert_target(p_id bigint default null, p_name text default null,
                                                                     p_kind text default null, p_url text default null,
                                                                     p_headers jsonb default null, p_events text[] default null,
                                                                     p_fatal_only boolean default null,
                                                                     p_enabled boolean default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old public.crashlytics_alert_targets;
  v_new public.crashlytics_alert_targets;
begin
  perform public.crashlytics_require_admin();
  if p_id is not null then
    select * into v_old from public.crashlytics_alert_targets t where t.id = p_id for update;
    if not found then
      raise exception 'crashlytics: no alert target %', p_id using errcode = 'P0002';
    end if;
  end if;
  v_new.name := coalesce(p_name, v_old.name);
  v_new.kind := coalesce(p_kind, v_old.kind);
  v_new.url := coalesce(p_url, v_old.url);
  v_new.headers := coalesce(p_headers, v_old.headers, '{}');
  v_new.events := coalesce(p_events, v_old.events, '{new,regressed,velocity,trace}');
  v_new.fatal_only := coalesce(p_fatal_only, v_old.fatal_only, false);
  v_new.enabled := coalesce(p_enabled, v_old.enabled, true);

  if (char_length(v_new.name) between 1 and 100) is not true then
    raise exception 'crashlytics: a target needs a name of at most 100 characters' using errcode = '22023';
  elsif (v_new.kind in ('slack', 'discord', 'webhook')) is not true then
    raise exception 'crashlytics: invalid kind' using errcode = '22023';
  elsif public.crashlytics_alert_url_ok(v_new.kind, v_new.url) is not true then
    raise exception 'crashlytics: the URL must start with %', case v_new.kind
        when 'slack' then 'https://hooks.slack.com/'
        when 'discord' then 'https://discord.com/api/webhooks/'
        else 'https:// and a host name, not localhost or an IP address' end
      using errcode = '22023';
  elsif jsonb_typeof(v_new.headers) <> 'object'
        or not public.crashlytics_map_ok(v_new.headers, 20, '^[A-Za-z0-9_-]{1,100}$', '{string}', 4096) then
    raise exception 'crashlytics: headers must be an object of at most 20 names, each with a text value' using errcode = '22023';
  elsif (cardinality(v_new.events) > 0 and v_new.events <@ '{new,regressed,velocity,trace}') is not true then
    raise exception 'crashlytics: events must be one or more of new, regressed, velocity and trace' using errcode = '22023';
  elsif p_headers is null and v_old.headers <> '{}'
        and substring(v_new.url from '^https://[^/?]+') <> substring(v_old.url from '^https://[^/?]+') then
    raise exception 'crashlytics: the headers were set for another host, enter them again' using errcode = '22023';
  end if;

  if p_id is null then
    insert into public.crashlytics_alert_targets as t (name, kind, url, headers, events, fatal_only, enabled)
    values (v_new.name, v_new.kind, v_new.url, v_new.headers, v_new.events, v_new.fatal_only, v_new.enabled)
    returning t.id into v_new.id;
  else
    v_new.id := p_id;
    update public.crashlytics_alert_targets t
       set name = v_new.name, kind = v_new.kind, url = v_new.url, headers = v_new.headers, events = v_new.events,
           fatal_only = v_new.fatal_only, enabled = v_new.enabled
     where t.id = p_id;
  end if;
  return jsonb_build_object('id', v_new.id);
end;
$$;

-- Deletes an alert target and the alerts logged for it. Returns {"id": 1};
-- P0002 for one that does not exist.
create or replace function public.crashlytics_dash_delete_alert_target(p_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.crashlytics_require_admin();
  delete from public.crashlytics_alert_targets t where t.id = p_id;
  if not found then
    raise exception 'crashlytics: no alert target %', p_id using errcode = 'P0002';
  end if;
  return jsonb_build_object('id', p_id);
end;
$$;

-- Sends a sample alert, of an issue 0 that does not exist, to a target, also
-- a disabled one. It is not logged and does not count for
-- max_alerts_per_hour. Returns {"status": "sent"}, or "no_sender" without
-- pg_net; P0002 for a target that does not exist.
create or replace function public.crashlytics_dash_test_alert_target(p_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_target public.crashlytics_alert_targets;
  v_request bigint;
begin
  perform public.crashlytics_require_admin();
  select * into v_target from public.crashlytics_alert_targets t where t.id = p_id;
  if not found then
    raise exception 'crashlytics: no alert target %', p_id using errcode = 'P0002';
  end if;
  v_request := public.crashlytics_alert_send(v_target, public.crashlytics_alert_body(
    v_target.kind, 'new',
    jsonb_populate_record(null::public.crashlytics_issues,
      '{"id": 0, "title": "Test alert from the dashboard", "subtitle": "Nothing crashed.", "kind": "dart", "fatal": false,
        "status": "open", "first_version": "1.0.0", "last_version": "1.0.0", "crash_count": 1}'),
    jsonb_populate_record(null::public.crashlytics_crashes,
      jsonb_build_object('id', '00000000-0000-0000-0000-000000000000', 'platform', 'android', 'app_version', '1.0.0',
                         'app_build', '1', 'occurred_at', now())),
    (select s.dashboard_url from public.crashlytics_settings s)));
  return jsonb_build_object('status', case when v_request is null then 'no_sender' else 'sent' end);
end;
$$;

-- The Analytics page: the events in the range, how many, of how many users,
-- per day, and per name, the most frequent first. p_key_only lists the key
-- events alone, also those with no event in the range; the rest still counts
-- every event.
-- {"events": 7, "users": 3, "daily": [{"day": "2026-03-01", "events": 2, "users": 2}, ...],
--  "total": 2, "names": [{"name": "purchase", "events": 4, "users": 3, "key_event": true}, ...]}
-- The signature before p_key_only: replaced, not overloaded.
drop function if exists public.crashlytics_dash_events(timestamptz, timestamptz, text, text, integer, integer);
create or replace function public.crashlytics_dash_events(p_from timestamptz, p_to timestamptz,
                                                          p_platform text default null, p_app_version text default null,
                                                          p_limit integer default 50, p_offset integer default 0,
                                                          p_key_only boolean default false)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  v_limit integer;
begin
  perform public.crashlytics_require_admin();
  perform public.crashlytics_check_range(p_from, p_to);
  v_limit := public.crashlytics_page_limit(p_limit, p_offset);
  return (
    with events as (
      -- crashlytics_events_occurred_at_idx
      select e.name, e.install_id, (e.occurred_at at time zone 'UTC')::date as day
        from public.crashlytics_events e
       where e.occurred_at >= p_from and e.occurred_at < p_to
         and (p_platform is null or e.platform = p_platform)
         and (p_app_version is null or e.app_version = p_app_version)
    ), names as (
      select name, coalesce(e.events, 0) as events, coalesce(e.users, 0) as users, k.key_event is not null as key_event,
             row_number() over (order by coalesce(e.events, 0) desc, name) as n
        from (select e.name, count(*) as events, count(distinct e.install_id) as users from events e group by e.name) e
        full join (select distinct unnest(s.key_events) as name, true as key_event from public.crashlytics_settings s) k
             using (name)
       where case when p_key_only then k.key_event else e.events is not null end
    )
    select jsonb_build_object(
             'events', (select count(*) from events),
             'users', (select count(distinct e.install_id) from events e),
             'daily', (select jsonb_agg(jsonb_build_object('day', d.day, 'events', coalesce(x.events, 0),
                                                           'users', coalesce(x.users, 0)) order by d.day)
                         from public.crashlytics_days(p_from, p_to) d(day)
                         left join (select e.day, count(*) as events, count(distinct e.install_id) as users
                                      from events e group by e.day) x using (day)),
             'total', (select count(*) from names),
             'names', coalesce((select jsonb_agg(jsonb_build_object('name', n.name, 'events', n.events, 'users', n.users,
                                                                    'key_event', n.key_event)
                                                 order by n.n)
                                  from names n where n.n > p_offset and n.n - p_offset <= v_limit), '[]'))
  );
end;
$$;

-- One event name in the range: how many, of how many users, per day, and its
-- 25 most frequent parameters, each with its 10 most frequent values (as
-- sent: strings, numbers, booleans).
-- {"name": "purchase", "events": 4, "users": 3, "daily": [{"day": "2026-03-01", "events": 2, "users": 2}, ...],
--  "params": [{"key": "currency", "events": 4, "values": [{"value": "BRL", "events": 3}, ...]}, ...]}
create or replace function public.crashlytics_dash_event(p_name text, p_from timestamptz, p_to timestamptz,
                                                         p_platform text default null, p_app_version text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
begin
  perform public.crashlytics_require_admin();
  perform public.crashlytics_check_range(p_from, p_to);
  return (
    with events as (
      -- crashlytics_events_name_occurred_at_idx
      select e.install_id, e.params, (e.occurred_at at time zone 'UTC')::date as day
        from public.crashlytics_events e
       where e.name = p_name and e.occurred_at >= p_from and e.occurred_at < p_to
         and (p_platform is null or e.platform = p_platform)
         and (p_app_version is null or e.app_version = p_app_version)
    ), params as (
      select p.key, p.value from events e cross join lateral jsonb_each(e.params) p
    ), param_keys as (
      select p.key, count(*) as events, row_number() over (order by count(*) desc, p.key) as n
        from params p group by p.key
    ), vals as (
      select p.key, p.value, count(*) as events, row_number() over (partition by p.key order by count(*) desc, p.value) as n
        from params p group by p.key, p.value
    )
    select jsonb_build_object(
             'name', p_name,
             'events', (select count(*) from events),
             'users', (select count(distinct e.install_id) from events e),
             'daily', (select jsonb_agg(jsonb_build_object('day', d.day, 'events', coalesce(x.events, 0),
                                                           'users', coalesce(x.users, 0)) order by d.day)
                         from public.crashlytics_days(p_from, p_to) d(day)
                         left join (select e.day, count(*) as events, count(distinct e.install_id) as users
                                      from events e group by e.day) x using (day)),
             'params', coalesce((select jsonb_agg(jsonb_build_object(
                                          'key', k.key, 'events', k.events,
                                          'values', (select jsonb_agg(jsonb_build_object('value', v.value, 'events', v.events)
                                                                      order by v.n)
                                                       from vals v where v.key = k.key and v.n <= 10))
                                        order by k.n)
                                   from param_keys k where k.n <= 25), '[]'))
  );
end;
$$;

-- The installs active in the range (a session that started in it), and
-- their 25 most common user properties as they are now, each with its 10
-- most common values.
-- {"users": 3, "properties": [{"name": "plan", "users": 3, "values": [{"value": "pro", "users": 2}, ...]}, ...]}
create or replace function public.crashlytics_dash_user_properties(p_from timestamptz, p_to timestamptz,
                                                                   p_platform text default null,
                                                                   p_app_version text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
begin
  perform public.crashlytics_require_admin();
  perform public.crashlytics_check_range(p_from, p_to);
  return (
    with active as (
      -- crashlytics_sessions_started_at_idx
      select distinct s.install_id
        from public.crashlytics_sessions s
       where s.started_at >= p_from and s.started_at < p_to
         and (p_platform is null or s.platform = p_platform)
         and (p_app_version is null or s.app_version = p_app_version)
    ), props as (
      -- The installs by their key.
      select p.key, p.value
        from active a
        join public.crashlytics_installs i on i.install_id = a.install_id
       cross join lateral jsonb_each(i.properties) p
    ), names as (
      select p.key, count(*) as users, row_number() over (order by count(*) desc, p.key) as n
        from props p group by p.key
    ), vals as (
      select p.key, p.value, count(*) as users, row_number() over (partition by p.key order by count(*) desc, p.value) as n
        from props p group by p.key, p.value
    )
    select jsonb_build_object(
             'users', (select count(*) from active),
             'properties', coalesce((select jsonb_agg(jsonb_build_object(
                                              'name', k.key, 'users', k.users,
                                              'values', (select jsonb_agg(jsonb_build_object('value', v.value, 'users', v.users)
                                                                          order by v.n)
                                                           from vals v where v.key = k.key and v.n <= 10))
                                            order by k.n)
                                       from names k where k.n <= 25), '[]'))
  );
end;
$$;

-- The Performance page: per trace (kind and name) in the range, of p_kind
-- (custom, http, screen, app_start) or all, the most frequent first: count and
-- percentiles of duration_ms; errors (http only: no response, 4xx or 5xx);
-- the sums of the screen metrics frames_total, frames_slow and frames_frozen
-- (null for traces without them), as numeric: a double sum of values near
-- 1e308, which ingest lets in, would overflow (22003).
-- {"total": 4, "traces": [{"kind": "http", "name": "GET api.example.com/items/*", "count": 5,
--   "p50": 300, "p90": 460, "p95": 480, "errors": 2, "frames_total": null, "frames_slow": null, "frames_frozen": null}, ...]}
create or replace function public.crashlytics_dash_performance(p_from timestamptz, p_to timestamptz,
                                                               p_platform text default null, p_app_version text default null,
                                                               p_kind text default null,
                                                               p_limit integer default 50, p_offset integer default 0)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  v_limit integer;
begin
  perform public.crashlytics_require_admin();
  perform public.crashlytics_check_range(p_from, p_to);
  v_limit := public.crashlytics_page_limit(p_limit, p_offset);
  if p_kind is not null and p_kind not in ('custom', 'http', 'screen', 'app_start') then
    raise exception 'crashlytics: invalid kind' using errcode = '22023';
  end if;
  return (
    with traces as (
      -- crashlytics_traces_occurred_at_idx, or crashlytics_traces_kind_name_occurred_at_idx with p_kind.
      select t.kind, t.name, count(*) as count,
             percentile_cont(array[0.5, 0.9, 0.95]) within group (order by t.duration_ms) as p,
             case when t.kind = 'http' then count(*) filter (where t.attributes ->> 'status' ~ '^(0|[45][0-9][0-9])$') end
               as errors,
             sum((t.metrics ->> 'frames_total')::numeric) as frames_total,
             sum((t.metrics ->> 'frames_slow')::numeric) as frames_slow,
             sum((t.metrics ->> 'frames_frozen')::numeric) as frames_frozen,
             row_number() over (order by count(*) desc, t.kind, t.name) as n
        from public.crashlytics_traces t
       where t.occurred_at >= p_from and t.occurred_at < p_to
         and (p_kind is null or t.kind = p_kind)
         and (p_platform is null or t.platform = p_platform)
         and (p_app_version is null or t.app_version = p_app_version)
       group by t.kind, t.name
    )
    select jsonb_build_object(
             'total', count(*),
             'traces', coalesce(jsonb_agg(jsonb_build_object('kind', t.kind, 'name', t.name, 'count', t.count,
                                                             'errors', t.errors, 'frames_total', t.frames_total,
                                                             'frames_slow', t.frames_slow, 'frames_frozen', t.frames_frozen)
                                            || public.crashlytics_percentiles(t.p)
                                          order by t.n) filter (where t.n > p_offset and t.n - p_offset <= v_limit), '[]'))
      from traces t
  );
end;
$$;

-- One trace in the range: count and percentiles of duration_ms, overall, per
-- day and for its 10 most frequent app versions; its 16 most frequent
-- attributes with their 10 most frequent values; its 32 most frequent
-- metrics, each with count, sum (numeric, as above) and percentiles.
-- {"kind": "http", "name": "…", "count": 5, "p50": 300, "p90": 460, "p95": 480,
--  "daily": [{"day": "2026-03-01", "count": 2, "p50": 200, "p90": 280, "p95": 290}, ...],
--  "versions": [{"value": "1.4.0", "count": 4, "p50": …, "p90": …, "p95": …}, ...],
--  "attributes": [{"key": "status", "count": 5, "values": [{"value": "200", "count": 3}, ...]}, ...],
--  "metrics": [{"key": "response_bytes", "count": 4, "sum": 11000, "p50": …, "p90": …, "p95": …}, ...]}
create or replace function public.crashlytics_dash_trace(p_kind text, p_name text, p_from timestamptz, p_to timestamptz,
                                                         p_platform text default null, p_app_version text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
begin
  perform public.crashlytics_require_admin();
  perform public.crashlytics_check_range(p_from, p_to);
  return (
    with traces as (
      -- crashlytics_traces_kind_name_occurred_at_idx
      select t.duration_ms, t.app_version, t.attributes, t.metrics, (t.occurred_at at time zone 'UTC')::date as day
        from public.crashlytics_traces t
       where t.kind = p_kind and t.name = p_name and t.occurred_at >= p_from and t.occurred_at < p_to
         and (p_platform is null or t.platform = p_platform)
         and (p_app_version is null or t.app_version = p_app_version)
    ), attributes as (
      select a.key, a.value from traces t cross join lateral jsonb_each(t.attributes) a
    ), attribute_keys as (
      select a.key, count(*) as count, row_number() over (order by count(*) desc, a.key) as n
        from attributes a group by a.key
    ), attribute_values as (
      select a.key, a.value, count(*) as count, row_number() over (partition by a.key order by count(*) desc, a.value) as n
        from attributes a group by a.key, a.value
    )
    select jsonb_build_object('kind', p_kind, 'name', p_name, 'count', count(*))
        || public.crashlytics_percentiles(percentile_cont(array[0.5, 0.9, 0.95]) within group (order by t.duration_ms))
        || jsonb_build_object(
             'daily', (select jsonb_agg(jsonb_build_object('day', d.day, 'count', coalesce(x.count, 0))
                                          || public.crashlytics_percentiles(x.p) order by d.day)
                         from public.crashlytics_days(p_from, p_to) d(day)
                         left join (select t.day, count(*) as count,
                                           percentile_cont(array[0.5, 0.9, 0.95]) within group (order by t.duration_ms) as p
                                      from traces t group by t.day) x using (day)),
             'versions', coalesce((select jsonb_agg(jsonb_build_object('value', v.app_version, 'count', v.count)
                                                      || public.crashlytics_percentiles(v.p) order by v.n)
                                     from (select t.app_version, count(*) as count,
                                                  percentile_cont(array[0.5, 0.9, 0.95]) within group (order by t.duration_ms) as p,
                                                  row_number() over (order by count(*) desc, t.app_version) as n
                                             from traces t group by t.app_version) v
                                    where v.n <= 10), '[]'),
             'attributes', coalesce((select jsonb_agg(jsonb_build_object(
                                              'key', k.key, 'count', k.count,
                                              'values', (select jsonb_agg(jsonb_build_object('value', v.value, 'count', v.count)
                                                                          order by v.n)
                                                           from attribute_values v where v.key = k.key and v.n <= 10))
                                            order by k.n)
                                       from attribute_keys k where k.n <= 16), '[]'),
             'metrics', coalesce((select jsonb_agg(jsonb_build_object('key', m.key, 'count', m.count, 'sum', m.sum)
                                                     || public.crashlytics_percentiles(m.p) order by m.n)
                                    from (select m.key, count(*) as count, sum(m.value::numeric) as sum,
                                                 percentile_cont(array[0.5, 0.9, 0.95])
                                                   within group (order by m.value::double precision) as p,
                                                 row_number() over (order by count(*) desc, m.key) as n
                                            from traces t cross join lateral jsonb_each_text(t.metrics) m
                                           group by m.key) m
                                   where m.n <= 32), '[]'))
      from traces t
  );
end;
$$;

-- Views for Supabase Studio, per UTC day, platform and app version (a row's
-- own): each has the numbers crashlytics_dash_* give for a one-day range with
-- those filters. They read every row of their tables: filter on day in your
-- query, and keep retention_days modest. security_invoker, and only
-- service_role (and postgres, their owner) may read them.

-- Users had a session that started that day; crash-free ones had no fatal
-- crash that day.
create or replace view public.crashlytics_crash_free_daily
with (security_invoker = true)
as
select x.day, x.platform, x.app_version,
       count(*) as users,
       count(*) filter (where not x.fatal) as crash_free_users,
       round((count(*) filter (where not x.fatal))::numeric / count(*), 6) as crash_free_users_rate,
       sum(x.sessions) as sessions,
       sum(x.crash_free_sessions) as crash_free_sessions,
       round(sum(x.crash_free_sessions) / sum(x.sessions), 6) as crash_free_sessions_rate
  from (select r.day, r.platform, r.app_version, r.install_id,
               count(*) filter (where r.session) as sessions,
               count(*) filter (where r.session and not r.crashed) as crash_free_sessions,
               bool_or(not r.session) as fatal
          from (select (s.started_at at time zone 'UTC')::date as day, s.platform, s.app_version, s.install_id,
                       true as session, s.crashed
                  from public.crashlytics_sessions s
                union all
                select (c.occurred_at at time zone 'UTC')::date, c.platform, c.app_version, c.install_id, false, true
                  from public.crashlytics_crashes c
                 where c.fatal) r
         group by r.day, r.platform, r.app_version, r.install_id) x
 where x.sessions > 0
 group by x.day, x.platform, x.app_version;

-- Every issue, as crashlytics_dash_issues sorts them by crashes over a range
-- that holds all of them.
create or replace view public.crashlytics_top_issues
with (security_invoker = true)
as
select i.id, i.title, i.subtitle, i.kind, i.fatal, i.status, i.crash_count as crashes,
       (select count(distinct c.install_id) from public.crashlytics_crashes c where c.issue_id = i.id) as users,
       i.first_seen_at, i.last_seen_at, i.first_version, i.last_version
  from public.crashlytics_issues i
 order by crashes desc, users desc, i.last_seen_at desc, i.id desc;

-- Installs with a session that started that day.
create or replace view public.crashlytics_dau
with (security_invoker = true)
as
select (s.started_at at time zone 'UTC')::date as day, s.platform, s.app_version,
       count(distinct s.install_id) as active_users
  from public.crashlytics_sessions s
 group by 1, 2, 3;

create or replace view public.crashlytics_event_counts_daily
with (security_invoker = true)
as
select (e.occurred_at at time zone 'UTC')::date as day, e.name, e.platform, e.app_version,
       count(*) as events, count(distinct e.install_id) as users
  from public.crashlytics_events e
 group by 1, 2, 3, 4;

create or replace view public.crashlytics_trace_percentiles_daily
with (security_invoker = true)
as
select x.day, x.kind, x.name, x.platform, x.app_version, x.count,
       round(x.p[1]::numeric, 3) as p50, round(x.p[2]::numeric, 3) as p90, round(x.p[3]::numeric, 3) as p95
  from (select (t.occurred_at at time zone 'UTC')::date as day, t.kind, t.name, t.platform, t.app_version, count(*) as count,
               percentile_cont(array[0.5, 0.9, 0.95]) within group (order by t.duration_ms) as p
          from public.crashlytics_traces t
         group by 1, 2, 3, 4, 5) x;

-- As above: revoked from everyone first, then given back. The helpers run
-- inside the dash functions, as their owner.
revoke all on function
  public.crashlytics_require_admin(),
  public.crashlytics_check_range(timestamptz, timestamptz),
  public.crashlytics_page_limit(integer, integer),
  public.crashlytics_days(timestamptz, timestamptz),
  public.crashlytics_percentiles(double precision[]),
  public.crashlytics_dash_overview(timestamptz, timestamptz, text, text),
  public.crashlytics_dash_issues(timestamptz, timestamptz, text, text, text, text, integer, integer, text),
  public.crashlytics_dash_issue(bigint, timestamptz, timestamptz, text, text, uuid),
  public.crashlytics_dash_issue_crashes(bigint, timestamptz, timestamptz, text, text, integer, integer),
  public.crashlytics_dash_set_issue(bigint, text, text),
  public.crashlytics_dash_settings(),
  public.crashlytics_dash_set_settings(jsonb),
  public.crashlytics_dash_set_key_event(text, boolean),
  public.crashlytics_dash_alert_targets(),
  public.crashlytics_dash_set_alert_target(bigint, text, text, text, jsonb, text[], boolean, boolean),
  public.crashlytics_dash_delete_alert_target(bigint),
  public.crashlytics_dash_test_alert_target(bigint),
  public.crashlytics_dash_events(timestamptz, timestamptz, text, text, integer, integer, boolean),
  public.crashlytics_dash_event(text, timestamptz, timestamptz, text, text),
  public.crashlytics_dash_user_properties(timestamptz, timestamptz, text, text),
  public.crashlytics_dash_performance(timestamptz, timestamptz, text, text, text, integer, integer),
  public.crashlytics_dash_trace(text, text, timestamptz, timestamptz, text, text)
  from public, anon, authenticated, service_role;
grant execute on function
  public.crashlytics_dash_overview(timestamptz, timestamptz, text, text),
  public.crashlytics_dash_issues(timestamptz, timestamptz, text, text, text, text, integer, integer, text),
  public.crashlytics_dash_issue(bigint, timestamptz, timestamptz, text, text, uuid),
  public.crashlytics_dash_issue_crashes(bigint, timestamptz, timestamptz, text, text, integer, integer),
  public.crashlytics_dash_set_issue(bigint, text, text),
  public.crashlytics_dash_settings(),
  public.crashlytics_dash_set_settings(jsonb),
  public.crashlytics_dash_set_key_event(text, boolean),
  public.crashlytics_dash_alert_targets(),
  public.crashlytics_dash_set_alert_target(bigint, text, text, text, jsonb, text[], boolean, boolean),
  public.crashlytics_dash_delete_alert_target(bigint),
  public.crashlytics_dash_test_alert_target(bigint),
  public.crashlytics_dash_events(timestamptz, timestamptz, text, text, integer, integer, boolean),
  public.crashlytics_dash_event(text, timestamptz, timestamptz, text, text),
  public.crashlytics_dash_user_properties(timestamptz, timestamptz, text, text),
  public.crashlytics_dash_performance(timestamptz, timestamptz, text, text, text, integer, integer),
  public.crashlytics_dash_trace(text, text, timestamptz, timestamptz, text, text)
  to authenticated;

-- A view in public is in the API unless revoked.
revoke all on table
  public.crashlytics_crash_free_daily, public.crashlytics_top_issues, public.crashlytics_dau,
  public.crashlytics_event_counts_daily, public.crashlytics_trace_percentiles_daily
  from public, anon, authenticated, service_role;
grant select on table
  public.crashlytics_crash_free_daily, public.crashlytics_top_issues, public.crashlytics_dau,
  public.crashlytics_event_counts_daily, public.crashlytics_trace_percentiles_daily
  to service_role;

commit;
