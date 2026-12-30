# Contract

How the four parts of supabase_crashlytics talk to each other: the Dart client
(`lib/`), the native crash handlers (`android/`, `ios/`, `src/`), the database
(`supabase/crashlytics.sql`) and the dashboard (`example/dashboard/`). Change
this file in the same pull request as the code that changes the contract; a
part that disagrees with it is a bug in that part.

Version of this contract: **1** (`"v": 1` on the wire and in report files).

## 1. Identifiers

| Name | What | Where it lives |
|---|---|---|
| `install_id` | UUID v4 generated on first launch; one per app install | shared_preferences `supabase_crashlytics.install_id`; copied to native through `setMetadata` |
| `session_id` | UUID v4; a new one at cold start and after **30 minutes** in the background (`sessionTimeout` option) | shared_preferences `supabase_crashlytics.session` as `{"id", "last_seen"}` |
| item `id` | UUID v4 generated when the item is created; the idempotency key on the server | every queued item; native report files use it as their file name |
| `user_id` | Text the app sets (`setUserIdentifier` / `setUserId`), at most 256 characters; `null` when unset | Dart state, persisted; copied onto every item at creation time |

The server also stores `auth.uid()` (as `auth_user_id`) when the caller is
signed in. It never trusts a `user_id` for authorization.

It also stores the install's `country`, which the client does not send:
`crashlytics_ingest` looks up the request's `cf-connecting-ip` header, set by
the Supabase Platform, in `crashlytics_geoip`. With no such header, no range
that holds the IP or a range of `ZZ`, the country is the region of the
device's `locale` (`pt_BR` is `BR`), or `null`. The IP itself is never stored.

## 2. Ingest: client to database

One function, called with the anon or authenticated key:

```sql
public.crashlytics_ingest(p_batch jsonb) returns jsonb
-- security definer, set search_path = ''
-- execute granted to anon, authenticated; revoked from public
```

### 2.1 Batch

```json
{
  "v": 1,
  "install_id": "8f1c…",
  "app": { "version": "1.4.0", "build": "37", "package": "com.example.app" },
  "device": {
    "platform": "android",
    "os_version": "15 (API 35)",
    "model": "Pixel 8",
    "manufacturer": "Google",
    "locale": "pt_BR"
  },
  "items": [ … 1 to 500 items … ]
}
```

- `platform` is one of `android`, `ios`, `web`, `macos`, `windows`, `linux`,
  and is required.
- `model` and `manufacturer` are `null` where the platform does not give them.
- On Android and iOS, `os_version`, `model` and `manufacturer` come from the
  native `initialize` (section 5). Elsewhere `os_version` is what `dart:io`
  reports on the desktops and the browser's user agent on the web, `model` and
  `manufacturer` are `null`, and Fuchsia reports as `linux`. `app` comes from
  package_info_plus (on the web, the `version.json` of `flutter build web`);
  a field that cannot be read is `unknown`.
- Every other `app` and `device` field is a string of at most 256 characters
  or `null`. A batch that breaks this is refused (`invalid app` /
  `invalid device`), so the client cuts these strings to 256 characters before
  sending.
- `app` may also have `revision`: the commit the app was built from
  (`CrashlyticsOptions.sourceRevision`), a string of at most 64 characters or
  `null`. A longer one is refused as above, so the client leaves it out. App
  versions from before it send none.
- `app` and `device` describe the process that sends the batch. A crash may be
  sent by a later version than the one that recorded it, so it carries its own
  `app` object, which wins for that item.

### 2.2 Items

