# Limits

Every limit, where it is enforced, and what happens past it. The server's
limits are in [`supabase/crashlytics.sql`](database.md); the client's are in
the [contract](contract.md), sections 2 to 5.

Past a limit, one of four things happens:

- **Batch refused.** `crashlytics_ingest` raises `22023` with
  `crashlytics: <reason>` and stores nothing. The app drops that call's items
  and does not send them again.
- **Item rejected.** The item is skipped and listed in the answer's
  `rejected` as `{"index": <0-based>, "reason": "<type> <field>"}`; the rest of
  the batch is stored.
- **Waits.** Nothing is lost: the items stay queued and are sent later.
- **Cut on the device.** The client or the native handler shortens the value
  before sending, so the server never sees it too long.

Lengths are in characters, except where it says bytes (of UTF-8).

## Per call

| Limit | Value | Where | Past it |
|---|---|---|---|
| Batch size | 1 MiB (1048576 bytes of the batch's JSON text, `octet_length(p_batch::text)`) | Server | Refused: `batch larger than 1 MiB` |
| Items per call | 1 to 500 | Server | Refused: `no items`, `more than 500 items` |
| What the client sends per call | At most 500 items and 900 KiB | Client | It splits the queue into several calls |
| Batch shape | An object with `"v": 1` and a UUID `install_id` | Server | Refused: `batch is not an object`, `unknown v`, `no valid install_id` |
| `app` | An object; `version`, `build`, `package` each a string of at most 256 characters or `null` | Server; the client cuts them to 256 | Refused: `invalid app` |
| `device` | An object; `platform` one of `android`, `ios`, `web`, `macos`, `windows`, `linux`; `os_version`, `model`, `manufacturer`, `locale` each a string of at most 256 characters or `null` | Server; the client cuts them to 256 | Refused: `invalid device` |
| Calls per install | `max_calls_per_minute` (default 60) a minute | Server | Waits: nothing stored, `retry_after_s` says how long |
| Request timeout | 10 seconds | Client | Waits: retried with backoff from 5 seconds, doubling up to 10 minutes, ±20% jitter |

A refused batch is checked before the rate limit, so it does not count toward
it.

## Every item

| Field | Rule | Where | Past it |
|---|---|---|---|
| The item | A JSON object | Server | Rejected: `not an object` |
| `type` | `session`, `event`, `user_property`, `crash` or `trace` | Server | Rejected: `type` |
| `id` | A UUID | Server | Rejected: `id` |
| `session_id` | A UUID or `null` | Server | Rejected: `session_id` |
| `at` | ISO 8601 with seconds and an offset: `2026-12-11T14:03:07.123Z`, `…-03:00`; at most 9 decimals; offset `Z`, `±hh`, `±hhmm` or `±hh:mm` with hours up to 14; a real date from year 1 | Server | Rejected: `at` |
| `at` in the future | More than 24 hours ahead of the server | Server | Stored as `now()` |
| `user_id` | A string of at most 256 characters, or `null` | Server | Rejected: `user_id` |
| `app` | Absent, `null`, or an object like the batch's | Server | Rejected: `app` |
| Numbers | `0`, or an absolute value between 1e-307 and 1e308 (what a double holds) | Server | Rejected: the field's reason |
| Unknown keys | Ignored | Server | Nothing |

## Per item type

| Item | Limit | Where | Past it |
|---|---|---|---|
| `session` | `session_id` equals `id` | Server | Rejected: `session session_id` |
| `session` | `last_seen_at` a valid time like `at`; earlier than `at` is stored as `at` | Server | Rejected: `session last_seen_at` |
| `event` | `name` matches `^[A-Za-z][A-Za-z0-9_]{0,39}$` (1 to 40 characters) | Server | Rejected: `event name` |
| `event` | `first_open`, `session_start`, `screen_view`, `app_update` are logged by the client only | Client | The client refuses them; the server accepts them |
| `event` | `params`: at most 25 keys matching the name pattern; values strings of at most 100 characters, numbers or booleans; no `null`, objects or lists | Server | Rejected: `event params` |
| `user_property` | `name` matches `^[A-Za-z][A-Za-z0-9_]{0,23}$` (1 to 24 characters) | Server | Rejected: `user_property name` |
| `user_property` | `value` present: a string of at most 36 characters, or `null` to remove it | Server | Rejected: `user_property value` |
| `user_property` | At most 25 properties per install; changing or removing one is always allowed | Server | Rejected: `user_property limit` |
| `crash` | `fatal` a boolean; `kind` one of `dart`, `flutter`, `jvm`, `nsexception`, `signal`, `anr`; `exception_type` a string | Server | Rejected: `crash fatal`, `crash kind`, `crash exception_type` |
| `crash` | `message`, `reason`: at most 4096 bytes each, or `null` | Server | Rejected: `crash message`, `crash reason` |
| `crash` | `stack_trace`: at most 131072 bytes (128 KiB), or `null` | Server | Rejected: `crash stack_trace` |
| `crash` | `frames`: at most 256 objects; `symbol`, `file`, `package`, `module`, `address`, `offset` strings or `null`, `line`, `column` numbers or `null`, `in_app` a boolean or `null` | Server | Rejected: `crash frames` |
| `crash` | `fingerprint`: 64 lowercase hex characters | Server | Rejected: `crash fingerprint` |
| `crash` | `title` a string; `subtitle` at most 200 characters or `null` | Server; the client cuts the subtitle to 200 | Rejected: `crash title`, `crash subtitle` |
| `crash` | `obfuscated` a boolean or `null`; `build_id` a string or `null` | Server | Rejected: `crash obfuscated`, `crash build_id` |
| `crash` | `keys`: at most 64; keys at most 64 characters; values strings of at most 1024 characters, numbers or booleans (no `null`) | Server | Rejected: `crash keys` |
| `crash` | `logs`: at most 64 objects, each with an `at` like the item's and a `message` string of at most 1024 characters | Server; the client keeps the last 64 | Rejected: `crash logs` |
| `trace` | `kind` one of `custom`, `http`, `screen`, `app_start`; `name` at most 100 characters | Server | Rejected: `trace kind`, `trace name` |
| `trace` | `duration_ms` a number, at least 0 | Server | Rejected: `trace duration_ms` |
| `trace` | `attributes`: at most 16 keys, string values of at most 100 characters | Server | Rejected: `trace attributes` |
| `trace` | `metrics`: at most 32 keys, numeric values | Server | Rejected: `trace metrics` |

`params`, `attributes`, `metrics`, `keys`, `frames` and `logs` may be missing
or `null`: they are stored empty. `title`, `exception_type` and `build_id`
have no length limit of their own; the 1 MiB batch bounds them.

## On the device

| Limit | Value | Where | Past it |
|---|---|---|---|
| Queue | 1000 items or 2 MiB serialized | Client | Cut: the oldest `event` goes first, then the oldest `trace`, then `session`, crashes last |
| Flush | 30 seconds after the first unsent item, or 50 unsent items, or the app going to the background, a fatal Dart crash, the next launch | Client | Waits until then |
| Native metadata refresh | At most every 250 ms (trailing debounce) | Client | Waits: the latest change reaches the native side 250 ms later |
| Native report files | 30 days | Native (Android, iOS) | Deleted unsent at the next launch |
| Signal report frames | 128 | Native (C) | Cut: the deeper frames are left out |
| Signal report metadata | Under 256 KiB | Native (C) | Replaced by `{"truncated": true}`: that report has no user, session, keys or logs |
| Loaded modules mapped | 1024, each path up to 511 bytes once JSON-escaped | Native (C) | Cut: frames in modules past the 1024th have no module, longer paths are shortened |
| JVM and ANR reports | `stack_trace` 131072 characters, `message` 4096 characters, `frames` 256 | Native (Android) | Cut |
| ANR trace read | 131072 bytes | Native (Android) | Cut |

## Dashboard functions

| Limit | Value | Where | Past it |
|---|---|---|---|
| Range | `p_from` before `p_to`, both given, at most 400 days apart | Server | `22023`: `invalid range`, `range longer than 400 days` |
| Page size | `p_limit` at least 1, capped at 200 | Server | Under 1: `22023` `invalid page`; over 200: 200 rows |
| Page offset | `p_offset` at least 0 | Server | `22023` `invalid page` |
| Issue notes | 10000 characters | Server | `22023` `notes longer than 10000 characters` |
| Breakdowns | 10 values per breakdown or parameter, 25 parameters or properties, 16 attributes, 32 metrics | Server | Only the most frequent are listed |

[Dashboard SQL](dashboard-sql.md) has every parameter.

## Settings

| Setting | Default | Range |
|---|---|---|
| `retention_days` | 90 | At least 1 |
| `max_calls_per_minute` | 60 | At least 1 |
