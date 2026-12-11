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
}
