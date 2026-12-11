/// An in-memory `crashlytics_ingest` for tests of apps that use
/// supabase_crashlytics.
///
/// ```dart
/// final backend = FakeCrashlyticsBackend();
/// await SupabaseCrashlytics.initialize(backend.client);
/// ```
library;

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase/supabase.dart';

import 'src/core/core.dart';

/// A Supabase project that only has `crashlytics_ingest`, in memory, for
/// unit and widget tests of an app's code that records crashes, events and
/// traces.
///
/// Pass [client] to `SupabaseCrashlytics.initialize`, run the code under
/// test, [flush], and read what arrived in [items]:
///
/// ```dart
/// void main() {
///   // initialize reads WidgetsBinding.instance; a plain test() has none.
///   TestWidgetsFlutterBinding.ensureInitialized();
///   setUp(() => SharedPreferences.setMockInitialValues({}));
///   tearDown(SupabaseCrashlytics.dispose);
///
///   test('checkout logs a purchase', () async {
///     final backend = FakeCrashlyticsBackend();
///     await SupabaseCrashlytics.initialize(backend.client);
///
///     await checkout(cart);
///     await backend.flush();
///
///     expect(
///       backend.itemsOfType('event').where((e) => e['name'] == 'purchase'),
///       hasLength(1),
///     );
///   });
/// }
/// ```
///
/// It answers as `supabase/crashlytics.sql` does for a valid batch: every
/// item is stored once by `id`, and a `session` sent again replaces the
/// stored one. A batch the real function refuses as a whole (an unknown `v`,
/// no items, more than 500) gets its `22023` error. It does not validate
/// each item; the SQL tests do.
class FakeCrashlyticsBackend {
  /// An empty backend, online.
  FakeCrashlyticsBackend();

  /// The URL of the fake project.
  static const url = 'https://fake-crashlytics.supabase.co';

  /// A client of the fake project: pass it to
  /// `SupabaseCrashlytics.initialize`.
  late final SupabaseClient client = SupabaseClient(
    url,
    'fake-anon-key',
    httpClient: MockClient(_handle),
  );

  /// Every batch that was stored, oldest first, as the client sent it.
  final batches = <Map<String, Object?>>[];

  final _items = <String, Map<String, Object?>>{};

  /// Every item stored, in the order it first arrived.
  List<Map<String, Object?>> get items => List.unmodifiable(_items.values);

  /// The stored items of [type]: `session`, `event`, `user_property`,
  /// `crash` or `trace`.
  List<Map<String, Object?>> itemsOfType(String type) => [
    for (final item in _items.values)
      if (item['type'] == type) item,
  ];

  /// While false, every call fails as if the device were offline, so the
  /// client keeps its items and backs off: on its own it sends again only
  /// when the retry timer fires, after 5 s (±20%, doubling). [flush] does
  /// not wait for that timer.
  bool online = true;

  /// Sends what the client has queued now and completes when the client is
  /// done. Unlike the app's own flush triggers, it does not wait for a
  /// pending backoff, such as the one a call made while [online] was false
  /// starts: it ends the wait and sends at once, with no time to elapse
  /// under `fakeAsync` or `testWidgets`.
  Future<void> flush() async => CrashlyticsCore.current?.flush(now: true);

  /// Closes [client].
  Future<void> dispose() => client.dispose();

  Future<http.Response> _handle(http.Request request) async {
    if (!online) throw http.ClientException('Offline', request.url);
    if (!request.url.path.endsWith(CrashlyticsCore.ingestPath)) {
      return _json(request, 404, {
        'code': 'PGRST202',
        'message': 'Only crashlytics_ingest exists here',
      });
    }
    final batch = (jsonDecode(request.body) as Map<String, Object?>)['p_batch'];
    final list = batch is Map<String, Object?> ? batch['items'] : null;
    if (batch is! Map<String, Object?> ||
        batch['v'] != CrashlyticsCore.contractVersion ||
        list is! List<Object?> ||
        list.isEmpty ||
        list.length > 500) {
      return _json(request, 400, {
        'code': '22023',
        'message': 'crashlytics: invalid batch',
      });
    }
    batches.add(batch);
    var accepted = 0;
    var duplicates = 0;
    for (final item in list.whereType<Map<String, Object?>>()) {
      final id = item['id'] as String;
      if (_items.containsKey(id) && item['type'] != 'session') {
        duplicates++;
      } else {
        _items[id] = item;
        accepted++;
      }
    }
    return _json(request, 200, {
      'accepted': accepted,
      'duplicates': duplicates,
      'rejected': <Object?>[],
      'retry_after_s': null,
    });
  }

  // postgrest reads response.request, which a bare Response lacks.
  static http.Response _json(http.Request request, int status, Object body) =>
      http.Response(
        jsonEncode(body),
        status,
        headers: {'content-type': 'application/json'},
        request: request,
      );
}
