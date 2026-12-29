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
-- Symbolication: `dart run supabase_crashlytics:symbolize`, with the service
-- role key, reads crashlytics_unsymbolicated() and hands each readable trace
-- to crashlytics_symbolicate(), which moves the crash to the issue of its new
-- fingerprint.
--
-- Retention: crashlytics_prune() deletes the installs not seen for
-- retention_days (default 90), the events, traces, sessions and crashes older
-- than that, then the issues left with no crash. Where pg_cron exists this
-- script schedules it daily as the job 'crashlytics_prune'; elsewhere call it
-- yourself.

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

-- The events that count as a conversion.
alter table public.crashlytics_settings
  add column if not exists key_events text[] not null default '{}';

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
    else
      v_props := v_props || jsonb_build_object(r.name, r.value);
      v_accepted := v_accepted + 1;
    end if;
  end loop;

  -- Sessions. The app sends a session again each time it is seen, so a batch
  -- may hold it more than once: the latest wins. Never another install's.
  insert into public.crashlytics_sessions as s
         (id, install_id, started_at, last_seen_at, app_version, app_build, platform, user_id, crashed)
  select x.id, v_install, x.started_at, greatest(x.started_at, x.last_seen_at), x.app ->> 'version', x.app ->> 'build',
         v_device ->> 'platform', x.user_id,
         -- Its fatal crash may have come first, in this batch or an earlier one.
         exists (select from public.crashlytics_crashes c
                  where c.session_id = x.id and c.fatal and c.install_id = v_install)
    from (select distinct on (id)
                 (i.e ->> 'id')::uuid as id,
                 public.crashlytics_at(i.e -> 'at') as started_at,
                 public.crashlytics_at(i.e -> 'last_seen_at') as last_seen_at,
                 i.e ->> 'user_id' as user_id,
                 case when jsonb_typeof(i.e -> 'app') = 'object' then i.e -> 'app' else v_app end as app
            from jsonb_array_elements(v_items) with ordinality as i(e, n)
           where v_ok[i.n::int] and i.e -> 'type' = '"session"'
           order by id, last_seen_at desc, i.n desc) x
   order by x.id
  on conflict (id) do update
     set last_seen_at = excluded.last_seen_at, user_id = excluded.user_id, crashed = s.crashed or excluded.crashed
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
-- crashes older than that, then the issues left with no crash. An issue keeps
-- its first and last seen: they say when, not how many.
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
  public.crashlytics_prune()
  to service_role;

-- =============================================================================
-- Scheduled pruning
-- =============================================================================

-- Only where pg_cron is installed: plain Postgres has no cron schema. Run this
-- script again after enabling it. The job has a fixed name and is replaced,
-- so running the script again never makes a second one.
do $install$
begin
  if to_regclass('cron.job') is null
     or to_regprocedure('cron.schedule(text,text,text)') is null
     or to_regprocedure('cron.unschedule(bigint)') is null then
    return;
  end if;

  perform cron.unschedule(jobid) from cron.job where jobname = 'crashlytics_prune';
  perform cron.schedule('crashlytics_prune', '17 3 * * *', 'select public.crashlytics_prune()');
end
$install$;

-- =============================================================================
-- Dashboard
-- =============================================================================

-- What example/dashboard reads, for the signed-in users in crashlytics_admins;
-- anyone else gets 42501. Each crashlytics_dash_* function but
-- crashlytics_dash_set_issue, _settings, _set_settings and _set_key_event takes
-- a range [p_from, p_to) of at most 400 days (22023 otherwise) and the optional
-- filters p_platform and p_app_version, which every row matches by its own
-- platform and app version. Users are installs. Days are UTC days, and a
-- daily series has an entry for every day the range touches. Lists take
-- p_limit (capped at 200) and p_offset, and "total" is their length before
-- paging. Each comment names the index its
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
      select s.install_id, s.crashed, (s.started_at at time zone 'UTC')::date as day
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
-- {"retention_days": 90, "max_calls_per_minute": 60, "source_url_template": null}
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
                                    'source_url_template', s.source_url_template)
            from public.crashlytics_settings s);
end;
$$;

-- Changes the settings p_settings has, and returns them all as
-- crashlytics_dash_settings does. Only source_url_template: retention_days
-- deletes data and max_calls_per_minute shapes ingest, so those two are
-- changed in SQL. '' clears it. 22023 for any other key, and for a template
-- that is not https, has no {path} or {line}, or has an unknown placeholder.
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
