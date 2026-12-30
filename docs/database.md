# Database

The database side is one SQL file,
[`supabase/crashlytics.sql`](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/supabase/crashlytics.sql).
It creates the tables the app writes into, the one function the app calls,
the functions the dashboard and the symbolize command call, and five views
for Supabase Studio. Everything lives in `public` with the `crashlytics_`
prefix, so no extra schema has to be exposed.

## Install

Take the file from the release you installed: in the links and the command
below, replace `main` with its tag, such as `v0.1.0`.

**In the SQL editor.** Open the SQL editor in Supabase Studio, paste the whole
file and run it.

**As a Supabase CLI migration.** `supabase migration new` writes what it reads
on stdin into the new migration file:

```bash
curl -fsSL https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/supabase/crashlytics.sql \
  | supabase migration new crashlytics
supabase db push           # the linked project
supabase migration up      # or the local database
```

The file runs in one transaction (`begin` … `commit`): a failure leaves
nothing half-installed, and nobody can use a table before it is locked down.

It is re-runnable. Running it again creates what is missing, replaces the
functions and views, and keeps your rows, your settings, your admins and your
pg_cron jobs.

Check it worked. In the SQL editor nobody is signed in, so this is `false`:

```sql
select public.crashlytics_is_admin();
-- false
```

### What it creates