Every item has `type`, `id` (UUID), `session_id` (UUID or `null`), `at`
(ISO 8601 with offset, the client's clock when it happened) and `user_id`.

**`session`** – one per session, recorded when the session starts and
again before every flush, so it rides along with sends that happen anyway
and never makes a call of its own. `last_seen_at` is the time of that
flush; going to the background flushes, so it ends as the time the app
left. `engagement_ms` is how long the app was in the foreground in the
session until then: the time its lifecycle state was `resumed` with
analytics on, in whole milliseconds:

```json
{ "type": "session", "id": "<session_id>", "session_id": "<session_id>",
  "at": "<started_at>", "last_seen_at": "…", "engagement_ms": 95000,
  "user_id": null }
```

Upserted on `id`, which must equal `session_id`; `last_seen_at` and
`engagement_ms` only move forward. `engagement_ms` is a number from 0 to
9223372036854775807, stored rounded; app versions from before it send none,
and a missing or `null` one counts as 0.

**`event`** – analytics:

```json
{ "type": "event", "id": "…", "session_id": "…", "at": "…", "user_id": null,
  "name": "purchase", "params": { "value": 9.9, "currency": "BRL" } }
```

- `name`: `^[A-Za-z][A-Za-z0-9_]{0,39}$`.
- `params`: at most 25 keys, keys match the name pattern; values are strings
  (at most 100 characters), numbers or booleans. Nested objects and lists are
  refused.
- Automatic events, logged by the client only: `first_open`, `session_start`,
  `screen_view` (param `screen_name`, `screen_class`), `app_update` (param
  `previous_app_version`). `logEvent` refuses these names with an
  `ArgumentError`; the server cannot tell them apart and accepts them.

**`user_property`** – merged into the install's properties:

```json
{ "type": "user_property", "id": "…", "session_id": "…", "at": "…",
  "user_id": null, "name": "plan", "value": "pro" }
```

Name pattern as for events but at most 24 characters; value a string of at
most 36 characters, or `null` to remove it. At most 25 properties per install.

**`crash`** – a Dart error or a native crash:

```json
{
  "type": "crash", "id": "…", "session_id": "…", "at": "…", "user_id": "u-42",
  "fatal": true,
  "kind": "dart",
  "exception_type": "StateError",
  "message": "Bad state: No element",
  "reason": "while loading the cart",
  "stack_trace": "#0 …",
  "frames": [ { "symbol": "CartPage.build", "file": "package:shop/cart.dart",
                "line": 42, "column": 7, "package": "shop",
                "module": null, "address": null, "offset": null,
                "in_app": true } ],
  "fingerprint": "<sha256 hex, see section 6>",
  "title": "cart.dart - CartPage.build",
  "subtitle": "StateError: Bad state: No element",
  "obfuscated": false,
  "build_id": null,
  "keys": { "screen": "cart" },
  "logs": [ { "at": "…", "message": "tapped checkout" } ],
  "app": { "version": "1.4.0", "build": "37", "package": "com.example.app" }
}
```

- `kind`: `dart` (zone, `PlatformDispatcher.onError`, isolate errors,
  `recordError`), `flutter` (`FlutterError.onError`), `jvm`, `nsexception`,
  `signal`, `anr`.
- `stack_trace` at most 128 KiB, `message` and `reason` at most 4 KiB each,
  `exception_type` at most 1024 characters, `title` and `subtitle` at most
  200 characters, `build_id` at most 128 characters, `frames` at most 256,
  `keys` at most 64 entries (keys at most 64 characters, values strings,
  numbers or booleans, strings at most 1024 characters; the client sends a
  number a double cannot hold, that is not 0 or of a magnitude from 1e-307
  to 1e308, as its text), `logs` the last 64
  entries, each message at most 1024 characters. A crash over any of these is
  refused as a whole (`crash title`, `crash exception_type`, ...), so the
  client cuts the strings before sending.

**`trace`** – performance:

```json
{ "type": "trace", "id": "…", "session_id": "…", "at": "<start>",
  "user_id": null, "kind": "http", "name": "GET api.example.com/items/*",
  "duration_ms": 182.4,
  "attributes": { "method": "GET", "status": "200", "host": "api.example.com",
                  "path": "/items/*", "content_type": "application/json" },
  "metrics": { "request_bytes": 0, "response_bytes": 5120 } }
```

- `kind`: `custom`, `http`, `screen`, `app_start`.
- `name` at most 100 characters; `attributes` at most 16 keys with string
  values of at most 100 characters; `metrics` at most 32 keys with numeric
  values; `duration_ms` ≥ 0.
- `http`: the URL is reduced to host and path; path segments that are all
  digits, UUIDs or 16+ hex characters become `*`; the query and fragment are
  dropped. `status` is `"0"` when no response arrived (and
  `attributes.error` names the exception type).
- `screen`: `name` is the route name; `duration_ms` is the time on screen;
  metrics `frames_total`, `frames_slow` (build + raster over the frame budget
  of the display's refresh rate, 16.7 ms at 60 Hz), `frames_frozen` (over
  700 ms).
- `app_start`: `name` is `cold_start`; `duration_ms` is from the start of
  `main()` (the time `SupabaseCrashlytics.markAppStart()` was called, or
  `initialize` if it was not) to the first rasterized frame. A launch that is
  not in the foreground until its first frame (the app is `hidden` or
  `paused` before it: a background launch, or the user leaving during the
  splash screen) records no `app_start` trace.

### 2.3 Validation and response

The function validates the batch first. A batch that is not an object, has no
valid `install_id`, an unknown `v`, no items, more than 500 items or is larger
than 2 MiB (`pg_column_size` of the batch decompressed, see below) is
refused with

```sql
raise exception 'crashlytics: <reason>' using errcode = '22023';
```

The client treats `22023` as permanent: it drops that batch and does not
retry it.

The size is that of the jsonb as Postgres holds it, checked before anything
else reads the batch, the install and the rate limit included. Never its text:
jsonb keeps numbers as `numeric`, whose text has every digit (`1e131071` is 8
bytes sent and 131072 bytes printed), so a few KB of request would make the
database build hundreds of MB. Never a compressed size either (a batch read
from a table): it is measured decompressed. For the items of section 2.2 the
jsonb is at most about 1.9 times the client's compact JSON (traces of 32
metrics of small numbers), so 2 MiB never refuses a batch the client split
correctly (900 KiB, section 2.4). Validation never prints a number either: an
item field of the wrong type is refused without turning it into text, and
numbers anywhere in an item, frame `line` and `column` included, must fit a
double.

Inside a valid batch each item is validated on its own. An invalid item is
skipped and reported; the others are stored. Items are inserted with
`on conflict (id) do nothing`, so a batch retried after a lost response does
not create duplicates.

```json
{ "accepted": 498, "duplicates": 0,
  "rejected": [ { "index": 3, "reason": "event name" } ],
  "retry_after_s": null }
```

`index` is 0-based. `reason` is `<type> <field>` (`event name`, `crash
stack_trace`, `trace duration_ms`, `user_property limit` for the 26th
property), or a bare field name for fields every item has (`type`, `id`,
`session_id`, `at`, `user_id`, `app`, `not an object`). Missing or `null`
`params`, `attributes`, `metrics`, `keys`, `frames` and `logs` are stored as
empty; unknown keys in an item are ignored; numbers must fit a double (0, or
1e-307 to 1e308 either side of 0), frame `line` and `column` too.

Rate limit: at most `max_calls_per_minute` (setting, default 60) calls per
`install_id` per minute, counted in the install row with a single `update …
returning`. Over the limit the function stores nothing and returns
`{"accepted": 0, "duplicates": 0, "rejected": [], "retry_after_s": <seconds
until the window ends>}`; the client keeps the items and waits that long.

