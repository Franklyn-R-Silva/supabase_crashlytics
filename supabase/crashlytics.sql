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
-- Settings, one row:
--   update crashlytics_settings set retention_days = 30, max_calls_per_minute = 120;
--
-- Symbolication: `dart run supabase_crashlytics:symbolize`, with the service
-- role key, reads crashlytics_unsymbolicated() and hands each readable trace
-- to crashlytics_symbolicate(), which moves the crash to the issue of its new
-- fingerprint.
--
-- Retention: crashlytics_prune() deletes the events, traces, sessions and
-- crashes older than retention_days (default 90), then the issues left with
-- no crash. Where pg_cron exists this script schedules it daily as the job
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
create index if not exists crashlytics_crashes_issue_id_occurred_at_idx on public.crashlytics_crashes (issue_id, occurred_at);
create index if not exists crashlytics_crashes_occurred_at_idx on public.crashlytics_crashes (occurred_at);
-- For marking a session crashed when its row arrives after its fatal crash.
create index if not exists crashlytics_crashes_fatal_session_id_idx on public.crashlytics_crashes (session_id) where fatal;
create index if not exists crashlytics_crashes_unsymbolicated_idx on public.crashlytics_crashes (occurred_at)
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
revoke all on table
  public.crashlytics_settings, public.crashlytics_installs, public.crashlytics_sessions, public.crashlytics_events,
  public.crashlytics_issues, public.crashlytics_crashes, public.crashlytics_traces, public.crashlytics_admins
  from public, anon, authenticated, service_role;
revoke all on sequence public.crashlytics_issues_id_seq from public, anon, authenticated, service_role;
grant select on table
  public.crashlytics_settings, public.crashlytics_installs, public.crashlytics_sessions, public.crashlytics_events,
  public.crashlytics_issues, public.crashlytics_crashes, public.crashlytics_traces, public.crashlytics_admins
  to service_role;

-- =============================================================================
-- Validation
-- =============================================================================

-- These never raise, whatever JSON they get: an item that fails one is
-- skipped and reported, and the rest of its batch is stored. Types are
-- checked, never cast: a number where a string belongs is refused.

