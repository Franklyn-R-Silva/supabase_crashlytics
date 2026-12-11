import 'dart:convert';
import 'dart:ui' show FrameTiming;

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_crashlytics/src/core/core.dart';
import 'package:supabase_crashlytics/src/performance/crashlytics_http_client.dart';
import 'package:supabase_crashlytics/src/performance/performance_module.dart';
import 'package:supabase_crashlytics/supabase_crashlytics.dart';

import '../support/harness.dart';

FrameTiming frame(int micros) => FrameTiming(
  vsyncStart: 0,
  buildStart: 0,
  buildFinish: micros,
  rasterStart: micros,
  rasterFinish: micros,
  rasterFinishWallTime: micros,
);

/// A device whose storage fails every write.
class FullDisk extends SharedPreferencesStorePlatform {
  @override
  Future<Map<String, Object>> getAll() async => {};

  @override
  Future<bool> clear() async => throw StateError('disk full');

  @override
  Future<bool> remove(String key) async => throw StateError('disk full');

  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      throw StateError('disk full');
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late FakeIngest ingest;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ingest = FakeIngest();
  });

  tearDown(() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    binding.platformDispatcher.displays.first.resetRefreshRate();
  });

  CrashlyticsCore start(
    FakeAsync async, {
    CrashlyticsOptions options = const CrashlyticsOptions(),
    FixedRandom? random,
  }) => startedCore(
    async,
    ingest,
    options: options,
    modules: [PerformanceModule()],
    random: random,
  );

  // The traces the core sends now.
  List<Map<String, Object?>> sent(FakeAsync async, CrashlyticsCore core) {
    settle(async, core.flush());
    return [
      for (final item in ingest.items)
        if (item['type'] == 'trace') item,
    ];
  }

  void lifecycle(List<AppLifecycleState> states) {
    for (final state in states) {
      binding.handleAppLifecycleStateChanged(state);
    }
  }

  const toBackground = [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ];
  const toForeground = [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ];

  // A custom trace, a manual HTTP metric, a request through the client and a
  // screen stay, all done.
  void measureEverything(FakeAsync async, CrashlyticsCore core) {
    final performance = SupabasePerformance.instance;
    final trace = performance.newTrace('t');
    settle(async, trace.start());
    settle(async, trace.stop());
    final metric = performance.newHttpMetric('https://a.com/x', 'GET');
    settle(async, metric.start());
    settle(async, metric.stop());
    final client = CrashlyticsHttpClient(
      MockClient((_) async => http.Response('ok', 200)),
    );
    settle(async, client.get(Uri.parse('https://a.com/y')));
    core
      ..setCurrentRoute('/a')
      ..setCurrentRoute(null);
    async.flushMicrotasks();
  }

  test('records custom traces, stamped by the core', () {
    fakeAsync((async) {
      final core = start(async);
      final trace = SupabasePerformance.instance.newTrace('load_cart')
        ..putAttribute('source', 'cache')
        ..incrementMetric('items', 3);
      settle(async, trace.start());
      async.elapse(const Duration(milliseconds: 250));
      settle(async, trace.stop());

      expect(sent(async, core), [
        {
          'type': 'trace',
          'id': isA<String>(),
          'session_id': core.session.id,
          'at': '2026-12-11T12:00:00.000Z',
          'user_id': null,
          'kind': 'custom',
          'name': 'load_cart',
          'duration_ms': 250.0,
          'attributes': {'source': 'cache'},
          'metrics': {'items': 3},
        },
      ]);
      settle(async, core.dispose());
    });
  });

  test('records manual and client HTTP metrics', () {
    fakeAsync((async) {
      final core = start(async);
      measureEverything(async, core);

      expect(sent(async, core).map((item) => (item['kind'], item['name'])), [
        ('custom', 't'),
        ('http', 'GET a.com/x'),
        ('http', 'GET a.com/y'),
        ('screen', '/a'),
      ]);
      expect(
        () => SupabasePerformance.instance.newHttpMetric('http://[::1', 'GET'),
        throwsFormatException,
      );
      settle(async, core.dispose());
    });
  });

  test('a session that is not sampled records nothing', () {
    fakeAsync((async) {
      final core = start(
        async,
        options: const CrashlyticsOptions(performanceSampleRate: 0),
      );

      expect(httpTraceRecorder, isNull);
      measureEverything(async, core);
      lifecycle(toBackground);

      expect(sent(async, core), isEmpty);
      settle(async, core.dispose());
    });
  });

  test('sampling is drawn again for every session', () {
    fakeAsync((async) {
      final random = FixedRandom(0.6);
      final core = start(
        async,
        options: const CrashlyticsOptions(performanceSampleRate: 0.5),
        random: random,
      );
      final first = core.session.id;
      measureEverything(async, core);
      expect(sent(async, core), isEmpty);

      random.value = 0.4;
      lifecycle(toBackground);
      async.elapse(const Duration(minutes: 31));
      lifecycle(toForeground);
      expect(core.session.id, isNot(first));
      measureEverything(async, core);

      final traces = sent(async, core);
      expect(traces, hasLength(4));
      expect(traces.map((item) => item['session_id']).toSet(), {
        core.session.id,
      });

      random.value = 0.5;
      lifecycle(toBackground);
      async.elapse(const Duration(minutes: 31));
      lifecycle(toForeground);
      expect(httpTraceRecorder, isNull);
      settle(async, core.dispose());
    });
  });

  test('consent off records nothing and unhooks the client', () {
    fakeAsync((async) {
      final core = start(async);
      final performance = SupabasePerformance.instance;
      expect(httpTraceRecorder, isNotNull);
      expect(
        settle(async, performance.isPerformanceCollectionEnabled()),
        isTrue,
      );

      settle(async, performance.setPerformanceCollectionEnabled(false));
      expect(httpTraceRecorder, isNull);
      expect(
        settle(async, performance.isPerformanceCollectionEnabled()),
        isFalse,
      );
      measureEverything(async, core);
      expect(sent(async, core), isEmpty);

      settle(async, performance.setPerformanceCollectionEnabled(true));
      expect(httpTraceRecorder, isNotNull);
      measureEverything(async, core);
      expect(sent(async, core), hasLength(4));
      settle(async, core.dispose());
    });
  });

  test('consent off at launch leaves the client unhooked', () {
    fakeAsync((async) {
      final core = start(
        async,
        options: const CrashlyticsOptions(performanceCollectionEnabled: false),
      );

      expect(httpTraceRecorder, isNull);
      settle(async, core.dispose());
    });
  });

  test('dispose unhooks the client', () {
    fakeAsync((async) {
      final core = start(async);
      expect(httpTraceRecorder, isNotNull);

      settle(async, core.dispose());

      expect(httpTraceRecorder, isNull);
      // Frame timings after dispose reach no module.
      binding.platformDispatcher.onReportTimings!([frame(1000)]);
    });
  });

  test('a screen trace counts the frames of its route', () {
    fakeAsync((async) {
      final core = start(async);
      binding.platformDispatcher.displays.first.refreshRate = 120;

      core.setCurrentRoute('/cart');
      async.elapse(const Duration(seconds: 3));
      binding.platformDispatcher.onReportTimings!([
        frame(5000),
        frame(9000),
        frame(800000),
      ]);
      core.setCurrentRoute('/checkout');
      async.flushMicrotasks();

      final trace = sent(async, core).single;
      expect(trace['name'], '/cart');
      expect(trace['duration_ms'], 3000.0);
      expect(trace['metrics'], {
        'frames_total': 3,
        'frames_slow': 2,
        'frames_frozen': 1,
      });
      settle(async, core.dispose());
    });
  });

  test('going to the background sends the screen trace', () {
    fakeAsync((async) {
      final core = start(async);
      core.setCurrentRoute('/home');
      async.elapse(const Duration(seconds: 5));

      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      async.flushMicrotasks();

      expect(ingest.items.single, containsPair('name', '/home'));
      expect(ingest.items.single, containsPair('duration_ms', 5000.0));
      settle(async, core.dispose());
    });
  });

  test('a route on screen before initialize is tracked', () {
    fakeAsync((async) {
      final core = testCore(async, ingest)..setCurrentRoute('/home');
      settle(async, core.start([PerformanceModule()]));
      async.elapse(const Duration(seconds: 2));
      core.setCurrentRoute(null);
      async.flushMicrotasks();

      expect(sent(async, core).single, containsPair('name', '/home'));
      settle(async, core.dispose());
    });
  });

  test('a trace that cannot be stored is printed, never thrown', () {
    fakeAsync((async) {
      final printed = <String>[];
      debugPrint = (message, {wrapWidth}) => printed.add(message!);
      addTearDown(() => debugPrint = debugPrintThrottled);
      final core = start(async);
      SharedPreferencesStorePlatform.instance = FullDisk();

      final trace = SupabasePerformance.instance.newTrace('t');
      settle(async, trace.start());
      settle(async, trace.stop());

      expect(printed, [
        'supabase_crashlytics: trace not recorded: Bad state: disk full',
      ]);
      settle(async, core.dispose());
    });
  });

  group('through SupabaseCrashlytics.initialize', () {
    setUp(() {
      PackageInfo.setMockInitialValues(
        appName: 'Shop',
        packageName: 'com.example.shop',
        version: '2.0.1',
        buildNumber: '41',
        buildSignature: '',
      );
    });

    tearDown(SupabaseCrashlytics.dispose);

    test('the app\'s requests are measured, the ingest call never', () async {
      final batches = <Map<String, Object?>>[];
      final client = SupabaseClient(
        'https://xyz.supabase.co',
        'anon-key',
        httpClient: CrashlyticsHttpClient(
          MockClient((request) async {
            var body = '[]';
            if (request.url.path.endsWith(CrashlyticsCore.ingestPath)) {
              final batch =
                  (jsonDecode(request.body) as Map<String, Object?>)['p_batch']!
                      as Map<String, Object?>;
              batches.add(batch);
              body = jsonEncode(FakeIngest.accept(batch));
            }
            return http.Response(
              body,
              200,
              headers: {'content-type': 'application/json'},
              request: request,
            );
          }),
        ),
      );
      addTearDown(client.dispose);
      await SupabaseCrashlytics.initialize(client);

      await client.from('items').select();
      await CrashlyticsCore.instance.flush();
      await CrashlyticsCore.instance.flush();

      final traces = [
        for (final batch in batches)
          for (final item
              in (batch['items']! as List).cast<Map<String, Object?>>())
            if (item['type'] == 'trace') item,
      ];
      expect(traces.map((trace) => trace['name']), [
        'GET xyz.supabase.co/rest/v1/items',
      ]);
      expect(batches, isNotEmpty);
    });
  });
}
