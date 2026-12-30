# Limits

Every limit, where it is enforced, and what happens past it. The server's
limits are in [`supabase/crashlytics.sql`](database.md); the client's follow
the [contract](contract.md), sections 2 to 5.

Past a limit, one of five things happens:

- **Batch refused.** `crashlytics_ingest` raises `22023` with
  `crashlytics: <reason>` and stores nothing. The app drops that call's items
  and does not send them again.
- **Item rejected.** The item is skipped and listed in the answer's
  `rejected` as `{"index": <0-based>, "reason": "<type> <field>"}`; the rest of
  the batch is stored. The app does not send it again.
- **Cut on the device.** The client or the native handler shortens the value
  before it is queued, so the server never sees it too long.
- **Refused by the API.** The Dart call throws an `ArgumentError`, or, for
  events and user properties in a release build, drops the call with a
  `debugPrint`; for traces, the call is ignored with a `debugPrint`.
- **Waits.** Nothing is lost: the items stay queued and are sent later.

Lengths are in characters (Unicode code points), except where it says bytes
(of UTF-8).

## Per call

| Limit | Value | Where | Past it |
|---|---|---|---|
| Batch size | 2 MiB (2097152 bytes of the batch's jsonb as Postgres stores it, decompressed: `pg_column_size(p_batch \|\| '{}')`; never its text) | Server | Refused: `batch larger than 2 MiB` |
| What the client sends per call | At most 500 items and 900 KiB of compact JSON | Client | It splits the queue into several calls. Stored as jsonb, a batch is at most about 1.9 times its compact JSON, so 900 KiB stays under 2 MiB there |
| Items per call | 1 to 500 | Server | Refused: `no items`, `more than 500 items` |
| Batch shape | An object with `"v": 1` and a UUID `install_id` | Server | Refused: `batch is not an object`, `unknown v`, `no valid install_id` |
| `app` | An object; `version`, `build`, `package` each a string of at most 256 characters or `null`; `revision` one of at most 64 or `null` | Server; the client cuts them to 256, and leaves a longer revision out | Refused: `invalid app` |
| `device` | An object; `platform` one of `android`, `ios`, `web`, `macos`, `windows`, `linux`; `os_version`, `model`, `manufacturer`, `locale` each a string of at most 256 characters or `null` | Server; the client cuts them to 256 | Refused: `invalid device` |
| Calls per install | `max_calls_per_minute` (default 60) a minute | Server | Waits: nothing stored, `retry_after_s` says how long (the client waits at least 1 second) |
| Request time | 10 seconds, upload included | Client | Waits: the same items are sent again at once in two halves, halved again on another timeout; only one item that still times out alone is kept and backs off from 5 seconds, doubling up to 10 minutes, ±20% jitter |
| Statement timeout | The database's (`57014`) | Server | The client sends the same items again in two halves, and halves again; one item that still times out alone is dropped |

A refused batch is checked before the rate limit, so it does not count toward
it. Strings are sent with U+0000 and unpaired surrogates replaced by U+FFFD,
which jsonb cannot hold.

## Every item

| Field | Rule | Where | Past it |
|---|---|---|---|
| The item | A JSON object | Server | Rejected: `not an object` |
| `type` | `session`, `event`, `user_property`, `crash` or `trace` | Server | Rejected: `type` |
| `id` | A UUID | Server | Rejected: `id` |
| `session_id` | A UUID or `null` | Server | Rejected: `session_id` |
| `at` | `YYYY-MM-DDTHH:MM:SS`, an optional fraction of 1 to 9 digits, then `Z` or an offset `±HH`, `±HHMM` or `±HH:MM` of at most 14 hours; ASCII digits; a date that exists, from year 1 | Server | Rejected: `at` |
| `at` in the future | More than 24 hours ahead of the server | Server | Stored as `now()` |
| `user_id` | A string of at most 256 characters, or `null` | Server; setting a longer one throws an `ArgumentError` | Rejected: `user_id` |
| `app` | Absent, `null`, or an object like the batch's | Server | Rejected: `app` |
| Numbers | `0`, or an absolute value between 1e-307 and 1e308 (what a double holds) | Server | Rejected: the field's reason |
| Unknown keys | Ignored | Server | Nothing |

## Per item type

| Item | Limit | Where | Past it |
|---|---|---|---|
| `session` | `session_id` equals `id`; `last_seen_at` a valid time like `at` (earlier than `at` is stored as `at`); `engagement_ms` absent, `null` or a number from 0 to 9223372036854775807 | Server | Rejected: `session session_id`, `session last_seen_at`, `session engagement_ms` |
| `event` | `name` matches `^[A-Za-z][A-Za-z0-9_]{0,39}$` (1 to 40 characters) | Server and client | Rejected: `event name`; refused by `logEvent` |
| `event` | `first_open`, `session_start`, `screen_view`, `app_update` are logged by the package only | Client | Refused by `logEvent`; the server accepts them |
| `event` | `params`: at most 25 keys (default parameters included) matching the name pattern; values strings of at most 100 characters, numbers or booleans; no `null`, objects or lists | Server and client | Rejected: `event params`; refused by `logEvent` |
| `event` | Default parameters (`setDefaultEventParameters`): at most 23, so that an automatic event, which adds up to 2, still fits the 25 | Client | Refused by `setDefaultEventParameters`; the defaults stay as they were |
| `event` | `screen_name`, `screen_class` of a screen view: 100 characters | Client | Cut by the navigator observer |
| `user_property` | `name` matches `^[A-Za-z][A-Za-z0-9_]{0,23}$` (1 to 24 characters) | Server and client | Rejected: `user_property name`; refused by `setUserProperty` |
| `user_property` | `value` present: a string of at most 36 characters, or `null` to remove it | Server and client | Rejected: `user_property value`; refused by `setUserProperty` |
| `user_property` | At most 25 properties per install; changing or removing one is always allowed | Server | Rejected: `user_property limit` |
| `crash` | `fatal` a boolean; `kind` one of `dart`, `flutter`, `jvm`, `nsexception`, `signal`, `anr` | Server | Rejected: `crash fatal`, `crash kind` |
| `crash` | `exception_type`: a string of at most 1024 characters | Server; the client cuts it | Rejected: `crash exception_type` |
| `crash` | `message`, `reason`: at most 4096 bytes each, or `null` | Server; the client cuts them | Rejected: `crash message`, `crash reason` |
| `crash` | `stack_trace`: at most 131072 bytes (128 KiB), or `null` | Server; the client cuts it | Rejected: `crash stack_trace` |
| `crash` | `frames`: at most 256 objects; `symbol`, `file`, `package`, `module`, `address`, `offset` strings or `null`, `line`, `column` numbers or `null`, `in_app` a boolean or `null` | Server; the client keeps the top 256 | Rejected: `crash frames` |
| `crash` | `fingerprint`: 64 lowercase hex characters | Server | Rejected: `crash fingerprint` |
| `crash` | `title` a string, `subtitle` a string or `null`, each at most 200 characters | Server; the client cuts them | Rejected: `crash title`, `crash subtitle` |
| `crash` | `obfuscated` a boolean or `null`; `build_id` a string of at most 128 characters or `null` | Server; the client leaves a longer build id out | Rejected: `crash obfuscated`, `crash build_id` |
| `crash` | `keys`: at most 64; keys at most 64 characters; values strings of at most 1024 characters, numbers or booleans (no `null`) | Server and client | Rejected: `crash keys`. On the device, a 65th key is ignored, a longer value is cut, and a longer name or a value of another type makes `setCustomKey` throw an `ArgumentError`. A number a double cannot hold is sent as its text |
| `crash` | `logs`: at most 64 objects, each with an `at` like the item's and a `message` string of at most 1024 characters | Server; the client keeps the last 64 and cuts each to 1024 | Rejected: `crash logs` |
| `trace` | `kind` one of `custom`, `http`, `screen`, `app_start` | Server | Rejected: `trace kind` |
| `trace` | `name` at most 100 characters | Server; the client cuts it | Rejected: `trace name` |
| `trace` | `duration_ms` a number, at least 0 | Server; the client never sends less than 0 | Rejected: `trace duration_ms` |
| `trace` | `attributes`: at most 16 keys, string values of at most 100 characters | Server and client | Rejected: `trace attributes`. On the device, a 17th attribute or a longer value is ignored. An HTTP metric keeps 10 of the 16 for the app: the other 6 are its own (`method`, `status`, `host`, `path`, `content_type`, `error`) |
| `trace` | `metrics`: at most 32 keys, numeric values | Server and client | Rejected: `trace metrics`. On the device, a 33rd metric is ignored |

`params`, `attributes`, `metrics`, `keys`, `frames` and `logs` may be missing
or `null`: they are stored empty.

## On the device

| Limit | Value | Where | Past it |
|---|---|---|---|
| Queue | 1000 items or 2 MiB serialized | Client | Cut: the oldest `event` goes first, then the oldest `trace`, then `user_property`, then `session`, crashes last |
| Flush | 30 seconds after the first unsent item (`flushInterval`), 50 unsent items (any, with `debugView`), the app going to the background, a fatal Dart crash, the next launch | Client | Waits until then |
| Errors before `initialize` | The first 16 errors that reach `runGuarded` | Client | Printed only |
| Native metadata refresh | At most every 250 ms | Client | Waits: the latest values reach the native side when the 250 ms timer fires |
| Native report files | 30 days | Native (Android, iOS) | Deleted unsent at the next launch |
| Signal report frames | 128 | Native (C) | Cut: the deeper frames are left out |
| Native report metadata | Under 1 MiB | Native (C) | Replaced by `{"truncated": true}`: that report has no user, session, keys or logs |
| Loaded modules mapped | 1024, each path up to 511 bytes once JSON-escaped | Native (C) | Frames in modules past the 1024th have no module; longer paths are shortened |
| JVM and ANR reports | `stack_trace` 131072 characters, `message` 4096 characters, `frames` 256 | Native (Android) | Cut, so a report file stays bounded; the Dart side then applies the item limits above |
| ANR trace read | 131072 bytes | Native (Android) | Cut |

## Dashboard functions

| Limit | Value | Where | Past it |
|---|---|---|---|
| Range | `p_from` before `p_to`, both given, at most 400 days apart | Server | `22023`: `invalid range`, `range longer than 400 days` |
| Page size | `p_limit` at least 1, capped at 200 | Server | Under 1: `22023` `invalid page`; over 200: 200 rows |
| Page offset | `p_offset` at least 0 | Server | `22023` `invalid page` |
| Issue search | `p_query` at most 200 characters | Server | `22023` |
| Issue notes | 10000 characters | Server | `22023` `notes longer than 10000 characters` |
| `source_url_template` | 2048 characters | Server | `22023` `source_url_template longer than 2048 characters` |
| Alert target | `name` 1 to 100 characters; `url` 2048 characters, `https://` and the address of its kind; at most 20 `headers` with text values of at most 4096 characters | Server | `22023` |
| Breakdowns | 10 values per breakdown or parameter, 25 parameters or properties, 16 attributes, 32 metrics | Server | Only the most frequent are listed |

[Dashboard SQL](dashboard-sql.md) has every parameter.

## Symbolication

| Limit | Value | Where | Past it |
|---|---|---|---|
| `p_stack_trace` | 131072 bytes | Server | `22023` `stack_trace larger than 128 KiB` |
| `p_title`, `p_subtitle` | 200 characters | Server | `22023` |
| `p_exception_type` | 1024 characters | Server | `22023` |
| `p_frames` | As a crash item's `frames` | Server | `22023` `invalid frames` |

## Settings

| Setting | Default | Range |
|---|---|---|
| `retention_days` | 90 | At least 1 |
| `max_calls_per_minute` | 60 | At least 1 |
| `github_repo` | `null` | `owner/name`, by GitHub's rules for both |
| `source_url_template` | `null` | An `https://` address of at most 2048 characters |
| `key_events` | `{}` | Event names |
| `dashboard_url` | `null` | An `http://` or `https://` address of at most 2048 characters, without `?` or `#` |
| `max_alerts_per_hour` | 30 | At least 0 |
| `velocity_percent` | 1 | Above 0, at most 100 |
| `velocity_min_sessions` | 100 | At least 1 |
| `live_enabled` | `false` | `true` or `false` |

## Alerts

| Limit | Value | Where | Past it |
|---|---|---|---|
| Alerts of one issue to one target | 1 an hour | Server | Not sent, logged as `throttled` |
| Crash velocity of one issue, or one trace rule, to one target | 1 an hour | Server | Not sent, not logged |
| Trace rule | `percentile` 50, 90 or 95; `threshold_ms` at least 0; `min_count` (default 20) at least 1; one rule per `kind`, `name` and `percentile` | Server | The `insert` fails |
| Alerts in all | `max_alerts_per_hour` | Server | Not sent, logged as `capped` |
| Time for the target to answer | 5 seconds, once: pg_net does not retry | Server | The log on the Settings page shows the error |

## Live view

| Limit | Value | Where | Past it |
|---|---|---|---|
| Message size | Your plan's [Realtime limit](https://supabase.com/docs/guides/realtime/limits), 256 KB on Free: one message per ingest call | Supabase | The Live page may miss that call. It is stored |
| Items on the page | The latest 500, or with an install id the latest 500 of that install | Dashboard | The oldest leave the page |
| Kept in `realtime.messages` | 3 days | Supabase | Deleted by Realtime |
