# Security model

Your anon (publishable) key ships inside every install of your app. Assume
anyone can extract it and call your project with it. This page says what that
lets them do with supabase_crashlytics installed, and what keeps it in
bounds.

## What the anon key can do

With the anon key, signed in or not:

- **They can call `crashlytics_ingest`**, and nothing else of this package.
  It writes, never reads: its answer is the counts of what it stored and why
  it skipped items. Every batch and every item is validated
  ([Limits](limits.md)), and each install may call it at most
  `max_calls_per_minute` times a minute.
- **Signed-in users can call `crashlytics_is_admin()`**, which says whether
  they themselves are in `crashlytics_admins`, and the `crashlytics_dash_*`
  functions, which answer `42501` before reading anything unless they are.
- **They cannot listen to the [live view](dashboard.md#live-view).** Its
  Realtime topic is private, and restrictive policies keep everyone but the
  admins out, also when your project has a policy that opens every topic.
- **They cannot read or write any table.** Row level security is on with no
  policies on all twelve tables, and `anon` and `authenticated` have no
  privilege on them. Nobody can list crashes, events, installs or admins from
  an app.
- **They cannot read the views.** The five Studio views are
  `security_invoker` and only `service_role` (and `postgres`, their owner)
  may read them.
- **They cannot call the other functions**: `crashlytics_unsymbolicated`,
  `crashlytics_symbolicate` and `crashlytics_prune` are for `service_role`,
  and the validation helpers are for nobody.

Nothing else.

`crashlytics_ingest` and the `crashlytics_dash_*` functions are `security
definer`: they run as their owner so they can reach the tables the caller
cannot. Supabase's Security Advisor flags them as security definer functions
that `anon` or `authenticated` can execute. That is expected: they are the
only ways in, each checks its input (and the dash functions the caller) first,
and each runs with an empty `search_path`, so objects a caller creates cannot
stand in for the ones it reads.

**Who the user is comes from the JWT.** `crashlytics_ingest` stores
`auth.uid()` as the install's `auth_user_id` when the caller is signed in. A
client cannot fake it. The `user_id` an app sets is a label stored as text and
never trusted for anything; the dashboard's admin check reads `auth.uid()`
only.

## The rate limit

Each install may call `crashlytics_ingest` at most `max_calls_per_minute`
times a minute (setting, default 60). The count lives in the install's row:
a window starts at a call and lasts a minute, and every call in it adds one.
Past the limit, a call stores nothing and answers

```json
{"accepted": 0, "duplicates": 0, "rejected": [], "retry_after_s": 15}
```

with the seconds until the window ends, rounded up, at least 1. The app keeps
its items and waits that long. Calls of one install take turns on the row, so
two at once are both counted.

**What it does not do.** It limits one `install_id`. The install id is a UUID
the app makes up on its first launch, and so can a script: every new UUID is
a new install with its own minute. The rate limit slows a single install
that misbehaves (a bug that sends in a loop); it does not stop a script, let
alone a botnet. A batch refused with `22023` is refused before the counter,
so it is not counted either; it stores nothing.

## What an attacker with the anon key can do

Write junk, within the limits:

- **Made-up data.** Events, user properties, sessions, traces and crashes
  under install ids they make up. Each call holds at most 500 items and
  2 MiB; each item is checked against the [limits](limits.md). Your counts,
  crash-free rates and percentiles can be skewed.
- **Crashes in your issues.** The fingerprint is a hash of what a crash looks
  like (contract, section 6), so someone who reproduces it can add crashes to
  an existing issue, and a closed issue that gets a crash dated after it was
  closed (the date is theirs to choose) becomes `regressed`.
- **One install's data, if they know its id.** Install ids are random and only
  admins and the service role see them, but whoever has one can change that install's user
  properties, device fields and `user_id` label, and use up its rate limit so
  its real uploads wait. They cannot touch its sessions: a session id sent
  from another install is never updated.
- **Volume.** Each made-up install can send 60 calls of 2 MiB a minute by
  default. Your database grows until pruning catches up.
- **Alerts.** A made-up new issue [alerts](dashboard.md#alerts) your channels
  like a real one, with a title and message of their choice. It cannot ping
  anyone or hide a link behind other text in Slack and Discord, and at most
  `max_alerts_per_hour` (default 30) alerts are sent an hour. Once a flood used
  them up, real new issues do not alert until the hour is over; they are on
  the dashboard, and the log says `capped`. Made-up crashes and slow traces can
  trip a [threshold](dashboard.md#thresholds) too, within the same cap, and
  made-up sessions can keep one from being reached.
- **Realtime messages.** While `live_enabled` is on, each of their calls sends
  one, which counts against your plan's quota: turn it off when you are not
  testing.

They cannot read anything, sign in as anyone, change an issue's status or
notes, or delete data.

## Mitigations

- **Pruning.** `crashlytics_prune` deletes everything older than
  `retention_days` ([Database](database.md#retention)). It goes by the time the
  item claims, so junk backdated beyond your retention is deleted at the next
  run. A shorter retention bounds how much junk can pile up.
- **The rate limit**, against a runaway install. Lower `max_calls_per_minute`
  if your app sends less.
- **App Check**, below: the strongest of the three, and optional.
- **Watch the volume.** A sudden jump in new installs or events per minute in
  the [Studio views](dashboard-sql.md#views) is the sign to look at.

## App Check

[supabase_app_check](https://pub.dev/packages/supabase_app_check) makes the
app prove it is your build on a genuine device (Play Integrity on Android,
App Attest on iOS), and sends a short-lived token in the `x-app-check` header
of every request of the Supabase client. With it, you can refuse ingest calls
that do not come from your app. It is optional: crash reporting works without
it.

`crashlytics_ingest` is a function, so an RLS policy does not cover it.
PostgREST's pre-request function does: it runs before every Data API request
and can refuse one.

1. Set up supabase_app_check as its
   [README](https://github.com/Franklyn-R-Silva/supabase_app_check#setup-in-ten-minutes)
   says: its SQL file, its Edge Function, and its HTTP client passed to
   `Supabase.initialize`. Crash reports are sent through that same Supabase
   client, so they carry the token.
2. Read its
   [Before enforcing](https://github.com/Franklyn-R-Silva/supabase_app_check/blob/main/docs/recipes.md#before-enforcing):
   once this is on, every install of a version without App Check is refused.
3. In the SQL editor:

```sql
create or replace function public.crashlytics_require_app_check()
returns void
language plpgsql
stable
set search_path = ''
as $$
begin
  if current_setting('request.path', true) = '/rpc/crashlytics_ingest'
     and not app_check.verified() then
    raise exception 'crashlytics: app check required' using errcode = '42501';
  end if;
end;
$$;
-- PostgREST calls it as the role of each request, whichever that is.
grant execute on function public.crashlytics_require_app_check() to public;

alter role authenticator set pgrst.db_pre_request = 'public.crashlytics_require_app_check';
notify pgrst, 'reload config';
```

A call to `crashlytics_ingest` without a valid token now fails with `42501`
(HTTP 401 or 403). The app treats that like any database error other than
`22023`: it keeps the items and retries with backoff (contract, section 2.4),
so an install that has not got its token yet loses nothing while its queue
has room.

- **PostgREST runs one pre-request function.** If your project already has
  one, add the `if` above to it instead of replacing it.
- **GraphQL.** If the GraphQL API is enabled, pg_graphql exposes
  `crashlytics_ingest` as a mutation too, reached through `/rpc/graphql`.
  Add that path to the check (which then requires App Check for all GraphQL
  calls), or disable the extension if you do not use it.
- **Running `crashlytics.sql` again** leaves the pre-request function alone.

To turn it off:

```sql
alter role authenticator reset pgrst.db_pre_request;
notify pgrst, 'reload config';
drop function public.crashlytics_require_app_check();
```

App Check proves the request comes from your app on a real device. It does
not stop someone who runs your genuine app and feeds it junk, and it does not
make the data trustworthy: keep pruning on.

## The service role key

`service_role` reads every view and every table but
`crashlytics_alert_targets`, whose webhook URLs and headers are secrets, and
calls `crashlytics_unsymbolicated`, `crashlytics_symbolicate`,
`crashlytics_prune` and `crashlytics_threshold_alerts`. It cannot write the tables by hand, call
`crashlytics_ingest`, or call the `crashlytics_dash_*` functions.

The symbolize command needs it ([Symbolication](symbolication.md)). Keep it on
developer machines and in CI secrets. Its key bypasses row level security:
never put it in an app, and never in the dashboard.

## The dashboard

The dashboard signs in with Supabase Auth and reads only through the
`crashlytics_dash_*` functions, which check `crashlytics_admins` first, and, on
the Live page, a Realtime topic whose policies check it too. A
signed-in user who is not an admin sees nothing. It keeps the project URL and
the anon key in the browser, never the service role key.

An admin sees everything: user ids, custom keys, logs, event parameters. Make
admins only of people who may see that ([Database](database.md#dashboard-admins)).
Admins can change an issue's status and notes, and, for every admin, the
address that the frames of a crash link to
([Source links](dashboard.md#source-links)), which events are
[key events](dashboard.md#key-events), and where [alerts](dashboard.md#alerts)
go; nothing else. They choose any `https://` host name for an alert, and your
database makes the request, so add only admins you trust with that. The
dashboard shows only the host and last 4 characters of a target's URL and
never its headers; in the database both are plain text, for `postgres`.

## On the device

What the app recorded and has not sent yet is stored unencrypted on the
device: the queue in `shared_preferences`, native crash reports as JSON files
in the app's private directory until the next launch sends them
([Native crashes](native-crashes.md#where-reports-are-stored)), and on Android
the last custom keys and logs the native side received, for ANR reports.
Anyone with access to the device's files can read them. Do not log secrets in
custom keys or logs.

Report a vulnerability privately, as
[SECURITY.md](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/SECURITY.md)
explains, not in a public issue.
