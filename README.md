# supabase_crashlytics

<!-- Absolute URLs: pub.dev shows this README, and only the pubspec
     screenshots ship in the package (see .pubignore). -->
<p align="center">
  <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_crashlytics/main/screenshots/banner.png" alt="supabase_crashlytics: crash reporting, analytics and performance monitoring for Flutter on Supabase" width="720">
</p>

<p>
  <a href="https://pub.dev/packages/supabase_crashlytics"><img src="https://img.shields.io/pub/v/supabase_crashlytics" alt="pub version"></a>
  <a href="https://pub.dev/packages/supabase_crashlytics/score"><img src="https://img.shields.io/pub/points/supabase_crashlytics?label=pub%20points&color=brightgreen" alt="pub points"></a>
  <a href="https://flutter.dev"><img src="https://img.shields.io/badge/Flutter-%3E%3D3.35.0-blue" alt="Flutter SDK"></a>
  <a href="https://github.com/Franklyn-R-Silva/supabase_crashlytics/actions/workflows/ci.yaml"><img src="https://github.com/Franklyn-R-Silva/supabase_crashlytics/actions/workflows/ci.yaml/badge.svg" alt="CI"></a>
  <a href="https://scorecard.dev/viewer/?uri=github.com/Franklyn-R-Silva/supabase_crashlytics"><img src="https://api.scorecard.dev/projects/github.com/Franklyn-R-Silva/supabase_crashlytics/badge" alt="OpenSSF Scorecard"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-yellow.svg" alt="License: MIT"></a>
</p>

**Crash reporting, analytics and performance monitoring for Flutter on
Supabase, without Firebase.**

Dart and Flutter errors, native crashes on Android (JVM exceptions, signals,
ANRs) and iOS (NSExceptions, signals), analytics events and performance
traces go to tables in your own Supabase project through one function,
`crashlytics_ingest`, and a web dashboard shows them to your admins.

> **Work in progress.** The first release is being built in the open: see
> [the plan](https://github.com/Franklyn-R-Silva/supabase_crashlytics/issues/1)
> and [the contract](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/contract.md)
> between the client, the native handlers, the database and the dashboard.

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

```dart
import 'package:supabase/supabase.dart';
import 'package:supabase_crashlytics/supabase_crashlytics.dart';

Future<void> main() async {
  SupabaseCrashlytics.markAppStart();
  final supabase = SupabaseClient('https://<project>.supabase.co', '<anon key>');
  await SupabaseCrashlytics.initialize(supabase);
  // runApp(...);
}
```

With supabase_flutter, pass `Supabase.instance.client`.

Items are queued on the device first and sent in batches, so nothing is lost
offline or when the app is killed. Crashes, analytics and performance each
have a consent switch that is kept across launches; `CrashlyticsOptions` sets
their defaults.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Security problems go
[privately](SECURITY.md), not in an issue.

## License

[MIT](LICENSE)
