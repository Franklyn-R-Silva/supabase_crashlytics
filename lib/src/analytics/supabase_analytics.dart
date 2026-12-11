import '../core/core.dart';

/// Analytics on Supabase: events, user properties and screen views, with
/// the API of Firebase Analytics.
class SupabaseAnalytics {
  SupabaseAnalytics._();

  static final _instance = SupabaseAnalytics._();

  /// The analytics API. Throws a [StateError] until
  /// `SupabaseCrashlytics.initialize` has completed.
  static SupabaseAnalytics get instance {
    CrashlyticsCore.instance; // Throws before initialize.
    return _instance;
  }
}
