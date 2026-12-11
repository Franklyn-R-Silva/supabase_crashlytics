import 'package:http/http.dart' as http;
import 'package:supabase/supabase.dart';

/// Where the symbolize command reads crashes and writes them back.
abstract interface class CrashStore {
  /// Up to [limit] crashes that wait for symbolication, ordered by
  /// `occurred_at` and `id`, only those of [buildId] when given, and only
  /// those after the crash [afterOccurredAt]/[afterId] when given
  /// (`crashlytics_unsymbolicated`).
  Future<List<Map<String, Object?>>> unsymbolicated({
    String? buildId,
    required int limit,
    String? afterOccurredAt,
    String? afterId,
  });

  /// Stores the readable trace of [crashId] and moves it to the issue of
  /// [fingerprint] (`crashlytics_symbolicate`).
  Future<void> symbolicate({
    required String crashId,
    required String stackTrace,
    required List<Map<String, Object?>> frames,
    required String fingerprint,
    required String title,
    required String subtitle,
  });

  /// Closes the connection.
  Future<void> close();
}

/// A [CrashStore] that calls the functions of `supabase/crashlytics.sql`
/// with the service role key.
class SupabaseCrashStore implements CrashStore {
  /// A store for the project at [url]; [httpClient] replaces the network in
  /// tests.
  SupabaseCrashStore(
    String url,
    String serviceRoleKey, {
    http.Client? httpClient,
  }) : _client = SupabaseClient(
         url,
         serviceRoleKey,
         // A one-shot command with no session: nothing to refresh.
         authOptions: const AuthClientOptions(autoRefreshToken: false),
         httpClient: httpClient,
       );

  final SupabaseClient _client;

  @override
  Future<List<Map<String, Object?>>> unsymbolicated({
    String? buildId,
    required int limit,
    String? afterOccurredAt,
    String? afterId,
  }) async {
    final rows = await _client.rpc<Object?>(
      'crashlytics_unsymbolicated',
      params: {
        'p_build_id': buildId,
        'p_limit': limit,
        'p_after_occurred_at': afterOccurredAt,
        'p_after_id': afterId,
      },
    );
    return [
      for (final row in rows as List? ?? const [])
        Map<String, Object?>.from(row as Map),
    ];
  }

  @override
  Future<void> symbolicate({
    required String crashId,
    required String stackTrace,
    required List<Map<String, Object?>> frames,
    required String fingerprint,
    required String title,
    required String subtitle,
  }) => _client.rpc<void>(
    'crashlytics_symbolicate',
    params: {
      'p_crash_id': crashId,
      'p_stack_trace': stackTrace,
      'p_frames': frames,
      'p_fingerprint': fingerprint,
      'p_title': title,
      'p_subtitle': subtitle,
    },
  );

  @override
  Future<void> close() => _client.dispose();
}
