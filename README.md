<h1 align="center"><img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/screenshots/banner.png" alt="supabase_crashlytics: crash reporting, analytics and performance monitoring for Flutter on Supabase" width="860"></h1>

<!-- Absolute URLs: pub.dev shows this README, and only the pubspec
     screenshots ship in the package (see .pubignore). -->
<p align="center">
  <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/screenshots/banner.png" alt="supabase_crashlytics: crash reporting, analytics and performance monitoring for Flutter on Supabase" width="720">
</p>

<p>
  <a href="https://pub.dev/packages/supabase_crashlytics"><img src="https://img.shields.io/pub/v/supabase_crashlytics" alt="pub version"></a>
  <a href="https://pub.dev/packages/supabase_crashlytics/score"><img src="https://img.shields.io/pub/points/supabase_crashlytics?label=pub%20points&color=brightgreen" alt="pub points"></a>
  <a href="https://pub.dev/packages/supabase_crashlytics/score"><img src="https://img.shields.io/pub/likes/supabase_crashlytics" alt="likes"></a>
  <a href="https://flutter.dev"><img src="https://img.shields.io/badge/Flutter-%3E%3D3.35.0-blue" alt="Flutter SDK"></a>
  <a href="https://github.com/Franklyn-R-Silva/supabase_crashlytics/actions/workflows/ci.yaml"><img src="https://github.com/Franklyn-R-Silva/supabase_crashlytics/actions/workflows/ci.yaml/badge.svg" alt="CI"></a>
  <a href="https://scorecard.dev/viewer/?uri=github.com/Franklyn-R-Silva/supabase_crashlytics"><img src="https://api.scorecard.dev/projects/github.com/Franklyn-R-Silva/supabase_crashlytics/badge" alt="OpenSSF Scorecard"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-yellow.svg" alt="License: MIT"></a>
</p>

**Crash reporting, analytics and performance monitoring for Flutter, kept in
your Supabase Postgres: Dart and native crashes grouped into issues, events
and traces, and a web dashboard, without Firebase.**

```sh
flutter pub add supabase_crashlytics
```

The API of Firebase Crashlytics, Analytics and Performance, in one package
that sends to tables of your own Supabase project through one function,
`crashlytics_ingest`. You query the data with SQL, keep it as long as you
choose, and delete it when a user asks.
[Switching](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/migrating-from-firebase.md)
keeps most call names.

<p>
  <a href="#quick-start">Quick start</a> ·
  <a href="#features">Features</a> ·
  <a href="#documentation">Documentation</a> ·
  <a href="https://franklyn-r-silva.github.io/supabase_crashlytics/">Dashboard</a> ·
  <a href="https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/CHANGELOG.md">Changelog</a>
</p>

<p align="center"><img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/screenshots/tour.gif" alt="The dashboard: the overview, the list of issues, and an issue down to its stack trace" width="800"></p>

## The dashboard

A Flutter web app ([example/dashboard](example/dashboard)), deployed at
https://franklyn-r-silva.github.io/supabase_crashlytics/. Connect it to your
project and sign in as an admin.

<p align="center">
  <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/screenshots/tour.gif" alt="A tour of the dashboard: the overview, the list of issues, and an issue down to its stack trace" width="720">
</p>

| Overview | An issue | Performance |
|---|---|---|
| <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/screenshots/overview.png" alt="The overview: crash-free users and sessions, active users and crashes per day" width="240"> | <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/screenshots/issue.png" alt="An issue: its versions, devices and OS versions, and a crash with its symbolicated stack trace, keys and logs" width="240"> | <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/screenshots/performance.png" alt="An HTTP request's trace: p50, p90 and p95 per day and per app version" width="240"> |

## Quick start

### In the database

