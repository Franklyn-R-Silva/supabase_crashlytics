import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase/supabase.dart';

import 'analytics/analytics_module.dart';
import 'core/core.dart';
import 'core/options.dart';
import 'crash/crash_module.dart';
import 'performance/performance_module.dart';

/// Crash reporting on Supabase, with the API of Firebase Crashlytics, and the
/// entry point of the package: [initialize] starts crash reporting,
/// analytics and performance monitoring.
class SupabaseCrashlytics {
  SupabaseCrashlytics._();

  static final _instance = SupabaseCrashlytics._();
  static Future<void>? _starting;
  static DateTime? _appStartedAt;

  /// The crash reporting API. Throws a [StateError] until [initialize] has
  /// completed.
  static SupabaseCrashlytics get instance {
    CrashlyticsCore.instance; // Throws before initialize.
    return _instance;
  }

  /// Starts collecting and sending through [client], the app's Supabase
  /// client (`Supabase.instance.client` with supabase_flutter).
  ///
  /// It reads what an earlier run left on the device, starts a session,
  /// installs the error handlers when [CrashlyticsOptions.catchErrors] is
  /// true, and sends what is queued. Await it before `runApp`. A second call,
  /// or one while the first runs, does nothing, whatever its [options].
  static Future<void> initialize(
    SupabaseClient client, {
    CrashlyticsOptions options = const CrashlyticsOptions(),
  }) {
    if (CrashlyticsCore.current != null) return Future.value();
    return _starting ??= _start(client, options).whenComplete(() {
      _starting = null;
    });
  }

  static Future<void> _start(
    SupabaseClient client,
    CrashlyticsOptions options,
  ) async {
    final core = CrashlyticsCore(
      ingest: supabaseIngest(client),
      options: options,
      appStartedAt: _appStartedAt,
    );
    try {
      await core.start([CrashModule(), AnalyticsModule(), PerformanceModule()]);
    } catch (_) {
      await core.dispose();
      rethrow;
    }
  }

  /// Records that the app started now, for the `app_start` trace: call it
  /// first in `main()`, before [initialize]. Without it, the app start is
  /// measured from [initialize]. Only the first call counts.
  static void markAppStart() => _appStartedAt ??= DateTime.now();

  /// Stops collecting: cancels every timer and handler, waits for a send in
  /// progress, and forgets [markAppStart], so that the next test can
  /// [initialize] again.
  @visibleForTesting
  static Future<void> dispose() async {
    await _starting?.catchError((Object _) {});
    await CrashlyticsCore.current?.dispose();
    _appStartedAt = null;
  }

  /// Called by Flutter's plugin registrant on macOS, Windows and Linux,
  /// where there is no native side. Does nothing.
  static void registerWith() {}

  // ---------------------------------------------------------------------
  // Crash reporting API (issue #5): recordError, recordFlutterError, log,
  // setCustomKey, setUserIdentifier and the rest go below this line.
  // ---------------------------------------------------------------------

  static CrashModule get _crash =>
      CrashlyticsCore.instance.module<CrashModule>();

  /// Runs [body], usually all of `main()` (`markAppStart`, the Supabase and
  /// [initialize] calls and `runApp`), in a zone whose uncaught errors are
  /// recorded as fatal crashes. An error raised before [initialize] has
  /// finished is printed and kept in memory (the first 16), and recorded
  /// right after it; if [initialize] never runs, it is only printed.
  ///
  /// The future completes when [body] does, also when it fails.
  ///
  /// ```dart
  /// void main() => SupabaseCrashlytics.runGuarded(() async {
  ///   SupabaseCrashlytics.markAppStart();
  ///   await Supabase.initialize(url: url, anonKey: anonKey);
  ///   await SupabaseCrashlytics.initialize(Supabase.instance.client);
  ///   runApp(const MyApp());
  /// });
  /// ```
  static Future<void> runGuarded(Future<void> Function() body) {
    final done = Completer<void>();
    runZonedGuarded(() async {
      try {
        await body();
      } finally {
        done.complete();
      }
    }, CrashModule.onZoneError);
    return done.future;
  }

