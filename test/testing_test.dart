import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_crashlytics/src/core/core.dart';
import 'package:supabase_crashlytics/supabase_crashlytics.dart';
import 'package:supabase_crashlytics/testing.dart';

import 'support/harness.dart';

Map<String, Object?> batch(List<Map<String, Object?>> items, {int v = 1}) => {
  'v': v,
  'install_id': '8f1c0000-0000-4000-8000-000000000000',
  'items': items,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeCrashlyticsBackend backend;
  late Ingest ingest;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Shop',
      packageName: 'com.example.shop',
      version: '2.0.1',
      buildNumber: '41',
      buildSignature: '',
    );
    backend = FakeCrashlyticsBackend();
    ingest = supabaseIngest(backend.client);
  });

  tearDown(() async {
    await SupabaseCrashlytics.dispose();
    await backend.dispose();
  });

  test('stores what the app sends', () async {
    await SupabaseCrashlytics.initialize(backend.client);
    final core = CrashlyticsCore.instance;
    await core.record('event', {'name': 'purchase'});
    await core.record('crash', {'fatal': true});

    await backend.flush();

    // Two calls or one, as the flush at initialize and these records
    // interleave.
    expect(
      {for (final batch in backend.batches) batch['install_id']},
      {core.installId},
    );
    expect(
      [for (final event in backend.itemsOfType('event')) event['name']],
      ['first_open', 'session_start', 'purchase'],
    );
    expect(backend.itemsOfType('crash').single['fatal'], isTrue);
    expect(core.queuedItems, isEmpty);
  });

  // The failed call starts a backoff, which the app's own triggers wait for.
  Future<void> offlineThenOnline() async {
    backend.online = false;
    await SupabaseCrashlytics.initialize(backend.client);
    await SupabaseAnalytics.instance.logEvent(name: 'purchase');
    await backend.flush();
    backend.online = true;
    await backend.flush();
  }

  Iterable<Object?> purchases() =>
      backend.itemsOfType('event').where((e) => e['name'] == 'purchase');

  test('flush sends what was recorded offline once back online', () async {
    await offlineThenOnline();

    expect(purchases(), hasLength(1));
  });

  test('flush back online needs no time to elapse under fakeAsync', () {
    // An unmocked channel answers on the real event loop, which fakeAsync
    // does not run.
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('supabase_crashlytics');
    messenger.setMockMethodCallHandler(channel, (call) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    fakeAsync((async) {
      settle(async, offlineThenOnline());

      expect(purchases(), hasLength(1));
      settle(async, SupabaseCrashlytics.dispose());
    });
  });

  test('flush before initialize does nothing', () async {
    await backend.flush();

    expect(backend.batches, isEmpty);
  });

  test('stores an item once, and a session sent again replaces it', () async {
    final event = {'type': 'event', 'id': 'e1', 'name': 'a'};
    expect(await ingest(batch([event])), {
      'accepted': 1,
      'duplicates': 0,
      'rejected': <Object?>[],
      'retry_after_s': null,
    });
    expect(await ingest(batch([event])), containsPair('duplicates', 1));

    await ingest(
      batch([
        {'type': 'session', 'id': 's1', 'last_seen_at': 'a'},
      ]),
    );
    await ingest(
      batch([
        {'type': 'session', 'id': 's1', 'last_seen_at': 'b'},
      ]),
    );

    expect(backend.items, hasLength(2));
    expect(backend.itemsOfType('session').single['last_seen_at'], 'b');
    expect(backend.batches, hasLength(4));
  });

  test('refuses with 22023 what the database refuses as a whole', () async {
    final item = {'type': 'event', 'id': 'e1'};
    for (final refused in [
      batch([item], v: 2),
      batch(const []),
      batch([for (var i = 0; i < 501; i++) item]),
      {'v': 1},
    ]) {
      await expectLater(
        ingest(refused),
        throwsA(
          isA<PostgrestException>().having((e) => e.code, 'code', '22023'),
        ),
      );
    }
    expect(backend.batches, isEmpty);
  });

  test('offline, every call fails', () async {
    backend.online = false;

    await expectLater(
      ingest(
        batch([
          {'type': 'event', 'id': 'e1'},
        ]),
      ),
      throwsA(anything),
    );
    expect(backend.items, isEmpty);
  });

  test('only crashlytics_ingest exists', () async {
    await expectLater(
      backend.client.rpc<Object?>('other'),
      throwsA(
        isA<PostgrestException>().having((e) => e.code, 'code', 'PGRST202'),
      ),
    );
  });
}