create or replace function public.crashlytics_is_uuid(p_value jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select coalesce(jsonb_typeof(p_value) = 'string'
                  and p_value #>> '{}' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', false)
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
create or replace function public.crashlytics_at(p_value jsonb)
returns timestamptz
language sql
stable
set search_path = ''
as $$
  select case
    when m is null then null
    -- Checked before the cast, which raises on them.
    when m[1]::int = 0 or m[2]::int not between 1 and 12 or m[4]::int > 23 or m[5]::int > 59 or m[6]::int > 59 then null
    when m[3]::int not between 1 and extract(day from make_date(m[1]::int, m[2]::int, 1) + interval '1 month - 1 day') then null
    when (p_value #>> '{}')::timestamptz > now() + interval '24 hours' then now()
    else (p_value #>> '{}')::timestamptz
  end
    from (select case when jsonb_typeof(p_value) = 'string'
                      then regexp_match(p_value #>> '{}',
                                        '^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.\d{1,9})?(?:Z|[+-](?:0\d|1[0-4])(?::?[0-5]\d)?)$')
                 end as m) x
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

-- At most 256 frames, each an object whose known fields have their type.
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

-- An app object: version, build and package, each a string or null.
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
    else coalesce(p_device ->> 'platform', '') in ('android', 'ios', 'web', 'macos', 'windows', 'linux')
     and public.crashlytics_str_ok(p_device -> 'os_version', 256)
     and public.crashlytics_str_ok(p_device -> 'model', 256)
     and public.crashlytics_str_ok(p_device -> 'manufacturer', 256)
     and public.crashlytics_str_ok(p_device -> 'locale', 256)
  end
$$;

-- Why crashlytics_ingest skips an item, or null when it is valid. The reason
-- names the field: 'at', 'event name', 'crash stack_trace', ...
-- case, not and/or: Postgres may evaluate either side of an or first, and the
-- casts raise on what the earlier branches keep out.
create or replace function public.crashlytics_item_error(p_item jsonb)
returns text
language sql
stable
set search_path = ''
as $$
  select case
    when jsonb_typeof(p_item) is distinct from 'object' then 'not an object'
    when coalesce(p_item ->> 'type', '') not in ('session', 'event', 'user_property', 'crash', 'trace') then 'type'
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
      when jsonb_typeof(p_item -> 'name') is distinct from 'string'
           or p_item ->> 'name' !~ '^[A-Za-z][A-Za-z0-9_]{0,39}$' then 'event name'
      when not public.crashlytics_map_ok(p_item -> 'params', 25, '^[A-Za-z][A-Za-z0-9_]{0,39}$',
                                         '{string,number,boolean}', 100) then 'event params'
    end

    when p_item ->> 'type' = 'user_property' then case
      when jsonb_typeof(p_item -> 'name') is distinct from 'string'
           or p_item ->> 'name' !~ '^[A-Za-z][A-Za-z0-9_]{0,23}$' then 'user_property name'
      -- Present: a null value removes the property, a missing one is a bug.
      when not p_item ? 'value' or not public.crashlytics_str_ok(p_item -> 'value', 36) then 'user_property value'
    end

    -- Sizes in KiB are bytes of UTF-8; a null octet_length passes.
    when p_item ->> 'type' = 'crash' then case
      when jsonb_typeof(p_item -> 'fatal') is distinct from 'boolean' then 'crash fatal'
      when jsonb_typeof(p_item -> 'kind') is distinct from 'string'
           or p_item ->> 'kind' not in ('dart', 'flutter', 'jvm', 'nsexception', 'signal', 'anr') then 'crash kind'
      when jsonb_typeof(p_item -> 'exception_type') is distinct from 'string' then 'crash exception_type'
      when coalesce(jsonb_typeof(p_item -> 'message'), 'null') not in ('string', 'null')
           or octet_length(p_item ->> 'message') > 4096 then 'crash message'
      when coalesce(jsonb_typeof(p_item -> 'reason'), 'null') not in ('string', 'null')
           or octet_length(p_item ->> 'reason') > 4096 then 'crash reason'
      when coalesce(jsonb_typeof(p_item -> 'stack_trace'), 'null') not in ('string', 'null')
           or octet_length(p_item ->> 'stack_trace') > 131072 then 'crash stack_trace'
      when not public.crashlytics_frames_ok(p_item -> 'frames') then 'crash frames'
      when jsonb_typeof(p_item -> 'fingerprint') is distinct from 'string'
           or p_item ->> 'fingerprint' !~ '^[0-9a-f]{64}$' then 'crash fingerprint'
      when jsonb_typeof(p_item -> 'title') is distinct from 'string' then 'crash title'
      when not public.crashlytics_str_ok(p_item -> 'subtitle', 200) then 'crash subtitle'
      when coalesce(jsonb_typeof(p_item -> 'obfuscated'), 'null') not in ('boolean', 'null') then 'crash obfuscated'
      when coalesce(jsonb_typeof(p_item -> 'build_id'), 'null') not in ('string', 'null') then 'crash build_id'
      when not public.crashlytics_map_ok(p_item -> 'keys', 64, '^.{0,64}$', '{string,number,boolean}', 1024) then 'crash keys'
      when coalesce(jsonb_typeof(p_item -> 'logs'), 'null') = 'null' then null
      when jsonb_typeof(p_item -> 'logs') <> 'array' then 'crash logs'
      when jsonb_array_length(p_item -> 'logs') > 64 then 'crash logs'
      when exists (select from jsonb_array_elements(p_item -> 'logs') l
                    where case
                      when jsonb_typeof(l) <> 'object' then true
                      else jsonb_typeof(l -> 'message') is distinct from 'string'
                        or char_length(l ->> 'message') > 1024
                        or public.crashlytics_at(l -> 'at') is null
                    end) then 'crash logs'
    end

    when p_item ->> 'type' = 'trace' then case
      when jsonb_typeof(p_item -> 'kind') is distinct from 'string'
           or p_item ->> 'kind' not in ('custom', 'http', 'screen', 'app_start') then 'trace kind'
      when jsonb_typeof(p_item -> 'name') is distinct from 'string'
           or char_length(p_item ->> 'name') > 100 then 'trace name'
      when not public.crashlytics_number_ok(p_item -> 'duration_ms') then 'trace duration_ms'
      when (p_item ->> 'duration_ms')::numeric < 0 then 'trace duration_ms'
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
  elsif octet_length(p_batch::text) > 1048576 then
    raise exception 'crashlytics: batch larger than 1 MiB' using errcode = '22023';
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
            where v_ok[i.n::int] and i.e ->> 'type' = 'user_property'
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
           where v_ok[i.n::int] and i.e ->> 'type' = 'session'
           order by id, last_seen_at desc, i.n desc) x
   order by x.id
  on conflict (id) do update
     set last_seen_at = excluded.last_seen_at, user_id = excluded.user_id, crashed = s.crashed or excluded.crashed
   where s.install_id = excluded.install_id and s.last_seen_at < excluded.last_seen_at;
  get diagnostics v_count = row_count;
  v_accepted := v_accepted + v_count;

  insert into public.crashlytics_events (id, install_id, session_id, name, params, user_id, app_version, platform, occurred_at)
  select (i.e ->> 'id')::uuid, v_install, (i.e ->> 'session_id')::uuid, i.e ->> 'name',
         coalesce(nullif(i.e -> 'params', 'null'), '{}'), i.e ->> 'user_id',
         (case when jsonb_typeof(i.e -> 'app') = 'object' then i.e -> 'app' else v_app end) ->> 'version',
         v_device ->> 'platform', public.crashlytics_at(i.e -> 'at')
    from jsonb_array_elements(v_items) with ordinality as i(e, n)
   where v_ok[i.n::int] and i.e ->> 'type' = 'event'
  on conflict (id) do nothing;
  get diagnostics v_count = row_count;
  v_accepted := v_accepted + v_count;

  insert into public.crashlytics_traces
         (id, install_id, session_id, kind, name, duration_ms, attributes, metrics, app_version, platform, occurred_at)
  select (i.e ->> 'id')::uuid, v_install, (i.e ->> 'session_id')::uuid, i.e ->> 'kind', i.e ->> 'name',
         (i.e ->> 'duration_ms')::double precision,
         coalesce(nullif(i.e -> 'attributes', 'null'), '{}'), coalesce(nullif(i.e -> 'metrics', 'null'), '{}'),
         (case when jsonb_typeof(i.e -> 'app') = 'object' then i.e -> 'app' else v_app end) ->> 'version',
         v_device ->> 'platform', public.crashlytics_at(i.e -> 'at')
    from jsonb_array_elements(v_items) with ordinality as i(e, n)
   where v_ok[i.n::int] and i.e ->> 'type' = 'trace'
  on conflict (id) do nothing;
  get diagnostics v_count = row_count;
  v_accepted := v_accepted + v_count;

  -- Crashes. First the issue of each fingerprint, made with no crashes if it
  -- is new, and locked in fingerprint order, the order crashlytics_prune and
  -- crashlytics_symbolicate lock them in, so that none of them deadlock.
  with crashes as (
    select i.e ->> 'fingerprint' as fingerprint, i.e ->> 'title' as title, i.e ->> 'subtitle' as subtitle,
           i.e ->> 'kind' as kind, public.crashlytics_at(i.e -> 'at') as at, i.n,
           (case when jsonb_typeof(i.e -> 'app') = 'object' then i.e -> 'app' else v_app end) ->> 'version' as version
      from jsonb_array_elements(v_items) with ordinality as i(e, n)
     where v_ok[i.n::int] and i.e ->> 'type' = 'crash'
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
            app_version, app_build, platform, os_version, model, occurred_at)
    select (c.e ->> 'id')::uuid, (v_issues ->> (c.e ->> 'fingerprint'))::bigint, v_install,
           (c.e ->> 'session_id')::uuid, c.e ->> 'user_id', (c.e ->> 'fatal')::boolean, c.e ->> 'kind',
           c.e ->> 'exception_type', c.e ->> 'message', c.e ->> 'reason', c.e ->> 'stack_trace',
           coalesce(nullif(c.e -> 'frames', 'null'), '[]'), c.e ->> 'fingerprint', c.e ->> 'title', c.e ->> 'subtitle',
           coalesce((c.e ->> 'obfuscated')::boolean, false), c.e ->> 'build_id',
           coalesce(nullif(c.e -> 'keys', 'null'), '{}'), coalesce(nullif(c.e -> 'logs', 'null'), '[]'),
           c.app ->> 'version', c.app ->> 'build', v_device ->> 'platform', v_device ->> 'os_version',
           v_device ->> 'model', public.crashlytics_at(c.e -> 'at')
      from (select i.e, case when jsonb_typeof(i.e -> 'app') = 'object' then i.e -> 'app' else v_app end as app
              from jsonb_array_elements(v_items) with ordinality as i(e, n)
             where v_ok[i.n::int] and i.e ->> 'type' = 'crash') c
    on conflict (id) do nothing
    returning issue_id, session_id, fatal, occurred_at, app_version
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
           status = case when s.status = 'closed' then 'regressed' else s.status end
      from counted c
     where s.id = c.issue_id
  ), marked as (
    -- A session that arrives later is marked when it is inserted, above.
    update public.crashlytics_sessions s
       set crashed = true
     where s.id in (select a.session_id from added a where a.fatal)
       and s.install_id = v_install
       and not s.crashed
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

-- The crashes whose frames have no symbols yet, oldest first, of one build
-- (build_id) or of all. For the symbolize command, with the service role key.
create or replace function public.crashlytics_unsymbolicated(p_build_id text default null, p_limit integer default 100)
returns setof public.crashlytics_crashes
language sql
stable
set search_path = ''
as $$
  select c.*
    from public.crashlytics_crashes c
   where c.obfuscated and c.symbolicated_stack_trace is null
     and (p_build_id is null or c.build_id = p_build_id)
   order by c.occurred_at, c.id
   limit p_limit
$$;

-- Stores the readable trace of a crash with its frames, fingerprint, title
-- and subtitle recomputed from it, and moves the crash to the issue of that
-- fingerprint, made if new. The old issue counts one crash less and is
-- deleted when it has none left. Returns the crash's issue. Running it again
-- with the same arguments changes nothing more.
create or replace function public.crashlytics_symbolicate(p_crash_id uuid, p_stack_trace text, p_frames jsonb,
                                                          p_fingerprint text, p_title text, p_subtitle text)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_crash public.crashlytics_crashes;
  v_issue bigint;
begin
  if p_stack_trace is null then
    raise exception 'crashlytics: no stack_trace' using errcode = '22023';
  elsif jsonb_typeof(p_frames) is distinct from 'array' or not public.crashlytics_frames_ok(p_frames) then
    raise exception 'crashlytics: invalid frames' using errcode = '22023';
  elsif p_fingerprint is null or p_fingerprint !~ '^[0-9a-f]{64}$' then
    raise exception 'crashlytics: invalid fingerprint' using errcode = '22023';
  elsif p_title is null then
    raise exception 'crashlytics: no title' using errcode = '22023';
  elsif char_length(p_subtitle) > 200 then
    raise exception 'crashlytics: subtitle longer than 200 characters' using errcode = '22023';
  end if;

  select * into v_crash from public.crashlytics_crashes c where c.id = p_crash_id for update;
  if not found then
    raise exception 'crashlytics: no crash %', p_crash_id using errcode = 'P0002';
  end if;

  -- In fingerprint order, as crashlytics_ingest locks them.
  perform 1 from public.crashlytics_issues s
   where s.id = v_crash.issue_id or s.fingerprint = p_fingerprint
   order by s.fingerprint
     for update;
  insert into public.crashlytics_issues as s
         (fingerprint, title, subtitle, kind, first_seen_at, last_seen_at, first_version, last_version)
  values (p_fingerprint, p_title, p_subtitle, v_crash.kind, v_crash.occurred_at, v_crash.occurred_at,
          v_crash.app_version, v_crash.app_version)
  on conflict (fingerprint) do update set fingerprint = excluded.fingerprint
  returning s.id into v_issue;

  update public.crashlytics_crashes c
     set issue_id = v_issue, symbolicated_stack_trace = p_stack_trace, frames = p_frames,
         fingerprint = p_fingerprint, title = p_title, subtitle = p_subtitle
   where c.id = p_crash_id;

  if v_issue <> v_crash.issue_id then
    -- As crashlytics_ingest counts a new crash, but a move reopens nothing.
    update public.crashlytics_issues s
       set crash_count = s.crash_count + 1,
           fatal = s.fatal or v_crash.fatal,
           first_seen_at = least(s.first_seen_at, v_crash.occurred_at),
           first_version = case when v_crash.occurred_at < s.first_seen_at then v_crash.app_version else s.first_version end,
           last_seen_at = greatest(s.last_seen_at, v_crash.occurred_at),
           last_version = case when v_crash.occurred_at >= s.last_seen_at then v_crash.app_version else s.last_version end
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

-- Deletes the events, traces, sessions (by when they started) and crashes
-- older than retention_days, then the issues left with no crash. An issue
-- keeps its first and last seen: they say when, not how many.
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
  delete from public.crashlytics_events e where e.occurred_at < v_cutoff;
  delete from public.crashlytics_traces t where t.occurred_at < v_cutoff;
  delete from public.crashlytics_sessions s where s.started_at < v_cutoff;

  with gone as (
    delete from public.crashlytics_crashes c where c.occurred_at < v_cutoff returning c.issue_id
  )
  select array_agg(g.issue_id), array_agg(g.crashes) into v_issues, v_counts
    from (select gone.issue_id, count(*) as crashes from gone group by gone.issue_id) g;

  -- In fingerprint order, as crashlytics_ingest locks them.
  perform 1 from public.crashlytics_issues s where s.id = any (v_issues) order by s.fingerprint for update;
  -- Relative, so that a crash ingested meanwhile still counts.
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
  public.crashlytics_ingest(jsonb),
  public.crashlytics_is_admin(),
  public.crashlytics_unsymbolicated(text, integer),
  public.crashlytics_symbolicate(uuid, text, jsonb, text, text, text),
  public.crashlytics_prune()
  from public, anon, authenticated, service_role;

grant execute on function public.crashlytics_ingest(jsonb) to anon, authenticated;
grant execute on function public.crashlytics_is_admin() to authenticated;
grant execute on function
  public.crashlytics_unsymbolicated(text, integer),
  public.crashlytics_symbolicate(uuid, text, jsonb, text, text, text),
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

-- The crashlytics_dash_* functions and views the dashboard reads through
-- (docs/contract.md, section 9) go here: for authenticated, admins only,
-- others get 42501.

commit;