| Object | What it is |
|---|---|
| 12 tables | The data, the settings, the admins, the IP ranges of countries, and the alert targets, their trace rules and their log: [Tables](#tables). Row level security on, no policies. |
| `crashlytics_ingest(p_batch jsonb)` | The only function an app calls: validates a batch, stores what is valid, groups crashes into issues. [Security](security.md), [Limits](limits.md). |
| `crashlytics_is_admin()` | True when the signed-in user is in `crashlytics_admins`. |
| `crashlytics_unsymbolicated(p_build_id text default null, p_limit integer default 100, p_after_occurred_at timestamptz default null, p_after_id uuid default null)` | The obfuscated crashes with no readable trace yet, of one build or all, by `(occurred_at, id)`, a page at a time, for the symbolize command ([Symbolication](symbolication.md)). |
| `crashlytics_symbolicate(p_crash_id uuid, p_stack_trace text, p_frames jsonb, p_fingerprint text, p_title text, p_subtitle text, p_exception_type text default null)` | Stores a readable trace and moves the crash to the issue of its new fingerprint. |
| `crashlytics_prune()` | Deletes what is older than `retention_days`: [Retention](#retention). |
| `crashlytics_issue_alert()` | The trigger on `crashlytics_issues` that sends the [alerts](dashboard.md#alerts). |
| `crashlytics_threshold_alerts()` | Alerts on crash velocity and slow traces: [Thresholds](dashboard.md#thresholds). |
| 17 `crashlytics_dash_*` functions | What the dashboard reads and changes, for admins only: [Dashboard SQL](dashboard-sql.md). |
| 5 views | `crashlytics_crash_free_daily`, `crashlytics_top_issues`, `crashlytics_dau`, `crashlytics_event_counts_daily`, `crashlytics_trace_percentiles_daily`, for Studio: [Dashboard SQL](dashboard-sql.md#views). |
| Helpers | `crashlytics_is_uuid`, `crashlytics_str_ok`, `crashlytics_number_ok`, `crashlytics_at`, `crashlytics_map_ok`, `crashlytics_frames_ok`, `crashlytics_app_ok`, `crashlytics_device_ok`, `crashlytics_item_error`, `crashlytics_auth_uid`, `crashlytics_country`, `crashlytics_alert_url_ok`, `crashlytics_alert_body`, `crashlytics_alert_send`, `crashlytics_alerts_capped`, `crashlytics_require_admin`, `crashlytics_check_range`, `crashlytics_page_limit`, `crashlytics_days`, `crashlytics_percentiles`. They run inside the functions above; nobody may call them. |
| The pg_cron job `crashlytics_prune` | Only where pg_cron is enabled: [Retention](#retention). |
| The pg_cron job `crashlytics_alerts` | Likewise: calls `crashlytics_threshold_alerts()` every 5 minutes. |
| 3 policies on `realtime.messages` | Only where Supabase Realtime is installed: only admins may listen to the topic of the [Live view](dashboard.md#live-view). |

Forty-four functions in all, each with `set search_path = ''`.

## Tables

| Table | Key | Holds |
|---|---|---|
| `crashlytics_settings` | `id boolean` (one row, always `true`) | `retention_days` (default 90), `max_calls_per_minute` (default 60), `github_repo` (default `null`), `source_url_template` (default `null`), `key_events` (`text[]`, default empty), `dashboard_url` (default `null`), `max_alerts_per_hour` (default 30), `velocity_percent` (default 1), `velocity_min_sessions` (default 100), `live_enabled` (default `false`). |
| `crashlytics_installs` | `install_id uuid` | One row per app install seen in the last `retention_days`: `first_seen_at`, `last_seen_at` (the server's time of its latest call), the `user_id` of its latest valid item, `auth_user_id` (the Supabase user of its latest signed-in call), `platform`, `os_version`, `model`, `manufacturer`, `locale`, `app_version`, `app_build` of its latest batch, `country` ([Countries](#countries)), `properties` (its user properties, at most 25), and the rate-limit counters `rate_window_started_at` and `rate_window_calls`. |
| `crashlytics_sessions` | `id uuid` | `install_id`, `started_at`, `last_seen_at` (only moves forward), `engagement_ms` (the time in the foreground; only moves forward), `app_version`, `app_build`, `platform`, `user_id`, `crashed` (a fatal crash of the session arrived, before or after the session row), `received_at`. |
| `crashlytics_events` | `id uuid` | `install_id`, `session_id`, `name`, `params`, `user_id`, `app_version`, `platform`, `occurred_at`, `received_at`. |
| `crashlytics_issues` | `id bigint` (identity), unique `fingerprint` | One row per group of crashes: `title`, `subtitle` and `kind` of its first crash, `fatal` (any of its crashes was), `status` (`open`, `closed`, `regressed`, `muted`), `first_seen_at`, `last_seen_at`, `first_version`, `last_version`, `crash_count`, `closed_at`, `notes`. |
| `crashlytics_crashes` | `id uuid` | `issue_id`, `install_id`, `session_id`, `user_id`, every field of the crash item (`fatal`, `kind`, `exception_type`, `message`, `reason`, `stack_trace`, `frames`, `fingerprint`, `title`, `subtitle`, `obfuscated`, `build_id`, `keys`, `logs`), `symbolicated_stack_trace`, `app_version`, `app_build`, `app_package`, `app_revision`, `platform`, `os_version`, `model`, `occurred_at`, `received_at`. |
| `crashlytics_traces` | `id uuid` | `install_id`, `session_id`, `kind`, `name`, `duration_ms`, `attributes`, `metrics`, `app_version`, `platform`, `occurred_at`, `received_at`. |
| `crashlytics_admins` | `user_id uuid`, references `auth.users` `on delete cascade` | Who may use the dashboard. |
| `crashlytics_geoip` | `ip_from inet` | `ip_to`, `country`: which country a range of IP addresses is in. Empty until you load one: [Countries](#countries). |
| `crashlytics_alert_targets` | `id bigint` (identity) | Where [alerts](dashboard.md#alerts) go: `name`, `kind` (`slack`, `discord`, `webhook`), `url`, `headers`, `events` (`new`, `regressed`, `velocity`, `trace`), `fatal_only`, `enabled`, `created_at`. |
| `crashlytics_trace_alerts` | `id bigint` (identity), unique `(kind, name, percentile)` | The traces to [alert on](dashboard.md#thresholds): `kind`, `name`, `percentile` (50, 90 or 95), `threshold_ms`, `min_count` (default 20). |
| `crashlytics_alerts` | `id bigint` (identity) | One row per alert and target: `issue_id` (`trace_alert_id` for a slow trace), `target_id`, `event`, `status` (`sent`, `throttled`, `capped`, `no_sender`, `error`), `request_id` (its id in pg_net), `created_at`. Deleted with its issue, trace rule or target. |

A few rules hold across them:

- **Ids come from the app.** An item sent twice (a batch retried after a lost
  answer) is stored once and counted as a duplicate.
- **Times are the app's clock.** `occurred_at`, `started_at` and the issues'
  seen times come from the device. A time more than 24 hours ahead of the
  server is stored as `now()`. `received_at` is always the server's `now()`.
- **App version per row.** Each row keeps the app version of the process that
  recorded it. A native crash read at the next launch, after an update, keeps
  the version that crashed.
- **No foreign key to sessions.** A session can arrive after its events and
  crashes, or never: the app drops sessions before crashes when its queue is
  full.
- **`crash_count` is always the number of the issue's rows in
  `crashlytics_crashes`.** An issue that has none is deleted. Only the
  functions change it, which is why nobody can write the tables by hand,
  `service_role` included.
- **A closed issue that gets a new crash becomes `regressed`**, if the crash
  happened at or after its `closed_at`. It keeps its `closed_at`. A crash from
  before the issue was closed (a native report read late, a batch kept
  offline) is counted and leaves it closed: the fix may well be in. A `muted`
  issue stays muted. A duplicate crash changes nothing. The same holds when
  `crashlytics_symbolicate` moves a crash into another issue: a crash at or
  after that issue's `closed_at` makes a closed one `regressed`.

Indexes: `crashlytics_installs (last_seen_at)`, `crashlytics_sessions
(started_at)`, `crashlytics_events (name, occurred_at)` and `(occurred_at)`,
`crashlytics_crashes (issue_id, occurred_at)`, `(occurred_at)`, a partial
index on `(session_id) where fatal` and one on `(occurred_at, id)` for the
unsymbolicated crashes (`crashlytics_crashes_unsymbolicated_page_idx`), `crashlytics_traces (kind, name, occurred_at)` and
`(occurred_at)`, `crashlytics_alerts (issue_id, target_id, created_at)`,
`(created_at)` and `(created_at) where status = 'sent'`.

## Settings

One row. Change it in the SQL editor:

```sql
update public.crashlytics_settings set retention_days = 30, max_calls_per_minute = 120;
```

| Setting | Default | What it does |
|---|---|---|
| `retention_days` | 90 | `crashlytics_prune` deletes what is older. At least 1. |
| `max_calls_per_minute` | 60 | Calls of `crashlytics_ingest` per install and minute; past it a call stores nothing and answers with `retry_after_s`. At least 1. [Security](security.md#the-rate-limit). |
| `github_repo` | `null` | `owner/name` of the repository where an issue's page opens a prefilled GitHub issue: [Dashboard](dashboard.md#github-issues). |
| `source_url_template` | `null` | Where the dashboard links the frames of a crash to: [Source links](dashboard.md#source-links). |
| `key_events` | `{}` | The events that count as a conversion: [Key events](dashboard.md#key-events). |
| `dashboard_url` | `null` | The address of your dashboard, for the link of an [alert](dashboard.md#alerts). |
| `max_alerts_per_hour` | 30 | Alerts sent per hour, to all targets together. 0 sends none. |
| `velocity_percent` | 1 | The share of an app version's sessions in the last hour that the fatal crashes of an issue have to reach to alert: [Thresholds](dashboard.md#thresholds). |
| `velocity_min_sessions` | 100 | How many sessions the version needs in that hour. |
| `live_enabled` | `false` | Whether each ingest call is also sent to the dashboard's Live page: [Live view](dashboard.md#live-view). |

A change applies to the next call: no restart, no reload. Running the file
again keeps your values.

Only `postgres` (the SQL editor, a migration) can change them, and admins
`source_url_template`, on the dashboard's Settings page, and `key_events`, on
its Analytics page: `service_role` may only read the tables, and not
`crashlytics_alert_targets`.

## Retention

`crashlytics_prune()` deletes:

1. the installs whose `last_seen_at` is older than `retention_days`, with
   their user properties (an install that calls again later starts over, as
   new),
2. the sessions whose `started_at` is older, even if they were seen since,
3. the events, traces and crashes whose `occurred_at` is older,
4. then the issues left with no crash. An issue that keeps crashes keeps its
   `first_seen_at` and `last_seen_at`: they say when, not how many,
5. and the alerts whose `created_at` is older.

It does not delete admins, settings, alert targets, trace rules or the ranges of
`crashlytics_geoip`.

**With pg_cron.** Where pg_cron is enabled when the file runs, it schedules
the job `crashlytics_prune` at `17 3 * * *` (03:17 every day) with the command
`select public.crashlytics_prune()`. The job has a fixed name and is replaced
each time the file runs, so there is never a second one. Check it:

```sql
select jobname, schedule, command from cron.job where jobname = 'crashlytics_prune';
```

**pg_cron enabled later?** Enable it (Database → Extensions in the
dashboard), then run the file again: that schedules the job. In a migration,
put `create extension if not exists pg_cron;` before the file.

**Without pg_cron.** Nothing is pruned on its own. Call it yourself, in the
SQL editor or from any job that holds the service role key:

```sql
select public.crashlytics_prune();
```

Who may call it: `service_role` and `postgres` (and so pg_cron, which runs the
job as its owner). Not `anon`, not `authenticated`.

## Countries

Each install has a `country`, an ISO 3166-1 alpha-2 code such as `BR`, set by
each call of `crashlytics_ingest`. The dashboard's Overview counts users,
sessions and crash-free users by it.

Out of the box it is the region of the device's locale (`pt_BR` is `BR`),
which is a language setting, not a place. To get it from the request's IP,
load a country database into `crashlytics_geoip`. This recipe loads
[IP to Country Lite](https://db-ip.com/db/download/ip-to-country-lite) of
DB-IP, which is free and comes out every month. `DATABASE_URL` is your
project's connection string, as `postgres`:

```bash
curl -fsSL "https://download.db-ip.com/free/dbip-country-lite-$(date +%Y-%m).csv.gz" | gunzip > dbip-country-lite.csv &&
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 <<'SQL'
begin;
delete from public.crashlytics_geoip;
\copy public.crashlytics_geoip (ip_from, ip_to, country) from 'dbip-country-lite.csv' with (format csv)
commit;
SQL
```

Run it again to update the ranges: apps keep sending meanwhile. If the
download fails, the table is left as it was; a 404 early in a month means that
month's file is not out yet, so put the previous month in the URL. It is about
700,000 rows and 65 MB with its index, more right after an update. DB-IP's
license is [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/): it asks
for a link to [DB-IP.com](https://db-ip.com) on the pages that show results
from it.

Any other database works if each row is a range, both ends included, that
overlaps no other, with a two-letter country in capitals (`ZZ` for a range of
no country).

What to know:

- The IP comes from the `cf-connecting-ip` header, which the Supabase Platform
  sets on every request. A self-hosted project has it only behind Cloudflare,
  or a proxy that sets it; one that lets clients send it lets them choose
  their country.
- With no such header, or an IP in no range, the locale decides. With no
  region in the locale either, `country` is `null`.
- The IP is read for the lookup and never stored ([Privacy](privacy.md)).
- `country` is where the latest call came from. An install gets its first one
  from this version, or a more exact one from the database you load, the next
  time it sends.

To go back to the locale, empty the table: `delete from
public.crashlytics_geoip;`.

## Dashboard admins

The dashboard shows data only to the signed-in users in
`crashlytics_admins`; every other user gets `42501` from every
`crashlytics_dash_*` function. An admin is a Supabase Auth user: create the user in
Authentication → Users (or sign in once with Google or GitHub, if the project
has them on), then add it in the SQL editor. The dashboard has no sign-up:

```sql
insert into public.crashlytics_admins (user_id)
select id from auth.users where email = 'you@example.com';
```

Or by id:

```sql
insert into public.crashlytics_admins (user_id) values ('<auth.users id>');
```

List them:

```sql
select a.user_id, u.email
  from public.crashlytics_admins a
  join auth.users u on u.id = a.user_id;
```

Remove one:

```sql
delete from public.crashlytics_admins
 where user_id = (select id from auth.users where email = 'you@example.com');
```

A [Live page](dashboard.md#live-view) they have open keeps receiving until their
access token is renewed or expires, an hour by default: Realtime checks who may
listen only then.

Deleting the Auth user removes the admin too (`on delete cascade`). Only
`postgres` can add or remove admins: `service_role` may only read the table,
and apps cannot touch it.

## Upgrade

Run the `crashlytics.sql` of the new version, the same way you installed it:
paste it in the SQL editor, or pipe it into `supabase migration new` as a new
migration. It replaces the functions and views and keeps every row.

The file also upgrades the tables an earlier version made, in place: a
column added later comes with `alter table … add column if not exists` (as
`crashlytics_crashes.app_package`), an index that changed is dropped and made
again, and a function whose parameters changed has its old signature
dropped. Nothing else is needed, and running the same file twice is safe: the
second run changes nothing.

## Uninstall

This deletes every crash, event, trace, session, setting, admin and alert
target. There is no undo.

If pg_cron is enabled, remove the jobs first:

```sql
select cron.unschedule(jobid) from cron.job where jobname in ('crashlytics_prune', 'crashlytics_alerts');
```

Then drop the trigger; the policies on Realtime's messages, which call a
function; the views, which read the tables; the functions, some
of which take or return rows of the tables; the tables, those that reference
others first; and the two functions that a table checks its rows with:

```sql
begin;

drop trigger if exists crashlytics_issue_alert on public.crashlytics_issues;

-- Only where Realtime is installed.
do $$
begin
  if to_regclass('realtime.messages') is not null then
    drop policy if exists crashlytics_live_admins on realtime.messages;
    drop policy if exists crashlytics_live_only_admins on realtime.messages;
    drop policy if exists crashlytics_live_only_authenticated on realtime.messages;
  end if;
end
$$;

drop view if exists
  public.crashlytics_crash_free_daily,
  public.crashlytics_top_issues,
  public.crashlytics_dau,
  public.crashlytics_event_counts_daily,
  public.crashlytics_trace_percentiles_daily;

drop function if exists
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
  public.crashlytics_dash_trace(text, text, timestamptz, timestamptz, text, text),
  public.crashlytics_require_admin(),
  public.crashlytics_check_range(timestamptz, timestamptz),
  public.crashlytics_page_limit(integer, integer),
  public.crashlytics_days(timestamptz, timestamptz),
  public.crashlytics_percentiles(double precision[]),
  public.crashlytics_ingest(jsonb),
  public.crashlytics_is_admin(),
  public.crashlytics_unsymbolicated(text, integer, timestamptz, uuid),
  public.crashlytics_symbolicate(uuid, text, jsonb, text, text, text, text),
  public.crashlytics_prune(),
  public.crashlytics_threshold_alerts(),
  public.crashlytics_issue_alert(),
  public.crashlytics_alerts_capped(),
  public.crashlytics_alert_send(public.crashlytics_alert_targets, jsonb),
  public.crashlytics_alert_body(text, text, public.crashlytics_issues, public.crashlytics_crashes, text, jsonb),
  public.crashlytics_item_error(jsonb),
  public.crashlytics_auth_uid(),
  public.crashlytics_country(text),
  public.crashlytics_device_ok(jsonb),
  public.crashlytics_app_ok(jsonb),
  public.crashlytics_frames_ok(jsonb),
  public.crashlytics_at(jsonb),
  public.crashlytics_number_ok(jsonb),
  public.crashlytics_str_ok(jsonb, integer),
  public.crashlytics_is_uuid(jsonb);

drop table if exists
  public.crashlytics_alerts,
  public.crashlytics_trace_alerts,
  public.crashlytics_alert_targets,
  public.crashlytics_crashes,
  public.crashlytics_issues,
  public.crashlytics_traces,
  public.crashlytics_events,
  public.crashlytics_sessions,
  public.crashlytics_installs,
  public.crashlytics_admins,
  public.crashlytics_geoip,
  public.crashlytics_settings;

drop function if exists
  public.crashlytics_alert_url_ok(text, text),
  public.crashlytics_map_ok(jsonb, integer, text, text[], integer);

commit;
```

If you added the [App Check check](security.md#app-check), undo it as that
section says.

## What can go wrong

- **`42501` from every `crashlytics_dash_*` call.** The signed-in user is not
  in `crashlytics_admins`, or you called it from the SQL editor, where nobody
  is signed in. [Dashboard SQL](dashboard-sql.md#calling-them-by-hand) shows
  how to call one by hand.
- **`permission denied` on an `insert`, `update` or `delete` with the service
  role key.** On purpose: `service_role` only reads the tables, so
  `crash_count` stays true. Run those statements in the SQL editor.
- **Old data is not going away.** pg_cron was not enabled when the file ran.
  Check `cron.job`, enable pg_cron and run the file again, or schedule
  `crashlytics_prune()` yourself.
- **The app's batches are all refused with `22023`.** The batch breaks the
  [contract](contract.md#23-validation-and-response): the message after
  `crashlytics:` says why (`invalid device`, `more than 500 items`, …).
  [Limits](limits.md) lists every rule.