  /// Records [exception], caught with [stack], as a non-fatal crash (or a
  /// fatal one with [fatal]). A null or empty [stack] is replaced with the
  /// stack of the code that calls this method.
  ///
  /// [reason] says what the app was doing; each item of [information] is
  /// appended to it on its own line. [printDetails], by default true in
  /// debug builds, prints the error with `debugPrint`. A fatal crash is sent
  /// at once and makes [didCrashOnPreviousExecution] true at the next
  /// launch. Never throws: an error raised while recording is printed in
  /// debug and dropped.
  @keepFrame
  @keepFrameJs
  Future<void> recordError(
    dynamic exception,
    StackTrace? stack, {
    dynamic reason,
    Iterable<Object> information = const [],
    bool? printDetails,
    bool fatal = false,
  }) => _crash.recordError(
    exception,
    CrashModule.stackOrCaller(stack),
    reason: reason,
    information: information,
    printDetails: printDetails,
    fatal: fatal,
  );

  /// Records an error the Flutter framework caught, after presenting it
  /// with `FlutterError.presentError`: non-fatal unless [fatal]. Use it as
  /// `FlutterError.onError` when [CrashlyticsOptions.catchErrors] is off;
  /// when it is on, Flutter errors are already recorded. Without a stack in
  /// [details], the stack of the code that calls this method stands in.
  @keepFrame
  @keepFrameJs
  Future<void> recordFlutterError(
    FlutterErrorDetails details, {
    bool fatal = false,
  }) => _crash.recordFlutterError(
    CrashModule.detailsOrCaller(details),
    fatal: fatal,
  );

  /// [recordFlutterError] with `fatal: true`.
  @keepFrame
  @keepFrameJs
  Future<void> recordFlutterFatalError(FlutterErrorDetails details) => _crash
      .recordFlutterError(CrashModule.detailsOrCaller(details), fatal: true);

  /// Adds [message] to the log that goes with every crash of this run: the
  /// last 64 lines, each cut to 1024 characters.
  Future<void> log(String message) async => _crash.log(message);

  /// Sets the custom key [key] to [value], which goes with every crash of
  /// this run: a [String] (cut to 1024 characters), a [num] or a [bool]. At
  /// most 64 keys are kept; a new key past that is ignored.
  ///
  /// Throws an [ArgumentError] when [key] is longer than 64 characters or
  /// [value] is of another type.
  Future<void> setCustomKey(String key, Object value) async =>
      _crash.setCustomKey(key, value);

  /// Sets the user identifier that goes with every crash, event and trace
  /// from now on, and is kept across launches. The same identifier as
  /// `SupabaseAnalytics.setUserId`.
  ///
  /// Throws an [ArgumentError] when [identifier] is longer than 256
  /// characters.
  Future<void> setUserIdentifier(String identifier) =>
      CrashlyticsCore.instance.setUserId(identifier);

  /// Turns sending crashes on or off, for this and later launches. While
  /// off, crashes are still recorded and kept on the device: see
  /// [checkForUnsentReports], [sendUnsentReports] and [deleteUnsentReports].
  Future<void> setCrashlyticsCollectionEnabled(bool enabled) =>
      _crash.setCollectionEnabled(enabled);

  /// Whether crashes are sent: the value last given to
  /// [setCrashlyticsCollectionEnabled] on this device, or else
  /// [CrashlyticsOptions.crashCollectionEnabled].
  bool get isCrashlyticsCollectionEnabled => _crash.collectionEnabled;

  /// Whether crashes are kept on the device, not sent yet.
  Future<bool> checkForUnsentReports() async => _crash.hasUnsentReports;

  /// Sends the crashes kept on the device once, even with collection off.
  Future<void> sendUnsentReports() => _crash.sendUnsentReports();

  /// Deletes the crashes kept on the device.
  Future<void> deleteUnsentReports() => _crash.deleteUnsentReports();

  /// Whether the previous run ended in a fatal Dart crash, or [initialize]
  /// found a fatal native crash (or ANR) of an earlier run.
  Future<bool> didCrashOnPreviousExecution() async => _crash.crashedLastRun;

  /// Throws a [StateError] that nothing catches, to test crash reporting:
  /// it arrives as a fatal crash through `PlatformDispatcher.onError` or the
  /// zone of [runGuarded].
  void crash() => scheduleMicrotask(
    () => throw StateError(
      'This is a test crash from SupabaseCrashlytics.crash().',
    ),
  );
}
