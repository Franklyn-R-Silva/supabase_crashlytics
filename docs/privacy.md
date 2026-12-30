# Privacy and consent

Everything this package collects goes to your own Supabase project, into the
tables of [`supabase/crashlytics.sql`](database.md#tables). Nothing goes to a
third party, unless you add an [alert](dashboard.md#alerts) target: it gets the
title and subtitle of an issue, whose exception message may hold personal data,
and the platform, version, OS version and model of a crash, or the name,
version and duration of a slow trace, never a user or install id, custom keys
or logs. You are the controller of that data: this page lists what it is, how
long it stays, how to delete one user's, and what your store listings must say.

## What is collected

**On every row** (contract, section 2):

| Data | Where it is stored | Notes |
|---|---|---|
| Installation id | `install_id` on every table | A random UUID the package makes on the first launch, one per install. Not derived from the device or the user. |
| Session id | `crashlytics_sessions.id`, `session_id` on events, crashes and traces | A random UUID per session. |
| User identifier | `user_id` on installs, sessions, events and crashes | Only if the app sets one: text of its choice, at most 256 characters. `null` otherwise. The install keeps the one of its latest item, so it goes back to `null` when the app clears it. |
| Signed-in Supabase user | `crashlytics_installs.auth_user_id` | `auth.uid()` of the latest call made while a user was signed in to your project's Supabase Auth. Stored without the app doing anything, and kept after the user signs out. |
| Platform | `platform` on every table | `android`, `ios`, `web`, `macos`, `windows` or `linux`. |
| OS version | installs, crashes | Such as `15 (API 35)` or `18.2`. |
| Device model | installs, crashes | Such as `Pixel 8`; `null` where the platform does not give one. |
| Manufacturer | installs | Such as `Google`; `null` where the platform does not give one. |
| Locale | installs | Such as `pt_BR`. |
| Country | `crashlytics_installs.country` | Such as `BR`, of the latest call. From the request's IP if you load a [country database](database.md#countries), otherwise the region of the locale. |
| App version, build, package and revision | `app_version` on every table, `app_build` on installs, sessions and crashes, `app_package` and `app_revision` on crashes | The package name (`com.example.app`) is stored with each crash so that the [symbolize command](symbolication.md) can group it again; the other tables do not keep it. The revision is the commit of the build, only if the app sets `sourceRevision`. |
| Times | `occurred_at`, `started_at`, `last_seen_at`, `received_at` | When it happened (the device's clock) and when the server got it. |

**Per item type:**

| Item | Table | What it holds |
|---|---|---|
| `session` | `crashlytics_sessions` | When the session started and was last seen, how long the app was in the foreground, and whether a fatal crash ended it. |
| `event` | `crashlytics_events` | The event's name and its parameters (at most 25), as the app logged them. Automatic events: `first_open`, `session_start`, `screen_view` with the screen's name and class, `app_update` with the previous app version. |
| `user_property` | `crashlytics_installs.properties` | Name and value (at most 36 characters) of up to 25 properties per install, as they are now. |
| `crash` | `crashlytics_crashes` | Exception type, message and reason, the stack trace and its frames, the custom keys (at most 64) and the last log lines (at most 64) the app recorded before it, whether it was fatal, the build id. `crashlytics_issues` keeps the title and subtitle of an issue's first crash; the subtitle is `<exception type>: <message>`. |
| `trace` | `crashlytics_traces` | Kind, name, duration, attributes and metrics. For HTTP requests: the method, status, host, path, content type and sizes. |

**HTTP traces never contain a query string.** The client reduces each URL to
its host and path, replaces path segments that are all digits, UUIDs or 16 or
more hex characters with `*`, and drops the query and the fragment (contract,
section 2.2). The server only checks sizes. Other path segments stay as they
are: if your URLs put an email address or a name in the path, it is recorded.

**Crash messages, custom keys, logs, event parameters and user properties are
what your app puts there.** An exception message that includes a user's input,
or a log line with an email address, is stored as is. Keep personal data out
of them.

## What is never collected

The SQL stores no IP address, no advertising identifier and no location finer
than the country. `crashlytics_ingest` reads the client's IP from one header
of the request, `cf-connecting-ip`, to look up its country in your own
database: only the country is stored, and the IP is sent nowhere. The package
reads no contacts, no files and no device identifier: the install id
is its own random UUID.

Supabase's own request logs are separate from these tables: see Supabase's
documentation for what the platform keeps.

## On the device

Until it is sent, what the app recorded waits on the device: the queue in
`shared_preferences` (key `flutter.supabase_crashlytics.queue`, at most 1000
items or 2 MiB), and native crash reports
as JSON files in the app's private directory, which the next launch sends and
deletes ([Native crashes](native-crashes.md#where-reports-are-stored)). Report
files older than 30 days are deleted unsent. On iOS the reports directory is
excluded from backups. On Android it is under the app's files directory, which
Auto Backup includes unless your backup rules exclude
`supabase_crashlytics/`.

Custom keys and logs are kept in memory for the run, and copied into every
crash recorded during it (up to 64 of each). So they are on the device with
the crash: in the queue until it is sent or deleted (while crash collection
is off, until the app sends or deletes the unsent reports), and in a native
crash's report file until the next launch moves it into the queue. Android
also keeps the last copy the native side received (install, session,
user id, keys, logs, app version) in the plugin's own SharedPreferences file,
`dev.devfrs.supabase_crashlytics`, so that an ANR read at the next launch
carries the metadata of the run that hung.

## Retention

`crashlytics_prune` deletes the installs not seen for `retention_days`
(default 90), with their user properties, the sessions, events, traces and
crashes older than that, then the issues left with no crash, and the alerts
older than that. With the [live view](dashboard.md#live-view) on, Supabase
Realtime keeps a copy of what it sent, install ids and event parameters
included, in `realtime.messages` for 3 days: neither this nor the script below
deletes it. An alert already sent stays in the channel or service that got
it: neither this nor the script below deletes it there. Where pg_cron is
enabled it runs daily ([Database](database.md#retention)). An install that
comes back after its row was deleted starts a new one, with no user properties
until the app sets them again.

## Deleting a user's data

The unit is the install: every table has `install_id`, traces have nothing
else. This finds the installs of a user by the identifier your app set, by
their Supabase Auth id, or by an install id, and deletes everything of them.
Fill in the values you have and leave the others `null`. Run it in the SQL
editor: the service role key cannot delete rows.

```sql
do $$
declare
  v_user_id text := 'u-42';            -- the identifier your app set, or null
  v_auth_user uuid := null;            -- the auth.users id, or null
  v_install uuid := null;              -- an install id, or null
  v_installs uuid[];
  v_issues bigint[];
  v_counts bigint[];
begin
  v_installs := array(
    select i.install_id from public.crashlytics_installs i
     where i.user_id = v_user_id or i.auth_user_id = v_auth_user or i.install_id = v_install
    union select s.install_id from public.crashlytics_sessions s where s.user_id = v_user_id
    union select e.install_id from public.crashlytics_events e where e.user_id = v_user_id
    union select c.install_id from public.crashlytics_crashes c where c.user_id = v_user_id
    union select v_install where v_install is not null);

  -- In the order crashlytics_prune deletes, so neither waits on the other
  -- forever: installs, sessions, issues by fingerprint, crashes.
  delete from public.crashlytics_installs i where i.install_id = any (v_installs);
  delete from public.crashlytics_sessions s where s.install_id = any (v_installs);
  delete from public.crashlytics_events e where e.install_id = any (v_installs);
  delete from public.crashlytics_traces t where t.install_id = any (v_installs);
  perform 1 from public.crashlytics_issues s
   where s.id in (select c.issue_id from public.crashlytics_crashes c where c.install_id = any (v_installs))
   order by s.fingerprint
     for update;
  with gone as (
    delete from public.crashlytics_crashes c where c.install_id = any (v_installs) returning c.issue_id
  )
  select array_agg(g.issue_id), array_agg(g.crashes) into v_issues, v_counts
    from (select gone.issue_id, count(*) as crashes from gone group by gone.issue_id) g;
  -- Every issue's crash_count stays the number of its crashes.
  update public.crashlytics_issues s set crash_count = s.crash_count - u.crashes
    from unnest(v_issues, v_counts) as u(id, crashes)
   where s.id = u.id;
  delete from public.crashlytics_issues s where s.id = any (v_issues) and s.crash_count <= 0;

  raise notice 'deleted the data of % install(s)', coalesce(array_length(v_installs, 1), 0);
end
$$;
```

What to know:

- **A shared install loses everything.** If two people used the same install
  (one signed out, the other signed in), the other person's data on it goes
  too.
- **`auth_user_id` is the latest signed-in user only.** If someone else signed
  in on that install later, searching by the first user's Auth id does not
  find it; search by `user_id` as well.
- **Deleting the Auth user deletes none of this**: `auth_user_id` has no
  foreign key. Run the statement above as part of your account deletion.
- **An issue keeps its title and subtitle**, taken from its first crash, as
  long as it has other crashes. If that first crash was this user's and its
  message held personal data, edit the issue's `subtitle` by hand.
- **The device may send more.** Items still queued on the device arrive later
  and create new rows. Delete again after the app has stopped collecting for
  that user, or clear its unsent data from the app.
- `user_id` has no index: on a large project the search scans the tables.

## Consent

The client keeps a switch for each kind of data: crash reports, analytics
(events, screen views, user properties and sessions) and performance
(traces). Each starts as the option your app passes when it initializes the
package, and a change is stored on the device and kept across launches
(contract, section 4).

- **Crash collection off:** crashes, native ones included, are still recorded
  and kept on the device, but not sent. The app can send them once, delete
  them, or check whether there are any, for example after asking the user.
- **Analytics or performance off:** nothing of that kind is recorded, and what
  is already queued of that kind is dropped. Sessions are analytics: with
  analytics off, an install's crashes still arrive (if crash collection is
  on), but it is left out of the crash-free numbers.
- **A send already running** leaves out what was held or dropped meanwhile,
  `deleteUnsentReports()` and `resetAnalyticsData()` included: only a call
  already on the wire can still deliver it.

The calls are in [Crash reporting](crash-reporting.md#consent-and-unsent-reports),
[Analytics](analytics.md#consent) and [Performance](performance.md#consent).
If you need consent before collecting, start with the options off and turn
each kind on when the user agrees. To forget an install on the device, the
analytics reset gives it a new install id ([Analytics](analytics.md#consent)).

## App Store privacy manifest

The plugin ships `ios/supabase_crashlytics/Sources/supabase_crashlytics/PrivacyInfo.xcprivacy`.
It declares:

| Key | Value |
|---|---|
| `NSPrivacyTracking` | `false`; no tracking domains |
| `NSPrivacyAccessedAPITypes` | File timestamp APIs, reason `C617.1`: the native crash reports' modification dates, to send the oldest first and delete those older than 30 days |
| `NSPrivacyCollectedDataTypes` | Crash Data, Performance Data and Product Interaction; each linked to the user, not used for tracking, for App Functionality and Analytics |

They are declared linked because the database stores `auth.uid()` of every
call made while a user is signed in to Supabase Auth, whatever the app sets.
Xcode merges the manifest into your app's privacy report. Your app's answers
in App Store Connect must reflect what your app actually sends:

- **What you turn off.** A kind you never enable (analytics, performance) is
  not collected: leave it out of your answers.
- **User ID.** If the app sets a user identifier, or users sign in, declare a
  User ID, linked.
- **Identifiers.** The install id identifies an install. Review Apple's
  Identifiers categories against it.
- **Location.** The database stores a country, never coordinates. If you load
  a [country database](database.md#countries), it comes from the IP address:
  review Apple's Coarse Location against it.
- **What else your app puts in.** Custom keys, logs, event parameters and
  user properties that hold contact details, purchases or other personal data
  are those data types too.

## Google Play Data safety

Play has no manifest; you answer the form. With every kind of data on, the
data types that may apply are:

- **App info and performance**: crash logs, diagnostics, other app
  performance data (crashes and traces).
- **App activity**: app interactions (events and screen views).
- **Device or other IDs**: the install id.
- **Location, approximate location**: if you load a
  [country database](database.md#countries), the country comes from the IP
  address. Review Play's definition against it.
- **Personal info, user IDs**: when your app sets a user identifier, or
  calls with a signed-in Supabase user.
- Anything personal your app puts in keys, logs, parameters or properties.

The data goes to your own Supabase project over HTTPS. You can delete a
user's data with the statement in [Deleting a user's data](#deleting-a-users-data).
Answer for what your app enables: a kind you never turn on is not collected.
