import '../core/core.dart';

/// Performance monitoring on Supabase: custom traces, HTTP metrics, screen
/// rendering and app start, with the API of Firebase Performance.
class SupabasePerformance {
  SupabasePerformance._();

  static final _instance = SupabasePerformance._();

  /// The performance API. Throws a [StateError] until
  /// `SupabaseCrashlytics.initialize` has completed.
  static SupabasePerformance get instance {
    CrashlyticsCore.instance; // Throws before initialize.
    return _instance;
  }
}