Timestamps: `at`, a session's `last_seen_at` and a log line's `at` are
`YYYY-MM-DDTHH:MM:SS`, an optional fraction of 1 to 9 digits, then `Z` or an
offset `±HH`, `±HHMM` or `±HH:MM` of at most 14 hours, in ASCII digits only
(the digits of other scripts are refused, also in a database whose collation
is ICU); a date that does not exist (02-29 of a common year, 24:00) refuses the
item. Values more than 24 hours in the future are stored as `now()`. Every
row also gets `received_at = now()`.

### 2.4 Client sending rules

- Items are persisted before any network call (section 4).
- A flush sends at most 500 items and 900 KiB of compact JSON per call, the
  batch around them included (the client splits); the database allows 2 MiB
  of jsonb (section 2.3). One flush runs at a time.
- Flush triggers: 30 seconds after the first unsent item (`flushInterval`),
  50 unsent items (any, with `CrashlyticsOptions.debugView`), the app going to
  `paused`/`hidden`, a fatal Dart crash, and `initialize` when the queue is not
  empty.
- Network errors, HTTP 5xx and an answer that is not the object above: keep
  the items, retry with exponential backoff from 5 s doubling to 10 minutes,
  with ±20% jitter.
- A call is given 10 s, upload included. One that takes longer is sent again
  in two halves, halved again on another timeout, so calls shrink until they
  fit a slow link; one item that still times out alone is kept and backs off
  as above. The server may have stored a call the client gave up on: the
  item ids make the copy sent again a duplicate.
- Every string of a call, keys included, has U+0000 and unpaired surrogates
  replaced with U+FFFD right before it is encoded: jsonb refuses both, and one
  such character would fail every retry of its call. The queue keeps the
  items as recorded.
- `22023`, `22P02` and `22P05`: drop the items of that call. `57014` (statement
  timeout): send the same items again in two halves, and halve again on
  another timeout; one item that still times out alone is dropped. Any other
  database error: keep them, back off.
- `retry_after_s`: keep the items and wait that long, at least 1 s.
- While a backoff or a `retry_after_s` wait is pending, every trigger waits
  for it: the wait's timer sends what is queued. Only `flush()` of the test
  backend (`package:supabase_crashlytics/testing.dart`) ends the wait and
  sends at once.
- Items listed in `rejected` are not sent again.
- The ingest call itself is never measured by the HTTP metrics (section 7)
  and never reported as a crash, so a failing ingest cannot feed itself.

## 3. Database

All objects live in `public` with the `crashlytics_` prefix, like the other
supabase_* packages, so no extra schema has to be exposed. Every table has
row level security on and no policy; `anon` and `authenticated` have no
table privileges. They reach the data only through the security definer
functions below. `service_role` can read every table but
`crashlytics_alert_targets`.

