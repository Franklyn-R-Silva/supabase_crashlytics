import '../core/core.dart';
import 'performance_module.dart';
import 'trace.dart';

export 'crashlytics_http_client.dart' show CrashlyticsHttpClient;
export 'trace.dart' show HttpMetric, Trace;

/// Performance monitoring on Supabase: custom traces, HTTP metrics, screen
/// rendering and app start, with the API of Firebase Performance.
///
/// Screen traces need `SupabaseCrashlyticsObserver` in the app's navigator,
/// HTTP traces a [CrashlyticsHttpClient], and the app start trace a call to
/// `SupabaseCrashlytics.markAppStart()` first in `main()`.
class SupabasePerformance {
  SupabasePerformance._();

  static final _instance = SupabasePerformance._();

  /// The performance API. Throws a [StateError] until
  /// `SupabaseCrashlytics.initialize` has completed.
  static SupabasePerformance get instance {
    CrashlyticsCore.instance; // Throws before initialize.
    return _instance;
  }

  TraceRecorder get _recorder =>
      CrashlyticsCore.instance.module<PerformanceModule>().recorder;

  /// A custom trace named [name] (at most 100 characters, cut beyond),
  /// not started.
  Trace newTrace(String name) => _recorder.newTrace(name);

  /// A metric for one HTTP request, not started, for requests that do not go
  /// through a [CrashlyticsHttpClient]. [method] is the HTTP method, such as
  /// `GET`: a string, not FlutterFire's `HttpMethod` enum, so that an app
  /// can keep both packages. Throws a [FormatException] when [url] is not a
  /// URL.
  HttpMetric newHttpMetric(String url, String method) =>
      _recorder.newHttpMetric(Uri.parse(url), method);

  /// Turns the recording of traces on or off, on this device, from now on
  /// and at the next launches. Off drops the traces not sent yet.
  Future<void> setPerformanceCollectionEnabled(bool enabled) =>
      CrashlyticsCore.instance.setEnabled(CollectionKind.performance, enabled);

  /// Whether traces are recorded.
  Future<bool> isPerformanceCollectionEnabled() async =>
      CrashlyticsCore.instance.isEnabled(CollectionKind.performance);
}
