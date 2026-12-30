import 'package:flutter/foundation.dart';

/// What `SupabaseCrashlytics.initialize` collects and how often it sends.
///
/// The three `...CollectionEnabled` values are defaults: once the app turns
/// a kind on or off at runtime, that choice is kept on the device and wins
/// over the option at the next launch.
@immutable
class CrashlyticsOptions {
  /// The defaults of docs/contract.md: everything collected, a session ends
  /// after 30 minutes in the background, and items wait at most 30 seconds.
  const CrashlyticsOptions({
    this.crashCollectionEnabled = true,
    this.analyticsCollectionEnabled = true,
    this.performanceCollectionEnabled = true,
    this.sessionTimeout = const Duration(minutes: 30),
    this.flushInterval = const Duration(seconds: 30),
    this.inAppPackages,
    this.performanceSampleRate = 1.0,
    this.catchErrors = true,
    this.debugPrintReports = false,
    this.debugView = false,
    this.sourceRevision,
  }) : assert(
         performanceSampleRate >= 0 && performanceSampleRate <= 1,
         'performanceSampleRate is a fraction from 0 to 1',
       );

  /// Whether crashes are sent. When false they are still recorded and kept
  /// on the device until the app sends or deletes them.
  final bool crashCollectionEnabled;

  /// Whether analytics events, user properties and sessions are recorded.
  final bool analyticsCollectionEnabled;

  /// Whether performance traces are recorded.
  final bool performanceCollectionEnabled;

  /// How long the app can stay in the background before coming back starts
  /// a new session.
  final Duration sessionTimeout;

  /// How long the first unsent item waits before the queue is sent.
  final Duration flushInterval;

  /// The Dart packages whose frames are the app's own code in a stack trace,
  /// which is what groups crashes. Null: the package that calls
  /// `SupabaseCrashlytics.initialize`, the app's root package
  /// (docs/contract.md section 6).
  final List<String>? inAppPackages;

  /// The fraction of sessions, from 0 to 1, whose performance traces are
  /// recorded.
  final double performanceSampleRate;

  /// Whether uncaught Dart and Flutter errors are recorded as crashes.
  final bool catchErrors;

  /// Whether every queued item and every answer of the server is printed
  /// with `debugPrint`, to see what the app sends while developing it.
  final bool debugPrintReports;

  /// Whether every item is sent as soon as it is recorded instead of in a
  /// batch, to see it at once on the dashboard's Live page, and the install
  /// id to filter that page by is printed with `debugPrint`.
  ///
  /// For a device under test only: each item becomes a call, and past the
  /// database's `max_calls_per_minute` (60 by default) items wait for the
  /// next minute.
  final bool debugView;

  /// The commit the app is built from, at most 64 characters: it is kept
  /// with every crash, and the dashboard's source links use it for
  /// `{revision}`. Read it from the build, which passes
  /// `--dart-define=SUPABASE_CRASHLYTICS_REVISION=$(git rev-parse HEAD)`:
  ///
  /// ```dart
  /// const CrashlyticsOptions(
  ///   sourceRevision: String.fromEnvironment('SUPABASE_CRASHLYTICS_REVISION'),
  /// )
  /// ```
  ///
  /// Null, empty (a build without the define) or longer: crashes have none.
  final String? sourceRevision;
}