Run
[`supabase/crashlytics.sql`](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/supabase/crashlytics.sql)
once per Supabase project, in the SQL editor or as a migration
([how](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/getting-started.md#database-setup)).
It is re-runnable. Then make yourself a dashboard admin:

```sql
insert into crashlytics_admins (user_id)
select id from auth.users where email = 'you@example.com';
```

### In the app

```dart
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_crashlytics/supabase_crashlytics.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Future<void> main() async {
  SupabaseCrashlytics.markAppStart(); // first line: the app start trace
  WidgetsFlutterBinding.ensureInitialized();

  await Supabase.initialize(
    url: 'https://<project-ref>.supabase.co',
    publishableKey: '<publishable-key>',
    httpClient: CrashlyticsHttpClient(http.Client()), // HTTP traces, optional
  );
  await SupabaseCrashlytics.initialize(Supabase.instance.client);

  runApp(MaterialApp(
    navigatorObservers: [SupabaseCrashlyticsObserver()], // screen views and screen traces
    home: const HomePage(),
  ));
}
```

Uncaught Dart, Flutter and native errors are now recorded. From anywhere
after that:

```dart
SupabaseCrashlytics.instance.log('tapped checkout');
await SupabaseCrashlytics.instance.recordError(error, stack, reason: 'while loading the cart');
await SupabaseAnalytics.instance.logEvent(name: 'purchase', parameters: {'value': 9.9});

final trace = SupabasePerformance.instance.newTrace('load_cart');
await trace.start();
await loadCart();
await trace.stop();
```

Open the [dashboard](https://franklyn-r-silva.github.io/supabase_crashlytics/),
enter your project URL and anon key, and sign in as the admin. The
[example app](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/example/README.md)
has a button for every kind of crash; its README says how to run it and the
end-to-end tests.

## Features

### Crash reporting

- **Dart and Flutter errors** — `FlutterError.onError`, `PlatformDispatcher`,
  the isolate and your own zone, with `recordError` for caught ones.
- **Native crashes** — JVM exceptions, signals and ANRs (Android 11+) on
  Android; NSExceptions and signals on iOS. Written to disk as the process
  dies, sent at the next launch, and passed on so the system's own crash
  reports still happen.
- **Issues** — crashes grouped by a fingerprint of your own frames, with
  open, closed, regressed and muted, logs, custom keys and the user.
- **Symbolication** — `dart run supabase_crashlytics:symbolize` reads your
  debug files on your machine or in CI: obfuscated Dart, R8, NDK and dSYMs.

<p align="center"><img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/screenshots/issue.png" alt="An issue in the dashboard: app versions, devices and OS versions, and a crash with its symbolicated stack trace, keys and logs" width="860"></p>

### Analytics

- **Events and screen views** — `logEvent`, a navigator observer for
  `screen_view`, user properties, default parameters and the user id.
- **Sessions** — the automatic `first_open`, `session_start` and
  `app_update`, and crash-free users and sessions from them.

### Performance

- **Traces** — custom traces with attributes and metrics, HTTP traces through
  `CrashlyticsHttpClient`, slow and frozen frames per screen, and app start.

<p align="center"><img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/screenshots/performance.png" alt="A slow HTTP trace in the dashboard: p50, p90 and p95 per day and per app version" width="860"></p>

### Dashboard

- **A web app** — hosted on GitHub Pages or by you; it reads only through
  functions that answer the admins you name.

<p align="center"><img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/screenshots/overview.png" alt="The dashboard overview: crash-free users and sessions, active users and crash-free rate per day" width="860"></p>

### Your data

- **Offline first** — everything is queued on the device and sent in batches,
  with backoff; nothing is lost when the app is killed or offline.
- **Consent** — one switch per kind, kept on the device; crashes held back
  until the user agrees.
- **Your Postgres** — tables in your project, retention you set, a SQL
  statement to delete a user's data, views for Studio.
- **Locked down** — row level security on with no policies; the app key can
  call `crashlytics_ingest` and nothing else, and the dashboard shows data
  only to the admins you name.
- **A fake for your tests** — `FakeCrashlyticsBackend`, an in-memory project.

## Documentation

| | |
|---|---|
| [Getting started](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/getting-started.md) | Installing, the SQL, `main()`, the options, a test crash, tests of your app |
| [Crash reporting](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/crash-reporting.md) | What is caught, `recordError`, logs, keys, consent, grouping into issues |
| [Native crashes](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/native-crashes.md) | Android and iOS handlers, where reports wait, what is not caught |
| [Symbolication](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/symbolication.md) | Readable traces for obfuscated, R8 and native builds |
| [Analytics](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/analytics.md) | Events, screen views, the user, user properties, sessions |
| [Performance](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/performance.md) | Traces, HTTP metrics, screen rendering, app start, sampling |
| [Dashboard](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/dashboard.md) and [Dashboard SQL](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/dashboard-sql.md) | The web app, alerts, and every number it shows |
| [Database](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/database.md) | The tables, settings, retention, admins, upgrading |
| [Security](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/security.md) and [Privacy](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/privacy.md) | What the anon key can do, App Check, what is collected, deleting a user's data, store forms |
| [Limits](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/limits.md) | Every limit and what happens past it |
| [Coming from Firebase](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/migrating-from-firebase.md) | The API side by side, and switching one release at a time |

**With an AI assistant:** point the agent at
[`llms.txt`](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/llms.txt),
an index of these pages, so it answers from the current API instead of
guessing.

## Platforms

| | Android | iOS | Web | macOS, Windows, Linux |
| --- | --- | --- | --- | --- |
| Dart and Flutter errors | Yes | Yes | Yes | Yes |
| Native crashes | JVM, signals, ANRs (11+) | NSExceptions, signals | No | No |
| Analytics and performance | Yes | Yes | Yes | Yes |

Flutter 3.35 or later; Android 5.0 (API 21) and iOS 13 or later.

## Contributing

Pull requests are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md) for the dev
setup, the Dart, SQL and native tests and the commit format. Questions go to
[issues](https://github.com/Franklyn-R-Silva/supabase_crashlytics/issues/new/choose).
[Code of Conduct](CODE_OF_CONDUCT.md) · [Security Policy](SECURITY.md) ·
[Changelog](CHANGELOG.md)

## License

[MIT](LICENSE) © Franklyn R. Silva
