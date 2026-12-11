/// Crash reporting, analytics and performance monitoring for Flutter on
/// Supabase.
///
/// ```dart
/// SupabaseCrashlytics.markAppStart();
/// await SupabaseCrashlytics.initialize(Supabase.instance.client);
/// ```
library;

export 'src/analytics/supabase_analytics.dart';
export 'src/core/options.dart';
export 'src/performance/supabase_performance.dart';
export 'src/supabase_crashlytics.dart';
