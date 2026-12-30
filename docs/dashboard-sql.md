# Dashboard SQL

`supabase/crashlytics.sql` ends with what the dashboard reads: seventeen
`crashlytics_dash_*` functions, for the signed-in users in
`crashlytics_admins`, and five views for Supabase Studio, for you in the SQL
editor. The functions are meant for the dashboard app; the views are meant for
Studio. Both give the same numbers.

## Rules every function follows

- **Admins only.** Each function first checks that `auth.uid()` is in
  `crashlytics_admins` and raises `42501` (`crashlytics: not an admin`)
  otherwise, before it looks at its arguments. `anon` and `service_role`
  cannot call them at all.
- **A range `[p_from, p_to)`.** Every function but `crashlytics_dash_set_issue`,
  `crashlytics_dash_settings`, `crashlytics_dash_set_settings`,
  `crashlytics_dash_set_key_event` and those of the
  [alert targets](#crashlytics_dash_alert_targets) takes
  `p_from timestamptz, p_to timestamptz`: `p_from` is included, `p_to` is
  not. Both are required, `p_from` must be before `p_to`, and the range is
  at most 400 days. Otherwise `22023` (`crashlytics: invalid range`,
  `crashlytics: range longer than 400 days`).
- **UTC.** Days are UTC days, and times come back in UTC
  (`2026-03-03T08:10:00+00:00`), whatever the caller's time zone. A daily
  series has one entry for every UTC day the range touches, including days it
  only partly covers, and zeros for days with nothing; it counts only what is
  inside the range.
- **Filters.** `p_platform text default null` and `p_app_version text default
  null` keep only the rows of that platform and app version. Each row is
  matched by its own: a crash read after an update has the version that
  crashed, not the one that sent it.
- **Users are installs.** "Users" counts distinct `install_id`s, never the
  `user_id` the app sets.
- **Paging.** Lists take `p_limit integer default 50` (at least 1, capped at
  200) and `p_offset integer default 0` (at least 0); otherwise `22023`
  (`crashlytics: invalid page`). `total` is the list's length before paging.
- **Percentiles** are `percentile_cont(0.5)`, `(0.9)` and `(0.95)`: the value
  at position `f × (n − 1)` of the sorted values, interpolated between its
  neighbours, rounded to three decimals. With one value, all three are that
  value; with none, `null`.
- **Errors.** `42501` not an admin, `22023` an argument out of range, `P0002`
  an issue or crash that does not exist.

## Calling them by hand

In the SQL editor nobody is signed in, so the functions answer `42501`. To
check a number, act as an admin for one transaction, the way Supabase's own
RLS tests do:

```sql
begin;
set local role authenticated;
set local request.jwt.claim.sub = '<the auth.users id of an admin>';
select public.crashlytics_dash_overview(now() - interval '7 days', now());
rollback;
```

The `rollback` leaves nothing set. For a quick look, the [views](#views)
need none of this.

## crashlytics_dash_overview

```sql
crashlytics_dash_overview(p_from timestamptz, p_to timestamptz,
                          p_platform text default null, p_app_version text default null) returns jsonb
```

The Overview page.

```json
{"crash_free_users": {"total": 3, "crash_free": 1, "rate": 0.333333},
 "crash_free_sessions": {"total": 6, "crash_free": 4, "rate": 0.666667},
 "engagement_ms": {"per_session": 40000, "per_user": 80000},
 "dau": 2, "wau": 3, "mau": 4, "crashes": 8, "fatal_crashes": 2,
 "new_issues": 2, "regressed_issues": 1,
 "daily": [{"day": "2026-03-01", "active_users": 2, "users": 2, "crash_free_users": 1,
            "sessions": 2, "crash_free_sessions": 1, "crashes": 2}],
 "countries": [{"country": "US", "users": 2, "crash_free_users": 0, "sessions": 5}],
 "key_events": [{"name": "purchase", "events": 4, "users": 3, "rate": 1.000000}]}
```

| Key | What it counts |
|---|---|
| `crash_free_users.total` | Installs with a session that started in the range. |
| `crash_free_users.crash_free` | Of those, the ones with no fatal crash in the range. |
| `crash_free_sessions.total` | Sessions that started in the range. |
| `crash_free_sessions.crash_free` | Of those, the ones not marked `crashed` (no fatal crash of that session ever arrived). |
| `engagement_ms.per_session`, `per_user` | How long the app was in the foreground in those sessions, in milliseconds: the average per session, and per user of `crash_free_users.total`. `null` when there are none. Sessions of app versions that do not send it count as 0, so filter by a version that does. |
| `rate` | `crash_free / total`, to six decimals; `null` when `total` is 0. |
| `dau`, `wau`, `mau` | Installs with a session that started in the 24 hours, 7 days or 30 days before `p_to`, whatever `p_from` is. Events do not count: reading the events table for a 30-day MAU on every load would be the slowest query of the dashboard. |
| `crashes`, `fatal_crashes` | Crashes in the range, and how many of them were fatal. |
| `new_issues` | Issues with a crash in the range whose first crash ever was in the range. |
| `regressed_issues` | Issues with a crash in the range whose status is `regressed` now. |
| `daily[].active_users` | Installs with a session that started that day (and in the range). |
| `daily[].users`, `crash_free_users` | Installs with a session that started that day, and of those, the ones with no fatal crash that day. |
| `daily[].sessions`, `crash_free_sessions` | Sessions that started that day, and of those, the ones not crashed. |
| `daily[].crashes` | Crashes that day. |
| `countries[].country` | The [country](database.md#countries) of the install as of its latest call, `null` when unknown. Every country, most users first. |
| `countries[].users`, `crash_free_users`, `sessions` | `crash_free_users.total`, `crash_free_users.crash_free` and `crash_free_sessions.total`, of that country's installs. |
| `key_events[].events`, `users` | Per [key event](#crashlytics_dash_set_key_event), most events first: how many in the range, and the installs that sent them. |
| `key_events[].rate` | The conversion rate: of the active installs of the range (`crash_free_users.total`), the share with the event in it, to six decimals; `null` when there are none. An install with the event and no session in the range is in `users`, not in the rate, which never passes 1. |

An install whose only activity in the range was a crash, with no session, is
not among the users. Sessions follow analytics consent, so an install with
analytics off is in none of these user counts, as with Firebase Crashlytics. Crash-free users of a range are not the sum of the days:
one fatal crash on any day makes the install not crash-free for the range.

## crashlytics_dash_issues

```sql
crashlytics_dash_issues(p_from timestamptz, p_to timestamptz,
                        p_platform text default null, p_app_version text default null,
                        p_status text default null, p_sort text default 'crashes',
                        p_limit integer default 50, p_offset integer default 0,
                        p_query text default null) returns jsonb
```

The Crashes page: the issues with at least one crash in the range.

- `p_status`: `open`, `closed`, `regressed`, `muted`, or `null` for all.
  Anything else: `22023` (`crashlytics: invalid status`).
- `p_sort`: `crashes` (most crashes in the range first, then most users) or
  `users` (the other way round); then the latest `last_seen_at`, then the
  highest `id`. Anything else, `null` included: `22023` (`crashlytics: invalid
  sort`).
- `p_query`: only the issues whose `title` or `subtitle` contains it, in any
  case, with `%` and `_` taken literally. `null` or blank for all; over 200
  characters: `22023`.

```json
{"total": 3, "issues": [{"id": 2, "fingerprint": "…", "title": "…", "subtitle": "…", "kind": "dart",
  "fatal": false, "status": "open", "first_seen_at": "…", "last_seen_at": "…", "first_version": "1.5.0",
  "last_version": "1.5.0", "crash_count": 4, "closed_at": null, "notes": null, "crashes": 4, "users": 1}]}
```

Each issue is its whole row plus `crashes` and `users` in the range (with the
filters). `crash_count` is of all time.

## crashlytics_dash_issue

```sql
crashlytics_dash_issue(p_issue_id bigint, p_from timestamptz, p_to timestamptz,
                       p_platform text default null, p_app_version text default null,
                       p_crash_id uuid default null) returns jsonb
```

An issue's page: its crashes in the range.

```json
{"issue": {"id": 1, "...": "the issue's row"}, "crashes": 3, "users": 2,
 "daily": [{"day": "2026-03-01", "crashes": 1}],
 "versions": [{"value": "1.4.0", "crashes": 3}],
 "devices": [{"value": "Pixel 8", "crashes": 2}, {"value": "Pixel 7", "crashes": 1}],
 "os_versions": [{"value": "15 (API 35)", "crashes": 2}],
 "platforms": [{"value": "android", "crashes": 3}],
 "crash": {"id": "…", "...": "every column of the crash"},
 "github_repo": "acme/shop"}
```

- `versions`, `devices`, `os_versions`, `platforms`: the 10 most frequent app
  versions, device models, OS versions and platforms, by crashes, ties by
  value.
- `crash`: every column of one crash, with its `stack_trace`, `frames`,
  `keys`, `logs` and `symbolicated_stack_trace` (`null` until symbolicated).
  With `p_crash_id`, that crash, which must be of this issue but may be from
  any time; otherwise the latest crash in the range with the filters, or
  `null` when there is none.
- `github_repo`: the [setting](database.md#settings), `null` until it is set.
- `P0002` for an issue that does not exist (`crashlytics: no issue <id>`), or a
  `p_crash_id` that is not one of its crashes.

## crashlytics_dash_issue_crashes

```sql
crashlytics_dash_issue_crashes(p_issue_id bigint, p_from timestamptz, p_to timestamptz,
                               p_platform text default null, p_app_version text default null,
                               p_limit integer default 50, p_offset integer default 0) returns jsonb
```

An issue's crashes in the range, newest first, without their traces (get one
whole with `crashlytics_dash_issue(…, p_crash_id => …)`). `P0002` for an issue
that does not exist.

```json
{"total": 3, "crashes": [{"id": "…", "occurred_at": "…", "fatal": true, "kind": "dart",
  "exception_type": "StateError", "message": "…", "app_version": "1.4.0", "app_build": "37",
  "platform": "android", "os_version": "…", "model": "…", "install_id": "…", "session_id": "…",
  "user_id": null, "symbolicated": true}]}
```

`symbolicated` is true once the crash has a `symbolicated_stack_trace`.

## crashlytics_dash_set_issue

```sql
crashlytics_dash_set_issue(p_issue_id bigint, p_status text default null,
                           p_notes text default null) returns jsonb
```

Sets an issue's status and notes, and returns its row. No range.

- `p_status`: `open`, `closed` or `muted`; `null` keeps it. `regressed` is set
  only by a new crash of a closed issue: passing it is `22023`.
- `closed_at` becomes `now()` when the issue becomes `closed`, stays as it is
  when the status does not change, and becomes `null` when it becomes `open`
  or `muted`. A regressed issue keeps the `closed_at` of when it was closed
  until you set it.
- `p_notes`: `null` keeps them, `''` clears them; at most 10000 characters
  (`22023` otherwise).
- Nothing else changes: `crash_count` and the seen times are the ingest's.
- `P0002` for an issue that does not exist.

```sql
select public.crashlytics_dash_set_issue(42, 'closed', 'Fixed in 1.5.1');
```

## crashlytics_dash_settings

```sql
crashlytics_dash_settings() returns jsonb
```

The [settings](database.md#settings), which hold no secret.

```json
{"retention_days": 90, "max_calls_per_minute": 60,
 "source_url_template": "https://github.com/acme/shop/blob/v{version}/lib/{path}#L{line}",
 "live_enabled": false}
```

`source_url_template` is `null` until it is set.

## crashlytics_dash_set_settings

```sql
crashlytics_dash_set_settings(p_settings jsonb) returns jsonb
```

Changes the settings that are keys of `p_settings`, and returns them all, as
`crashlytics_dash_settings` does. The Settings page.

- `source_url_template`: a string, `''` to clear it. `22023` when it does not
  start with `https://`, a host without placeholders and `/`, is longer than
  2048 characters, has no `{path}` or no `{line}`, or has a placeholder other
  than `{version}`, `{build}`, `{package}`, `{path}`, `{line}` and
  `{revision}`. What each one is: [Source links](dashboard.md#source-links).
- Any other key is `22023`, and nothing changes. `retention_days`,
  `max_calls_per_minute` and `live_enabled` are changed only
  [in SQL](database.md#settings): the first deletes data, the second shapes
  ingest, the third uses your Realtime quota.

## crashlytics_dash_set_key_event

```sql
crashlytics_dash_set_key_event(p_name text, p_key boolean) returns jsonb
```

Marks an event as a key event, one that counts as a conversion, or unmarks it
(`p_key` false), and returns them all: `{"key_events": ["purchase"]}`. No
range. `22023` for a name no event can have and for a null `p_key`. The name
need not have been sent yet.

## crashlytics_dash_alert_targets

```sql
crashlytics_dash_alert_targets() returns jsonb
```

The alert targets, oldest first, and the 50 latest alerts, newest first. What
sends them: [Alerts](dashboard.md#alerts).

```json
{"pg_net": true, "threshold_job": true, "dashboard_url": null, "max_alerts_per_hour": 30, "capped": 0,
 "targets": [{"id": 1, "name": "mobile team", "kind": "slack",
              "url": "https://hooks.slack.com/…x9Zk", "has_headers": false,
              "events": ["new", "regressed", "velocity", "trace"], "fatal_only": false,
              "enabled": true}],
 "alerts": [{"id": 7, "issue_id": 42, "title": "cart.dart - CartPage.build",
             "target": "mobile team", "event": "new", "status": "sent",
             "created_at": "2026-03-01T10:30:00+00:00", "status_code": 200, "error_msg": null}]}
```

- `url` is the scheme, the host and the last 4 characters; the headers are
  never returned, only whether there are any.
- An alert of a slow trace has a null `issue_id`, and the trace and its
  percentile as `title`, such as `app_start cold_start p90`.
- `status` is one of the [contract](contract.md#31-alerts). `status_code` and
  `error_msg` are the answer pg_net got, `null` before it comes and after the
  6 hours pg_net keeps it.
- `capped` counts the alerts of the last 24 hours that `max_alerts_per_hour`
  held back. A `velocity` or `trace` alert counts once however often it was
  tried, and not when it was sent later. `pg_net` is false when it is not
  enabled.
- `threshold_job` is false when no active pg_cron job calls
  `crashlytics_threshold_alerts()`: see
  [Thresholds](dashboard.md#thresholds).

## crashlytics_dash_set_alert_target

```sql
crashlytics_dash_set_alert_target(p_id bigint default null, p_name text default null,
                                  p_kind text default null, p_url text default null,
                                  p_headers jsonb default null, p_events text[] default null,
                                  p_fatal_only boolean default null,
                                  p_enabled boolean default null) returns jsonb
```

Adds a target when `p_id` is null (`p_name`, `p_kind` and `p_url` are then
required), or changes that one, and returns `{"id": 1}`. A null leaves a field
as it is, so a URL is never read back to change the rest.

- `22023` for a field that is not valid ([Limits](limits.md#dashboard-functions)),
  and for a `p_url` with another host while the target has headers and
  `p_headers` is null: send them again, or `{}` for none.
- `P0002` for a target that does not exist.

## crashlytics_dash_delete_alert_target

```sql
crashlytics_dash_delete_alert_target(p_id bigint) returns jsonb
```

Deletes a target and its alerts from the log, and returns `{"id": 1}`. `P0002`
for one that does not exist.

## crashlytics_dash_test_alert_target

```sql
crashlytics_dash_test_alert_target(p_id bigint) returns jsonb
```

Sends a sample alert, of an issue 0, also to a target that is off. It is not
logged and does not count for `max_alerts_per_hour`. Returns
`{"status": "sent"}` once pg_net has it, which is before the other side answers,
or `{"status": "no_sender"}` when pg_net is not enabled. `P0002` for a target
that does not exist.

## crashlytics_dash_events

```sql
crashlytics_dash_events(p_from timestamptz, p_to timestamptz,
                        p_platform text default null, p_app_version text default null,
                        p_limit integer default 50, p_offset integer default 0,
                        p_key_only boolean default false) returns jsonb
```

The Analytics page: the events in the range.

```json
{"events": 7, "users": 3,
 "daily": [{"day": "2026-03-01", "events": 2, "users": 2}],
 "total": 2, "names": [{"name": "purchase", "events": 4, "users": 3, "key_event": true},
                       {"name": "screen_view", "events": 3, "users": 3, "key_event": false}]}
```

`names` is paged, most events first, ties by name. `total` is the number of
names. With `p_key_only`, `names` and `total` are of the
[key events](#crashlytics_dash_set_key_event) alone, also those with no event
in the range; `events`, `users` and `daily` still count every event.

## crashlytics_dash_event

```sql
crashlytics_dash_event(p_name text, p_from timestamptz, p_to timestamptz,
                       p_platform text default null, p_app_version text default null) returns jsonb
```

One event name in the range.

```json
{"name": "purchase", "events": 4, "users": 3,
 "daily": [{"day": "2026-03-01", "events": 2, "users": 2}],
 "params": [{"key": "currency", "events": 4,
             "values": [{"value": "BRL", "events": 3}, {"value": "USD", "events": 1}]}]}
```

`params`: its 25 most frequent parameters, by the number of events that have
them, ties by key; each with its 10 most frequent values, ties by value.
Values come back as they were sent: strings, numbers, booleans. A name never
sent gives zeros and `"params": []`.

## crashlytics_dash_user_properties

```sql
crashlytics_dash_user_properties(p_from timestamptz, p_to timestamptz,
                                 p_platform text default null, p_app_version text default null) returns jsonb
```

The installs active in the range (a session that started in it) and their
user properties.

```json
{"users": 3, "properties": [{"name": "plan", "users": 3,
                             "values": [{"value": "pro", "users": 2}, {"value": "free", "users": 1}]}]}
```

The 25 most common properties, each with its 10 most common values. The
properties are as they are now, not as they were during the range: an install
keeps one set, the latest the app sent. The filters apply to the sessions and
sessions that make an install active.

## crashlytics_dash_performance

```sql
crashlytics_dash_performance(p_from timestamptz, p_to timestamptz,
                             p_platform text default null, p_app_version text default null,
                             p_kind text default null,
                             p_limit integer default 50, p_offset integer default 0) returns jsonb
```

The Performance page: one row per trace (kind and name) in the range, most
traces first, ties by kind and name.

- `p_kind`: `custom`, `http`, `screen`, `app_start`, or `null` for all.
  Anything else: `22023` (`crashlytics: invalid kind`).

```json
{"total": 4, "traces": [{"kind": "http", "name": "GET api.example.com/items/*", "count": 5,
  "p50": 300, "p90": 460, "p95": 480, "errors": 2,
  "frames_total": null, "frames_slow": null, "frames_frozen": null}]}
```

| Key | What it is |
|---|---|
| `count` | Traces in the range. |
| `p50`, `p90`, `p95` | Percentiles of `duration_ms`. |
| `errors` | `http` only: traces whose `status` attribute is `0` (no response), `4xx` or `5xx`. `null` for other kinds. |
| `frames_total`, `frames_slow`, `frames_frozen` | Sums of those metrics (screen traces), as `numeric`, so values near 1e308 add up without overflowing. `null` when no trace has them. |

## crashlytics_dash_trace

```sql
crashlytics_dash_trace(p_kind text, p_name text, p_from timestamptz, p_to timestamptz,
                       p_platform text default null, p_app_version text default null) returns jsonb
```

One trace in the range.

```json
{"kind": "http", "name": "GET api.example.com/items/*", "count": 5, "p50": 300, "p90": 460, "p95": 480,
 "daily": [{"day": "2026-03-01", "count": 2, "p50": 200, "p90": 280, "p95": 290}],
 "versions": [{"value": "1.4.0", "count": 4, "p50": 250, "p90": 440, "p95": 470}],
 "attributes": [{"key": "status", "count": 5, "values": [{"value": "200", "count": 3}]}],
 "metrics": [{"key": "response_bytes", "count": 4, "sum": 11000, "p50": 2500, "p90": 4400, "p95": 4700}]}
```

- `daily`: count and percentiles per day; `null` percentiles on a day with
  none.
- `versions`: the 10 app versions with the most traces, ties by version.
- `attributes`: the 16 most frequent attributes, each with its 10 most frequent
  values.
- `metrics`: the 32 most frequent metrics, each with how many traces have it,
  its sum and its percentiles.

`p_kind` is not checked here: an unknown kind or name gives `"count": 0`.

## Views

Five views for Studio, one row per UTC day, platform and app version (the
row's own). Each has the numbers a `crashlytics_dash_*` function gives for a
one-day range with those two filters.

They are `security_invoker`, and only `service_role` and `postgres` may read
them: query them in Studio's SQL editor, or with the service role key from a
server. Apps cannot.

They read every row of their tables, so filter on `day` in your query, and
keep `retention_days` modest on a big project.

| View | Columns | Like |
|---|---|---|
| `crashlytics_crash_free_daily` | `day`, `platform`, `app_version`, `users`, `crash_free_users`, `crash_free_users_rate`, `sessions`, `crash_free_sessions`, `crash_free_sessions_rate` | `crashlytics_dash_overview`'s crash-free numbers. Users had a session that started that day; crash-free ones had no fatal crash that day. Rates to six decimals. |
| `crashlytics_top_issues` | `id`, `title`, `subtitle`, `kind`, `fatal`, `status`, `crashes` (`crash_count`, all time), `users` (all time), `first_seen_at`, `last_seen_at`, `first_version`, `last_version` | `crashlytics_dash_issues` over a range that holds every crash, in its order: most crashes, then most users, then latest seen. |
| `crashlytics_dau` | `day`, `platform`, `app_version`, `active_users` | `dau` of the overview for that day: installs with a session that started. |
| `crashlytics_event_counts_daily` | `day`, `name`, `platform`, `app_version`, `events`, `users` | `crashlytics_dash_event`'s `events` and `users`. |
| `crashlytics_trace_percentiles_daily` | `day`, `kind`, `name`, `platform`, `app_version`, `count`, `p50`, `p90`, `p95` | `crashlytics_dash_trace`'s count and percentiles. |

```sql
-- Crash-free users per day, last 30 days, Android.
select day, sum(users) as users, sum(crash_free_users) as crash_free_users
  from public.crashlytics_crash_free_daily
 where day > current_date - 30 and platform = 'android'
 group by day
 order by day;

-- The ten biggest open issues.
select id, title, crashes, users, last_version
  from public.crashlytics_top_issues
 where status in ('open', 'regressed')
 order by crashes desc, users desc
 limit 10;

-- The slowest HTTP calls this week.
select name, sum(count) as count, max(p95) as worst_daily_p95
  from public.crashlytics_trace_percentiles_daily
 where kind = 'http' and day > current_date - 7
 group by name
 order by worst_daily_p95 desc
 limit 10;
```

**Sums across rows.** `events`, `count`, `sessions` and `crash_free_sessions`
add up across days and versions. `users` and `active_users` do not: an install
active on two days, or on two app versions the same day, counts on both. For
distinct users over a range, call the function, or count the table:

```sql
select count(distinct install_id)
  from public.crashlytics_events
 where occurred_at >= now() - interval '30 days';
```

Percentiles do not add up either: the `worst_daily_p95` above is the worst
day's, not the week's. The week's is `crashlytics_dash_trace` over the week.

## What can go wrong

- **`42501` for an admin.** The dashboard's session expired, or the user was
  removed from `crashlytics_admins`. In the SQL editor, see
  [Calling them by hand](#calling-them-by-hand).
- **A day looks short.** The range cut it: `daily` counts only what is inside
  `[p_from, p_to)`, and a range that starts at noon gives its first day half
  a day.
- **DAU does not match the last day of `daily`.** `dau` is the 24 hours before
  `p_to`, which is not a UTC day unless `p_to` is midnight UTC.
- **Events and Performance are slow on a long range.** `crashlytics_dash_events`,
  `_event`, `_performance` and `_trace` read every event or trace of the range
  through an index, so their cost grows with the traffic in it. Pick a
  shorter range. The Overview reads the key events the same way: marking a
  very frequent one, such as `screen_view`, slows it down.
- **New issues look low with a filter.** An issue is new when its first crash
  ever, on any platform and version, was in the range.