| Table | Key | Holds |
|---|---|---|
| `crashlytics_settings` | single row (`id boolean primary key default true check (id)`) | `retention_days` (90), `max_calls_per_minute` (60), `github_repo` (null; `owner/name`, where the dashboard opens prefilled GitHub issues), `source_url_template` (null; where the dashboard links stack frames to, section 9), `key_events` (`text[]`, empty; the event names that count as a conversion, section 9), `dashboard_url` (null; where the dashboard is, for the link of an alert), `max_alerts_per_hour` (30; section 3.1), `velocity_percent` (1) and `velocity_min_sessions` (100; section 3.2), `live_enabled` (false; section 3.3) |
| `crashlytics_installs` | `install_id uuid` | first/last seen, latest `user_id`, `auth_user_id`, platform, os_version, model, manufacturer, locale, `country` (ISO 3166-1 alpha-2, of the latest call), app version/build, `properties jsonb`, rate-limit window |
| `crashlytics_sessions` | `id uuid` | install, started/last seen, `engagement_ms` (time in the foreground), app version/build, platform, `user_id`, `crashed boolean` (set when a fatal crash of that session arrives) |
| `crashlytics_events` | `id uuid` | install, session, name, params, user_id, app version, platform, occurred/received |
| `crashlytics_issues` | `id bigint identity`, unique `fingerprint` | title, subtitle, kind, `fatal` (any fatal occurrence), `status` (`open`, `closed`, `regressed`, `muted`), first/last seen, first/last version, `crash_count`, `closed_at`, `notes` |
| `crashlytics_crashes` | `id uuid` | issue, install, session, user_id, every field of the crash item, `symbolicated_stack_trace`, app version/build and `app_package` (of the item's own `app` when it has one, so the symbolize command fingerprints with the package the client used), `app_revision` (`app.revision`, likewise), platform, os_version, model, occurred/received |
| `crashlytics_traces` | `id uuid` | install, session, kind, name, duration, attributes, metrics, app version, platform, occurred/received |
| `crashlytics_admins` | `user_id uuid references auth.users on delete cascade` | who may use the dashboard |
| `crashlytics_geoip` | `ip_from inet` | `ip_to`, `country`: the country of each range of IP addresses, both ends included, no two overlapping. Empty until the project loads a country database |
| `crashlytics_alert_targets` | `id bigint identity` | `name`, `kind` (`slack`, `discord`, `webhook`), `url`, `headers jsonb`, `events` (`new`, `regressed`, `velocity`, `trace`), `fatal_only`, `enabled`: where alerts go (section 3.1). `service_role` cannot read it: URLs and headers are secrets |
| `crashlytics_trace_alerts` | `id bigint identity`, unique `(kind, name, percentile)` | `percentile` (50, 90 or 95), `threshold_ms`, `min_count` (20): when a trace alerts (section 3.2) |
| `crashlytics_alerts` | `id bigint identity` | issue, or for `trace` the row of `crashlytics_trace_alerts`; target, `event`, `status` (`sent`, `throttled`, `capped`, `no_sender`, `error`), `request_id` (pg_net's), `created_at` |

Issue rules, applied by `crashlytics_ingest` for each crash, and by
`crashlytics_symbolicate` for a crash it moves to another issue:

- Find the issue by `fingerprint`, or create it with the crash's title,
  subtitle and kind.
- Bump `crash_count`, `last_seen_at`, `last_version`; set `fatal` if the crash
  is fatal.
- A `closed` issue that gets a new crash that happened at or after its
  `closed_at` (any new crash when `closed_at` is null) becomes `regressed`; a
  crash from before it was closed (a native report read late, a batch kept
  offline) is counted and leaves it closed. A `muted` issue stays muted.

Other functions (all `set search_path = ''`):

| Function | Who may call | Does |
|---|---|---|
| `crashlytics_is_admin()` | authenticated | true when `auth.uid()` is in `crashlytics_admins` |
| `crashlytics_dash_*(…)` | authenticated, admins only (others get `42501`) | the dashboard's reads, and its changes of issue statuses, settings and alert targets (defined in the dashboard section of the SQL file, section 9) |
| `crashlytics_unsymbolicated(p_build_id text default null, p_limit int default 100, p_after_occurred_at timestamptz default null, p_after_id uuid default null)` | service_role | whole rows (so `app_package` too) of the crashes with `obfuscated = true` and no `symbolicated_stack_trace`, of build `p_build_id` or all, ordered by `(occurred_at, id)`, at most `p_limit`. For the next page pass the `occurred_at` and `id` of the last row, so crashes that cannot be symbolicated do not come back; `p_after_occurred_at` alone starts after every crash at that time |
| `crashlytics_symbolicate(p_crash_id uuid, p_stack_trace text, p_frames jsonb, p_fingerprint text, p_title text, p_subtitle text, p_exception_type text default null)` | service_role | stores the readable trace (at most 128 KiB) as `symbolicated_stack_trace`, replaces frames, fingerprint, title and subtitle (at most 200 characters each), and `exception_type` (at most 1024) when given; moves the crash to the issue of the new fingerprint (created if needed), which counts it and regresses by the issue rules above as for a new crash, the old issue's count drops and an issue left with no crashes is deleted. Returns the crash's issue id. `22023` for an argument out of these limits, `P0002` for an unknown crash, `40001` (call again) when another call moved it meanwhile |
| `crashlytics_prune()` | service_role (and pg_cron) | deletes the installs not seen for `retention_days` (with their user properties; one that calls again starts over as new), events, traces, sessions (by `started_at`) and crashes older than that, then issues with no crashes left, then alerts older than that |
| `crashlytics_threshold_alerts()` | service_role (and pg_cron) | alerts on what the last hour adds up to (section 3.2) |

`crashlytics_ingest`, `crashlytics_symbolicate` and `crashlytics_prune` lock
rows in one order, installs, sessions, issues (by `fingerprint`), crashes, so
they never deadlock each other; an alert locks the settings row, after those,
and `crashlytics_threshold_alerts` locks its issues before it too.
`crashlytics_symbolicate` reads the crash before locking its issues; when
another call moved the crash in between, it changes nothing and fails with
`40001`: call it again.

`supabase/crashlytics.sql` is re-runnable: running it twice changes nothing
that is already right.

### 3.1 Alerts

A trigger on `crashlytics_issues` alerts when an issue gets its first crash
(`new`) and when a closed one becomes `regressed`, whether
`crashlytics_ingest` or `crashlytics_symbolicate` did it. Never for a further
crash, a duplicate or a muted issue. For each enabled target whose `events`
has the event, unless it is `fatal_only` and the issue is not `fatal`, a row
of `crashlytics_alerts` says what happened. An issue, neither closed nor
muted, that becomes `fatal` after its first crash is `new` to the `fatal_only`
targets, so its `crash_count` may be more than 1:

| `status` | When |
|---|---|
| `throttled` | The same issue was `sent` to the same target in the last hour, by this trigger |
| `capped` | `max_alerts_per_hour` alerts were `sent` in the last hour, to all targets together |
| `no_sender` | pg_net is not installed |
| `error` | Building or queuing the request failed; the Postgres log says why |
| `sent` | Handed to pg_net, which posts it once, 5 s at most, after the transaction commits |

An alert that fails never fails the ingest. The link is `dashboard_url`
followed by `?issue=<id>`, which the dashboard opens after sign-in.

A `slack` target gets `text` and `blocks`, a `discord` one an embed with
`allowed_mentions.parse` empty. The title and subtitle, which anyone with the
anon key can write, are escaped in both. A `webhook` target gets the target's
`headers` and:

```json
{ "v": 1, "event": "new",
  "issue": { "id": 42, "title": "cart.dart - CartPage.build",
             "subtitle": "StateError: Bad state: No element", "kind": "dart",
             "fatal": true, "status": "open", "first_version": "1.4.0",
             "last_version": "1.4.0", "crash_count": 1 },
  "crash": { "id": "uuid", "platform": "android", "app_version": "1.4.0",
             "app_build": "37", "os_version": "15 (API 35)", "model": "Pixel 8",
             "occurred_at": "2026-12-11T14:03:07.123456+00:00" },
  "url": "https://<your dashboard>/?issue=42" }
```

`crash` is the issue's latest; any field of it and `url` may be null. Issue 0
is a test sent from the dashboard. A receiver ignores fields it does not know;
a change that breaks one is a new `v`. No alert carries `user_id`,
`install_id`, custom keys or logs.

A `slack` URL starts with `https://hooks.slack.com/`, a `discord` one with
`https://discord.com/api/webhooks/` (or `discordapp.com`), and a `webhook` one
is `https://` and a host name with a dot, so not `localhost` or an IP address:
the database makes the request.

### 3.2 Threshold alerts

`crashlytics_threshold_alerts()` alerts on the last hour, by the app's clock
and up to the server's `now()`. Where pg_cron exists, the SQL file schedules it
every 5 minutes as the job `crashlytics_alerts`, as it schedules
`crashlytics_prune`. It has two events, sent to the enabled targets whose
`events` has them, whatever `fatal_only` says:

- `velocity`: an `open` or `regressed` issue whose fatal crashes in an app
  version reach `velocity_percent` of the sessions that version started, once
  it started `velocity_min_sessions`. Never a `muted` or `closed` issue.
- `trace`: a row of `crashlytics_trace_alerts` whose percentile of
  `duration_ms`, computed as the Performance page does, is above
  `threshold_ms` in an app version with at least `min_count` such traces. The
  rows are edited in SQL.

When several versions are over, the alert is of the one with the most crashes
or traces. Each issue and each rule is `sent` to a target once an hour at most,
apart from the `new` and `regressed` alerts of the issue, and all of them count
for `max_alerts_per_hour`. The `status` is as above, but one already sent in
the hour is not logged as `throttled`, and a `capped`, `no_sender` or `error`
one is tried again at the next run and logged once an hour.

The message carries the rule, the value and the app version. The link of a
`velocity` alert is that of the issue; a `trace` one has `?page=performance`,
which opens the Performance page. To a `webhook` target, `velocity` is the body
of section 3.1, where `crash` is the latest fatal one of that version, plus:

```json
{ "velocity": { "app_version": "1.4.0", "fatal_crashes": 12, "sessions": 400,
                "percent": 3, "threshold_percent": 1 } }
```

A `trace` has no `issue` or `crash`:

```json
{ "v": 1, "event": "trace",
  "trace": { "kind": "app_start", "name": "cold_start", "percentile": 90,
             "threshold_ms": 3000, "value_ms": 3412.5, "app_version": "1.4.0",
             "count": 250 },
  "url": "https://<your dashboard>/?page=performance" }
```

`app_version` is null for an app that has none. So that no receiver gets a body
without an issue unasked, a target from before these events keeps the `events`
it had; a new one has all four.

### 3.3 Live view

With the setting `live_enabled` on, each call of `crashlytics_ingest` that
stored something sends one private Supabase Realtime Broadcast, with
`realtime.send`, to the topic `crashlytics:live`, as the event `items`:

```json
{ "install_id": "8f1c…", "platform": "android",
  "items": [ { "id": "…", "type": "event", "name": "purchase",
               "params": { "value": 9.9, "currency": "BRL" },
               "app_version": "1.4.0",
               "at": "2026-12-11T14:03:07.123456+00:00" } ] }
```

- `items` are the valid ones of the call, in its order. A call of only
  duplicates sends nothing; a duplicate in a call with new items is sent again
  with the same `id`.
- `name` is the name of an event, a user property or a trace, the
  `exception_type` of a crash, and null for a session. `params` is null for all
  but events. No `user_id`, message, key or log is sent.
- A broadcast that fails never fails the ingest.

Only admins may join the topic. Where the schema `realtime` exists, the SQL file
creates three policies on `realtime.messages`: one lets `crashlytics_is_admin()`
read, and two restrictive ones keep every other user and role from reading or
writing this topic whatever other policy the project has. They leave the other
topics alone.

## 4. Storage on the device

shared_preferences keys (prefix `supabase_crashlytics.`):

| Key | Value |
|---|---|
| `install_id` | UUID |
| `session` | `{"id", "last_seen"}` |
| `queue` | JSON list of queued items |
| `user_id` | the last identifier set |
| `consent.crash`, `consent.analytics`, `consent.performance` | bool; absent = the option passed to `initialize` |
| `last_app_version` | for `app_update`: the version that ran last, stored on the first launch and then only once its `app_update` is queued, so a dropped one is reported later |
| `first_open_done` | bool, stored once `first_open` is queued (after the queue holding it), so a crash in between logs it at the next launch |
| `crashed_last_run` | bool, set when a fatal Dart crash is queued |

Queue limits: 1000 items or 2 MiB serialized. When full, drop the oldest
`event` first, then the oldest `trace`, then `user_property`, then `session`,
and crashes last. An item recorded with the `id` of a queued one replaces it.

Custom keys and logs are kept in memory for the run, never under keys of
their own. They are copied into every crash item, which stays in the queue
until it is sent or deleted (held while crash collection is off), and through
`setMetadata` into native reports, which stay in their files until the next
launch queues them. Android also keeps the last `setMetadata` payload in the
plugin's own SharedPreferences, for an ANR read at the next launch.

A new `install_id` (`resetAnalyticsData()`) starts a new session too: the
server ignores a `session` sent again under another install.

Consent:

- Crash collection off: crashes are still recorded and kept, but not sent.
  `sendUnsentReports()` sends them once, `deleteUnsentReports()` drops them,
  `checkForUnsentReports()` says whether there are any.
- Analytics or performance off: nothing of that kind is recorded, and what is
  already queued of that kind is dropped.
- Turning a kind off, `deleteUnsentReports()` and `resetAnalyticsData()` also
  stop the calls of a running flush that have not started: each call, and
  each half sent again after a timeout, takes only the items still queued and
  sendable when it starts. Only a call already on the wire may still carry
  them.
- The kinds: `crash` items are crashes; `event`, `user_property` and `session`
  are analytics; `trace` is performance. Sessions follow analytics consent, so
  crash-free numbers only cover users with analytics on, as with Firebase
  Crashlytics.

## 5. Native bridge

Method channel `supabase_crashlytics` (Android and iOS only; on the other
platforms the Dart side skips every call).

| Method | Arguments | Returns |
|---|---|---|
| `initialize` | `{"reports_dir_name": "supabase_crashlytics"}` | `{"os_version", "model", "manufacturer"}`, after installing the JVM/NSException handler, the signal handler and (Android 11+) reading the ANRs since the last launch into reports |
| `setMetadata` | `{"install_id", "session_id", "user_id", "keys", "logs", "app": {"version", "build", "package", "revision"}}` (`revision` only when the app sets one) | `null`; replaces the copy the native handlers write into reports |
| `pendingReports` | none | list of `{"id": "<file name without .json>", "json": "<file content>"}`, oldest first, so a report that is not valid JSON can still be deleted |
| `deleteReports` | `{"ids": [...]}` | `null`; ids that are not UUIDs are ignored, so no path can be built from them |
| `crash` | `{"kind": "jvm" \| "nsexception" \| "signal" \| "anr"}` | never returns for a crash; for `anr`, blocks the main thread for 10 s. Test helper for the example app and the e2e tests |

The Dart side calls `setMetadata` after `initialize` and then at most every
250 ms while keys, logs, the user or the session change. It is a throttle, not
a trailing debounce: the first change starts a 250 ms timer, changes during it
ride along, and the timer sends the latest values, so steady changes (a log
line every 100 ms) never hold the copy back.

Report files: Android `context.filesDir/supabase_crashlytics/reports/`, iOS
`Library/Application Support/supabase_crashlytics/reports/`. Each report is
written to `<id>.tmp` and renamed to `<id>.json`, so a half-written file is
never read. Files older than 30 days are deleted at `initialize`.

Android also keeps the last `setMetadata` JSON and the process id in the
plugin's own SharedPreferences file (`dev.devfrs.supabase_crashlytics`), so an
ANR read at the next launch gets the metadata of the run that hung.

### 5.1 Native report file

```json
{
  "v": 1,
  "id": "uuid",
  "kind": "signal",
  "fatal": true,
  "at_ms": 1765459200123,
  "exception_type": "SIGSEGV",
  "message": "SEGV_MAPERR at 0x0000000000000010",
  "thread": "main",
  "stack_trace": "text, one frame per line",
  "frames": [ { "module": "/data/app/~~x==/com.example-y==/lib/arm64/libapp.so",
                "address": "0x7a3c1e26d7", "offset": "0x1e26d7",
                "symbol": null, "file": null, "line": null } ],
  "images": [ { "name": "/data/app/~~x==/com.example-y==/lib/arm64/libapp.so",
                "base": "0x7a3c000000", "build_id": "c0ffee…" } ],
  "metadata": { …the last setMetadata payload… }
}
```

- `module` and `images[].name` are the full path the loader reports
  (`dl_iterate_phdr`, dyld), so section 6 can tell the app's code from the
  system's. Fingerprints and titles use only the file name, which is the same
  on every install. Addresses, offsets and bases are `0x` plus lowercase hex
  without padding; `build_id` is lowercase hex (Mach-O UUIDs without dashes),
  or `null` for a module without one. `metadata` is `{}` until the first
  `setMetadata`.

- `kind`/`exception_type`: `jvm` with the exception class; `nsexception`
  with the exception name; `signal` with `SIGSEGV`, `SIGBUS`, `SIGABRT`,
  `SIGILL`, `SIGFPE` or `SIGTRAP`; `anr` with `ANR`.
- `jvm`: `exception_type`, `message` and `frames` come from the root cause
  (the innermost `Caused by`), so crashes group by what went wrong rather than
  by the wrapper; `stack_trace` keeps the whole chain. Frames have `symbol`
  `class.method`, `file`, `line` (null when unknown) and no module, address or
  offset.
- `signal`: `message` is the `si_code` name and, for a fault, the address
  (`SEGV_MAPERR at 0x0000000000000010`, padded to the pointer width); a signal
  sent by `kill`/`raise`/`abort` has the code alone (`SI_TKILL`). Frame 0 is
  the pc of the interrupted code; the others are return addresses, not moved
  back to the call instruction. `stack_trace` has one line per frame,
  `#00 pc 0x<offset, pointer width>  <module> (BuildId: <id>)`, like a tombstone.
- `anr` (Android 11+, from `ApplicationExitInfo` with `REASON_ANR`, read at the
  next `initialize`): `at_ms` is when the process ended, `message` the exit's
  description, `stack_trace` its trace (at most 128 KiB), `frames` the `at`
  lines of the `"main"` thread. The `id` is derived from the install's
  `lastUpdateTime`, the pid and the timestamp, so an exit read twice is one
  crash on the server. `metadata` is the one kept from the process that hung
  (same pid), `{}` otherwise. Exits from before the package was last updated
  are skipped.
- `images` lists the modules the frames point into, so the offset of each
  frame can be symbolicated later; empty for `jvm` and `anr`. `build_id` is
  null for a module without one.
- The Dart side turns a report into a `crash` item: `id`, `kind`, `fatal`,
  `at` from `at_ms`, `user_id`/`session_id`/`keys`/`logs`/`app` from
  `metadata`, and `build_id` of the module of the first in-app frame.
  `obfuscated` is true when any native frame has no symbol, and for `jvm` and
  `anr` reports read by a release build (R8 may have renamed the classes;
  `retrace` leaves readable names as they are). The Dart side applies the
  limits of section 2.2; on the device only Android's `jvm` and `anr` reports
  are capped (stack trace 128 KiB, message 4 KiB, 256 frames), so a report
  file stays bounded.
- After an uncaught NSException, the iOS handler restores the previous
  SIGABRT action before chaining, so the `abort()` that follows does not
  produce a second report.

### 5.2 C signal handler (`src/`)

Shared by Android (CMake) and iOS (a separate C target of the Swift package,
whose forwarder files `#include` the sources, as the Flutter FFI plugin
template does).

```c
// src/sbc_crash.h
int  sbc_install(const char *reports_dir);   // 0 on success
void sbc_set_metadata(const char *json);      // copies; called off the signal path
void sbc_refresh_images(void);                // re-snapshots loaded modules
```

- Handlers for SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP, on an
  alternate signal stack (`sigaltstack`), installed with `SA_SIGINFO |
  SA_ONSTACK`, keeping the previous handlers.
- Inside the handler only async-signal-safe work: unwind into a fixed array
  (at most 128 frames), format numbers into a stack buffer, `open`, `write`,
  `close`, `rename`. No `malloc`, no `printf`, no locks. Strings that need
  escaping (module names, metadata) are escaped when they are captured, not
  in the handler. The one exception is the unwinding off arm64:
  - arm64 (Android and Apple) walks the frame-record chain (`x29`) from the
    signal context, each read through a pipe so a bad pointer ends the walk;
    it takes no lock and crosses Dart AOT frames.
  - arm, x86 and x86_64 omit the frame pointer by default, so a frame-pointer
    walk would stop after a frame or two there. They use `_Unwind_Backtrace`,
    which reads the unwind tables and crosses the signal frame but is not
    formally async-signal-safe (it can take the loader lock): the price of
    getting frames at all on those architectures, mostly emulators and old
    devices on Android. It does not cross Dart AOT frames (`libapp.so` has no
    unwind tables).
- After writing, restore the previous action of that signal and send the
  signal again with its original siginfo (`rt_tgsigqueueinfo` to the same
  thread on Linux and Android), delivered as the handler returns, so the
  system crash report (tombstone, iOS crash log) still happens with the real
  fault address and code, asynchronous faults (`SEGV_MTEAERR`,
  `BUS_MCEERR_AO`) included. Darwin cannot send a siginfo: a fault runs into
  the previous handler again when the handler returns, any other signal is
  raised. Should the previous handler recover, the process goes on with the
  other signals still handled and metadata updates working.
- A second signal while the handler runs goes straight to the previous
  handler.
- Three descriptors on `/dev/null`, opened by `sbc_install` and closed first
  thing in the handler, leave room for the report and the unwinder in a
  process that ran out of descriptors.
- The module table holds at least 1024 images (an iOS process has several
  hundred dyld images) with paths of up to 511 bytes; the metadata buffer holds
  1 MiB, more than the largest payload the limits of section 2.2 allow, and
  is never cut in the middle of a JSON value: a longer one is replaced by
  `{"truncated":true}`.
- On Apple platforms a thread's alternate stack is its own, so `sbc_install`
  also calls `sbc_apple_install_thread_altstacks()` (`src/sbc_apple.h`): a
  libpthread introspection hook gives every thread that starts afterwards a
  64 KiB alternate stack, freed when the thread exits. Threads already running
  at `initialize` (the Flutter engine's) keep what they have.

## 6. Fingerprint

One Dart function, `lib/src/crash/fingerprint.dart`, used by the client and
by the symbolize command, so a crash groups the same way before and after
symbolication.

1. Frames are marked `in_app`: Dart frames whose package is one of the app's
   packages (`CrashlyticsOptions.inAppPackages`; by default the root package,
   computed once at `initialize`: the package of the first frame of
   `StackTrace.current` in the call to `SupabaseCrashlytics.initialize` that
   has a package other than `flutter` and `supabase_crashlytics`, which is
   the app's code calling it; no Dart frame is in-app when there is none);
   native frames whose module path is inside the app and whose file name is
   not `libflutter.so` or `Flutter` (Apple: the path contains `.app/`;
   Android, with `app.package` known: the path contains `/<app.package>-` or
   starts with `/data/data/<app.package>/` or `/data/user/<n>/<app.package>/`,
   and only without it any path under `/data/` or `/mnt/expand/`, as Play
   services modules, an updated WebView and ART live there too); frames of
   the non-symbolic Dart format (module exactly `libapp.so` or `App`,
   without a path: the app's AOT snapshot); JVM and ANR frames whose class
   name starts with the app's package (`app.package`) or with an
   `inAppPackages` entry followed by a dot.
2. Significant frames: the first 5 `in_app` frames; if there are none, the
   first 5 frames.
3. Frame key: Dart `file#symbol` (no line, no column); native with a symbol
   `module#symbol`; native without a symbol `module+offset`.
4. Kind group: `dart` for `dart` and `flutter`; the kind otherwise.
5. `fingerprint = sha256(kind_group + "\n" + exception_type + "\n" +
   frame keys joined by "\n")`, lowercase hex.
6. `title`: the top significant frame as `<file name> - <symbol>` (native:
   `<module> - <symbol or offset>`); `subtitle`: `<exception_type>:
   <message>`; both cut to 200 characters.

A crash recorded without a stack (null or empty) gets the stack of the code
that called the package: for `recordError`, `recordFlutterError` and
`recordFlutterFatalError` the app's call site, for a Flutter error reported
without one the framework code that called `FlutterError.onError`. The
package's own frames are cut from the top by position, not by name, so that
an obfuscated build, whose frames have no names, gets the same. An error that
reaches the zone of `runGuarded`, `PlatformDispatcher.onError` or the isolate
error listener without a stack has no caller to stand in: it is recorded with
no frames and no `stack_trace`, so its fingerprint is the kind group and the
exception type.

Obfuscated Dart traces (`--obfuscate --split-debug-info`) are parsed from the
`virt` offsets of the non-symbolic trace format, with `build_id` read from the
header; their frames are native-style (`module` = `libapp.so` / `App`,
`offset`), `obfuscated = true`.

## 7. HTTP metrics

`CrashlyticsHttpClient(inner)` is an `http.BaseClient`. Pass it to
`Supabase.initialize(httpClient: …)` or use it directly. It records one
`http` trace per request (section 2.2) and never records requests whose path
ends in `/rest/v1/rpc/crashlytics_ingest`. The uploader sends through the
Supabase client the app passed to `initialize`; if that client uses a
`CrashlyticsHttpClient`, the exclusion above keeps ingest out of the metrics.

## 8. Symbolication

`dart run supabase_crashlytics:symbolize` runs on a developer machine or in
CI with the service role key, reads `crashlytics_unsymbolicated` in keyset
pages (after the last row's `occurred_at` and `id`), and for each crash:

| Kind | Tool | Input |
|---|---|---|
| `dart`/`flutter` obfuscated | `flutter symbolize` | `--split-debug-info` directory, the `.symbols` file matched by build ID |
| `jvm`/`anr` with R8 | `retrace` (Android SDK cmdline-tools) | `mapping.txt`, only for crashes of `--app-version` and `--app-build` |
| `signal` on Android | `llvm-symbolizer` (NDK) | unstripped `.so` files, matched by build ID |
| `signal`/`nsexception` on iOS | `atos` (macOS only) | dSYM bundles, matched by UUID |

- A `jvm` crash is read from its root cause (the innermost `Caused by:`, with
  the frames that `... n more` stands for), an `anr` from the main thread of
  its dump, as section 5.1 reports them. The retraced class of the root cause
  is passed as `p_exception_type`.
- Native frames after the first, and every frame of an `nsexception`, are
  return addresses: the instruction before each is looked up. Android offsets
  get the vaddr of the library's first `PT_LOAD` added. On arm64, a frame 1
  that resolves to the same function as frame 0 (the link register) is
  dropped.
- Other modules of the same build are matched by file name next to the
  build-ID match; a native crash without a build ID by file name in the ABI
  directory it ran from. A build ID that no file has skips the crash.

Then it recomputes frames (`in_app` included), fingerprint, title (cut to 200
characters) and subtitle with the functions of section 6 and calls
`crashlytics_symbolicate`, again up to 3 times when it answers `40001`. The
in-app packages are the `name` of the `pubspec.yaml` the command runs next to,
plus each `--in-app-package` (repeatable) for an app that sets
`inAppPackages`, so the symbolicated crash groups like the original;
`app_package`, when the row has it, marks the app's JVM classes.

## 9. Dashboard

`example/dashboard/` is a Flutter web app. It asks for the project URL and
anon key (kept in the browser), signs in with Supabase Auth, calls
`crashlytics_is_admin()` to show a signed-in user who is not an admin the SQL
that makes them one, and reads through `crashlytics_dash_*` functions, so
a signed-in user who is not in `crashlytics_admins` sees nothing. It is deployed to GitHub Pages and works
with any project that ran `supabase/crashlytics.sql`.

A frame of a crash links to its line in the app's repository when the setting
`source_url_template` is set, such as
`https://github.com/acme/shop/blob/v{version}/lib/{path}#L{line}`. The
placeholders are `{version}`, `{build}` and `{revision}` (the crash's
`app_version`, `app_build` and `app_revision`), `{package}` and `{line}` (the
frame's) and `{path}` (the frame's `file` after `package:<package>/`). Values
are percent-encoded, except `/` in `{path}`. Only a frame with `in_app` true, a
`file` that starts with `package:<package>/` and a `line` links, and only when
every placeholder has a value. Frames come from whoever has the anon key, so
the scheme and host are always the template's, and a path with a `.` or `..`
segment gives no link. `crashlytics_dash_set_settings` changes the setting and
refuses a template that breaks these rules with `22023`; `retention_days` and
`max_calls_per_minute` are changed only in SQL.

Active users (DAU, WAU, MAU, the daily active users of the Overview, the users
of the user properties and the `crashlytics_dau` view) are installs with a
session that started in the window. Events do not count: reading the events
table, the largest, for a 30-day MAU on every Overview would be the slowest
query of the dashboard. Sessions follow analytics consent (section 4), as the
crash-free numbers do.

The events in the setting `key_events` are the key events:
`crashlytics_dash_set_key_event` marks and unmarks one, and the Overview gives
each its count, its users and its conversion rate: of the installs active in
the range, the share with the event in the range. An install with the event
and no session in the range counts as a user of it, not in the rate.

The Settings page adds, changes, tests and deletes alert targets (section 3.1)
with `crashlytics_dash_set_alert_target`, `_test_alert_target` and
`_delete_alert_target`. `crashlytics_dash_alert_targets` lists them with only
the scheme, host and last 4 characters of the URL, and never the headers. A
target moved to another host needs its headers again, so an admin cannot read
them by sending them to a server of theirs. `dashboard_url`,
`max_alerts_per_hour`, `velocity_percent`, `velocity_min_sessions`,
`live_enabled` and the rows of `crashlytics_trace_alerts` are changed only in
SQL.

The Live page reads `live_enabled` with `crashlytics_dash_settings` and, when it
is on, listens to the topic of section 3.3 while it is open. It is the only page
that reads anything but `crashlytics_dash_*` functions.

The Events and Performance functions (`crashlytics_dash_events`, `_event`,
`_performance`, `_trace`) read every event or trace of the range through an
index, so their cost grows with the traffic in the range, and so does the
Overview's with that of the key events. Daily rollup tables
are future work. Sums of metrics are numeric, so values near 1e308, which
ingest accepts, add up without overflowing; percentiles are doubles.
