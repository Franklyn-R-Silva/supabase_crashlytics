# Getting started

## Install

```bash
flutter pub add supabase_crashlytics
```

```dart
import 'package:supabase_crashlytics/supabase_crashlytics.dart';
```

Requires Flutter 3.35 or newer. To measure the app's network requests, also
add `http`, which your code then imports (step 2 below):

```bash
flutter pub add http
```

## Database setup

The database side is one SQL file,
[`supabase/crashlytics.sql`](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/supabase/crashlytics.sql).
Run it once per Supabase project, either way below. It is re-runnable:
running it again changes nothing that is already right and keeps your rows.

Take the file from the release you installed: in the link and the command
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

Check it worked in the SQL editor. The settings table has one row:

```sql
select * from crashlytics_settings;
-- id | retention_days | max_calls_per_minute | github_repo | source_url_template | key_events | dashboard_url | max_alerts_per_hour | velocity_percent | velocity_min_sessions | live_enabled
-- t  | 90             | 60                   |             |                     | {}         |               | 30                  | 1                | 100                   | f
```

Where pg_cron is enabled, the file also schedules the daily job that deletes
data older than 90 days ([retention](database.md#retention)), and the one that
checks the [alert thresholds](dashboard.md#thresholds) every 5 minutes.

What each table and function is for, and who can read what, is in
[the database](database.md) and [security](security.md). In short: apps can
only call `crashlytics_ingest`, and nobody but the admins you name can read
the data.

### Add yourself as a dashboard admin

The dashboard shows data only to the Supabase Auth users listed in
`crashlytics_admins`. Create a user for yourself in Studio
(Authentication, Users, Add user) if you have none, then:

```sql
insert into crashlytics_admins (user_id)
select id from auth.users where email = 'you@example.com';
```

To remove an admin, delete their row. Deleting the user removes it too.

## Set up the app

**1. Mark the start of `main()`.** `SupabaseCrashlytics.markAppStart()` is the
first line, before any `await`, so the app start trace begins there
([performance](performance.md#app-start)).

**2. Start Supabase.** With supabase_flutter, as usual (older versions
name the key `anonKey`). Passing `CrashlyticsHttpClient` as `httpClient`
is optional: it records a trace for every request the Supabase client makes
([HTTP metrics](performance.md#http-metrics)).

**3. Start supabase_crashlytics** with the same client, and await it before
`runApp`. It installs the error handlers, starts a session and sends what an
earlier run left on the device.

```dart
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_crashlytics/supabase_crashlytics.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Future<void> main() async {
  SupabaseCrashlytics.markAppStart();
  WidgetsFlutterBinding.ensureInitialized();

  await Supabase.initialize(
    url: 'https://<project-ref>.supabase.co',
    publishableKey: '<publishable-key>',
    httpClient: CrashlyticsHttpClient(http.Client()), // optional
  );

  await SupabaseCrashlytics.initialize(
    Supabase.instance.client,
    options: const CrashlyticsOptions(debugPrintReports: kDebugMode),
  );

  runApp(const MyApp());
}
```

Use the anon or publishable key, never the service role key: the app only
needs to call `crashlytics_ingest`.

`initialize` does not wait for the network. Everything is written to the
device first and sent in batches: within 30 seconds, at once after a fatal
crash, and when the app goes to the background. Offline, items wait on the
device and are sent later.

### The options

```dart
await SupabaseCrashlytics.initialize(
  Supabase.instance.client,
  options: const CrashlyticsOptions(
    crashCollectionEnabled: true,
    analyticsCollectionEnabled: true,
    performanceCollectionEnabled: true,
    sessionTimeout: Duration(minutes: 30),
    flushInterval: Duration(seconds: 30),
    inAppPackages: ['shop', 'shop_core'],
    performanceSampleRate: 1.0,
    catchErrors: true,
    debugPrintReports: false,
    debugView: false,
    sourceRevision: String.fromEnvironment('SUPABASE_CRASHLYTICS_REVISION'),
  ),
);
```

| Option | Default | What it does |
| --- | --- | --- |
| `crashCollectionEnabled` | `true` | Whether crashes are sent. When false they are still recorded and kept on the device until the app sends or deletes them ([consent](crash-reporting.md#consent-and-unsent-reports)). |
| `analyticsCollectionEnabled` | `true` | Whether events, user properties and sessions are recorded ([consent](analytics.md#consent)). |
| `performanceCollectionEnabled` | `true` | Whether performance traces are recorded ([consent](performance.md#consent)). |
| `sessionTimeout` | 30 minutes | How long the app can stay in the background before coming back starts a new session ([sessions](analytics.md#sessions)). |
| `flushInterval` | 30 seconds | How long the first unsent item waits before the queue is sent. |
| `inAppPackages` | `null` | The Dart packages (and Android class packages) that are your own code, which is what groups crashes. `null`: the package that calls `initialize`, your app's root package ([grouping](crash-reporting.md#how-crashes-are-grouped-into-issues)). |
| `performanceSampleRate` | `1.0` | The fraction of sessions, from 0 to 1, whose traces are recorded ([sampling](performance.md#sampling)). |
| `catchErrors` | `true` | Whether uncaught Dart and Flutter errors are recorded as crashes ([what is caught](crash-reporting.md#what-is-caught-automatically)). |
| `debugPrintReports` | `false` | Prints every queued item and every answer of the server with `debugPrint`. |
| `debugView` | `false` | Sends every item right away instead of in a batch, and prints the install id, to follow a test device on the dashboard's [Live page](dashboard.md#live-view). |
| `sourceRevision` | `null` | The commit the app is built from, for the dashboard's links to your source ([the commit of a build](crash-reporting.md#the-commit-of-a-build)). |

The three `...CollectionEnabled` options are defaults. Once the app turns a
kind on or off at runtime, that choice is kept on the device and wins over
the option at the next launch.

A second call to `initialize`, or one while the first runs, does nothing,
whatever its options.

### Screen views

Add the observer to your navigator. It logs a `screen_view` event and records
a screen rendering trace for each named route:

```dart
final observer = SupabaseCrashlyticsObserver();

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorObservers: [observer],
      routes: {
        '/': (context) => const HomePage(),
        '/cart': (context) => const CartPage(),
      },
    );
  }
}
```

With go_router, pass it to `GoRouter`:

```dart
final router = GoRouter(
  observers: [SupabaseCrashlyticsObserver()],
  routes: [
    GoRoute(path: '/', builder: (context, state) => const HomePage()),
    GoRoute(
      path: '/items/:id',
      builder: (context, state) => ItemPage(id: state.pathParameters['id']!),
    ),
  ],
);
```

go_router names each page after its route's `name`, or else its `path`
pattern (`/items/:id`), so screens do not split by id. A `ShellRoute` has a
navigator of its own, which this observer does not see: give it
`observers: [SupabaseCrashlyticsObserver()]` too if its pages are screens,
and read [nested navigators](analytics.md#screen-views).

A route without a name is not recorded. `Navigator.push(MaterialPageRoute(...))`
has none unless you give it `settings: const RouteSettings(name: '/cart')`.
More in [analytics](analytics.md#screen-views).

## Send a test crash

Add a button somewhere in a debug build:

```dart
ElevatedButton(
  onPressed: () => SupabaseCrashlytics.instance.crash(),
  child: const Text('Test crash'),
)
```

`crash()` throws a `StateError` that nothing catches, which is recorded like
any uncaught error. With `debugPrintReports: true` the console shows the
queued item and then the server's answer:

```text
supabase_crashlytics: sent 4 items: {accepted: 4, rejected: [], duplicates: 0, retry_after_s: null}
```

A native crash (a JVM exception, a signal, an NSException) kills the
process, so its report is sent at the **next** launch: crash, open the app
again, wait a few seconds. Run it without a debugger attached, which would
stop on the crash first. The [example app](https://github.com/Franklyn-R-Silva/supabase_crashlytics/tree/main/example)
has a button for each kind. See [native crashes](native-crashes.md).

## Where to see it

**The dashboard.** Open
[franklyn-r-silva.github.io/supabase_crashlytics](https://franklyn-r-silva.github.io/supabase_crashlytics/),
enter your project URL and anon key (kept in your browser only) and sign in
with the admin user from the step above. It works with any project that ran
the SQL file; its source is
[`example/dashboard/`](https://github.com/Franklyn-R-Silva/supabase_crashlytics/tree/main/example/dashboard)
if you prefer to host it yourself ([dashboard](dashboard.md)).

**Supabase Studio.** The Table Editor shows the raw rows:
`crashlytics_issues`, `crashlytics_crashes`, `crashlytics_events`,
`crashlytics_traces`, `crashlytics_sessions`. Five views add daily numbers:
`crashlytics_crash_free_daily`, `crashlytics_top_issues`, `crashlytics_dau`,
`crashlytics_event_counts_daily` and `crashlytics_trace_percentiles_daily`
([dashboard SQL](dashboard-sql.md)). In the SQL editor:

```sql
select title, subtitle, status, crash_count, last_seen_at
from crashlytics_issues
order by last_seen_at desc;
```

## Tests of your app

`package:supabase_crashlytics/testing.dart` has `FakeCrashlyticsBackend`, a
Supabase project in memory that only has `crashlytics_ingest`. Pass its
`client` to `initialize`, run the code under test, `flush()`, and read what
arrived:

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_crashlytics/supabase_crashlytics.dart';
import 'package:supabase_crashlytics/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // initialize needs a binding
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(SupabaseCrashlytics.dispose);

  test('checkout logs a purchase', () async {
    final backend = FakeCrashlyticsBackend();
    await SupabaseCrashlytics.initialize(backend.client);

    await checkout(cart);
    await backend.flush();

    expect(backend.itemsOfType('event').map((e) => e['name']), contains('purchase'));
  });
}
```

| Member | What it is |
| --- | --- |
| `FakeCrashlyticsBackend()` | An empty backend, online. |
| `FakeCrashlyticsBackend.url` | The fake project's URL. |
| `client` | A `SupabaseClient` of the fake project, for `SupabaseCrashlytics.initialize`. |
| `items` | Every item stored, in the order it first arrived. Each is stored once by `id`; a `session` sent again replaces the stored one. |
| `itemsOfType(type)` | The items of one type: `session`, `event`, `user_property`, `crash` or `trace`. |
| `batches` | Every batch stored, oldest first, as the client sent it. |
| `online` | Set it to `false` and every call fails as if the device were offline: the client keeps its items and backs off; on its own it sends again only when the retry timer fires, after 5 seconds (±20%, doubling). |
| `flush()` | Sends what the client has queued now and completes when the client is done. Unlike the app's own triggers it does not wait for a pending backoff (after a call made while `online` was false): it ends the wait and sends at once, with no time to elapse under `fakeAsync` or `testWidgets`. |
| `dispose()` | Closes `client`. |

It refuses a batch the real function refuses as a whole (an unknown `v`, no
items, more than 500) with `22023`, but it does not check each item: the SQL
tests do. The automatic events (`first_open`, `session_start`) and the
`session` item arrive too, so look for the items you expect rather than
counting all of them.

`SupabaseCrashlytics.dispose()`, for tests only, stops everything and lets
the next test call `initialize` again.

## Platforms

| | Android | iOS | Web | macOS, Windows, Linux |
| --- | --- | --- | --- | --- |
| Dart and Flutter errors | Yes | Yes | Yes | Yes |
| Native crashes | JVM exceptions, signals, ANRs (Android 11+) | NSExceptions, signals | No | No |
| Analytics | Yes | Yes | Yes | Yes |
| Performance | Yes | Yes | Yes | Yes |

Native capture runs on Android 5.0 (API 21) and iOS 13 or newer. On the web
and the desktop there is no native side: errors are caught from Dart only, so
a crash of the browser tab or of the desktop process is not reported. iOS
hangs are not reported in this version.

## What can go wrong

- **`StateError` from `.instance`.** `SupabaseCrashlytics.instance`,
  `SupabaseAnalytics.instance` and `SupabasePerformance.instance` throw until
  `initialize` has completed. Await it before `runApp`.
- **Nothing arrives, and debug prints `ingest failed`.** With `PGRST202`
  (function not found), the SQL file was not run on this project; with a
  network error, the device is offline. Items stay queued and are retried
  with a growing delay, up to 10 minutes apart.
- **`ingest refused`.** The batch broke the contract, which a matching
  version of the package and the SQL file never do: run the SQL file of the
  release you installed. Refused items are dropped, not retried.
- **The dashboard is empty.** The signed-in user is not in
  `crashlytics_admins`, or the date range is before your first data.
- **`MissingPluginException` right after adding the package.** Stop the app
  and build it again: a hot restart does not load new native code.
