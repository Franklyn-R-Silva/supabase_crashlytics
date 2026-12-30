import 'dart:async';
import 'dart:math';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:supabase_crashlytics/src/analytics/analytics_module.dart';
import 'package:supabase_crashlytics/src/analytics/event_validation.dart';
import 'package:supabase_crashlytics/src/core/core.dart';
import 'package:supabase_crashlytics/src/core/device.dart';
import 'package:supabase_crashlytics/src/core/native_bridge.dart';
import 'package:supabase_crashlytics/src/core/options.dart';

import '../support/harness.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> printed;
  final print = debugPrint;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    // Null until something sets it.
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    printed = [];
    debugPrint = (message, {wrapWidth}) => printed.add(message ?? '');
  });

  tearDown(() {
    // A test that failed before disposing its core would leave its
    // lifecycle listener to the next ones.
    CrashlyticsCore.current?.dispose().ignore();
    debugPrint = print;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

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

  late FakeIngest ingest;
  // Each launch its own ids.
  var seed = 0;

  /// A started core with an [AnalyticsModule], for an app at [version].
  (CrashlyticsCore, AnalyticsModule) start(
    FakeAsync async, {
    String version = '1.4.0',
    CrashlyticsOptions options = const CrashlyticsOptions(),
    bool throwOnInvalid = true,
  }) {
    ingest = FakeIngest();
    final module = AnalyticsModule(throwOnInvalid: throwOnInvalid);
    final core = CrashlyticsCore(
      ingest: ingest.call,
      options: options,
      native: NativeBridge(supported: false),
      appInfo: AppInfo(version: version, build: '1', package: 'com.example'),
      deviceInfo: testDevice,
      now: () => epoch.add(async.elapsed),
      random: Random(seed++),
    );
    settle(async, core.start([module]));
    async.flushMicrotasks();
    return (core, module);
  }

  void finish(FakeAsync async, CrashlyticsCore core) {
    var done = false;
    core.dispose().then((_) => done = true);
    async.elapse(CrashlyticsCore.callTimeout);
    expect(done, isTrue);
    expect(async.pendingTimers, isEmpty);
  }

  // Sent or still queued, oldest first.
  List<Map<String, Object?>> items(CrashlyticsCore core) => [
    ...ingest.items,
    ...core.queuedItems,
  ];

  List<String> events(CrashlyticsCore core, [String? sessionId]) => [
    for (final item in items(core))
      if (item['type'] == 'event' &&
          (sessionId == null || item['session_id'] == sessionId))
        item['name']! as String,
  ];

  List<Object?> sessionsSeen(CrashlyticsCore core) => [
    for (final item in items(core))
      if (item['type'] == 'session') item['last_seen_at'],
  ];

  Map<String, Object?> lastEvent(CrashlyticsCore core) =>
      items(core).lastWhere((item) => item['type'] == 'event');

  /// The default parameters, as an event logged now carries them.
  Map<Object?, Object?> defaultsOf(
    FakeAsync async,
    CrashlyticsCore core,
    AnalyticsModule module,
  ) {
    settle(async, module.logEvent('probe', null));
    return lastEvent(core)['params']! as Map;
  }

  bool? stored(CrashlyticsCore core) =>
      core.prefs.getBool('supabase_crashlytics.first_open_done');

  group('automatic events', () {
    test('the first launch records the session, first_open and '
        'session_start', () {
      fakeAsync((async) {
        final (core, _) = start(async);
        // initialize sends at once what is queued.
        expect(core.queuedItems, isEmpty);
        final session = items(
          core,
        ).singleWhere((item) => item['type'] == 'session');

        expect(session, {
          'type': 'session',
          'id': core.session.id,
          'session_id': core.session.id,
          'at': '2026-12-11T12:00:00.000Z',
          'user_id': null,
          'last_seen_at': '2026-12-11T12:00:00.000Z',
          'engagement_ms': 0,
        });
        expect(events(core, core.session.id), ['first_open', 'session_start']);
        expect(stored(core), isTrue);
        expect(
          core.prefs.getString('supabase_crashlytics.last_app_version'),
          '1.4.0',
        );
        finish(async, core);
      });
    });

    test('later launches log first_open never again, and app_update once '
        'per new version', () {
      fakeAsync((async) {
        List<String> launch(String version) {
          final (core, _) = start(async, version: version);
          final logged = events(core, core.session.id);
          finish(async, core);
          return logged;
        }

        expect(launch('1.4.0'), ['first_open', 'session_start']);
        expect(launch('1.4.0'), ['session_start']);
        expect(launch('1.5.0'), ['app_update', 'session_start']);
        expect(launch('1.5.0'), ['session_start']);
        // Unreadable: no app_update, and 1.5.0 stays the stored one.
        expect(launch('unknown'), ['session_start']);
        expect(launch('1.5.0'), ['session_start']);

        final (core, _) = start(async, version: '1.6.0');
        expect(lastEvent(core)['name'], 'session_start');
        expect(
          items(
            core,
          ).firstWhere((item) => item['name'] == 'app_update')['params'],
          {'previous_app_version': '1.5.0'},
        );
        finish(async, core);
      });
    });

    test('a new session logs session_start, not first_open', () {
      fakeAsync((async) {
        final (core, _) = start(async);
        final first = core.session.id;

        lifecycle(toBackground);
        async.elapse(const Duration(minutes: 31));
        lifecycle(toForeground);
        async.flushMicrotasks();

        expect(core.session.id, isNot(first));
        expect(events(core), ['first_open', 'session_start', 'session_start']);
        expect(events(core, core.session.id), ['session_start']);
        // The old session went out again with the background flush.
        expect({
          for (final item in items(core))
            if (item['type'] == 'session') item['id'],
        }, orderedEquals([first, core.session.id]));
        finish(async, core);
      });
    });

    test('carry the default parameters', () {
      fakeAsync((async) {
        final (core, module) = start(async);
        module.setDefaultEventParameters({'store': 'br'});

        lifecycle(toBackground);
        async.elapse(const Duration(minutes: 31));
        lifecycle(toForeground);
        async.flushMicrotasks();

        expect(lastEvent(core)['name'], 'session_start');
        expect(lastEvent(core)['params'], {'store': 'br'});
        finish(async, core);
      });
    });

    test('store their flags only after the queue holding them', () {
      fakeAsync((async) {
        final store = HeldQueueStore({
          'flutter.supabase_crashlytics.last_app_version': '1.3.0',
        });
        SharedPreferences.resetStatic();
        SharedPreferencesStorePlatform.instance = store;
        Object? written(String name) =>
            settle(async, store.getAll())['flutter.supabase_crashlytics.$name'];

        final (core, module) = start(async);
        // The consent switch right after the session start, while nothing
        // is stored yet, decides nothing twice.
        module.onConsentChange(CollectionKind.analytics, true);
        async.flushMicrotasks();

        expect(events(core), ['first_open', 'app_update', 'session_start']);
        expect(written('first_open_done'), isNull);
        expect(written('last_app_version'), '1.3.0');

        store.release();
        async.flushMicrotasks();
        expect(written('first_open_done'), isTrue);
        expect(written('last_app_version'), '1.4.0');
        expect(events(core), ['first_open', 'app_update', 'session_start']);
        finish(async, core);
      });
    });

    test('fit with 23 default parameters, the most there can be', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({
          'supabase_crashlytics.first_open_done': true,
          'supabase_crashlytics.last_app_version': '1.3.0',
        });
        final defaults = {for (var n = 0; n < 23; n++) 'd$n': n};
        final (core, module) = start(async);
        module.setDefaultEventParameters(defaults);

        expect(
          () => module.setDefaultEventParameters({'d23': 23}),
          throwsA(isA<AnalyticsArgumentError>()),
        );
        settle(async, module.observedScreenView('/cart', 'Route'));
        expect(lastEvent(core)['name'], 'screen_view');
        expect(lastEvent(core)['params'], hasLength(25));
        finish(async, core);

        // Consent given after the defaults were set, on a new version:
        // app_update and session_start carry them too.
        final (next, again) = start(
          async,
          version: '1.5.0',
          options: const CrashlyticsOptions(analyticsCollectionEnabled: false),
        );
        again.setDefaultEventParameters(defaults);
        settle(async, next.setEnabled(CollectionKind.analytics, true));
        async.flushMicrotasks();
        expect(
          [
            for (final item in items(next))
              if (item['type'] == 'event')
                '${item['name']} ${(item['params']! as Map).length}',
          ],
          ['app_update 24', 'session_start 23'],
        );
        expect(printed, isEmpty);
        finish(async, next);
      });
    });

    test('an app_update that is dropped leaves the stored version', () {
      fakeAsync((async) {
        final long = '1.${'0' * 99}';
        SharedPreferences.setMockInitialValues({
          'supabase_crashlytics.first_open_done': true,
          'supabase_crashlytics.last_app_version': long,
        });
        final (core, _) = start(async, version: '2.0.0');

        expect(events(core), ['session_start']);
        expect(printed.single, contains('dropped app_update'));
        expect(
          core.prefs.getString('supabase_crashlytics.last_app_version'),
          long,
          reason: 'a later launch can still report the update',
        );
        finish(async, core);
      });
    });
  });

  group('collection off', () {
    test('records nothing, and turned on records what is due', () {
      fakeAsync((async) {
        final (core, module) = start(
          async,
          options: const CrashlyticsOptions(analyticsCollectionEnabled: false),
        );
        settle(async, module.logEvent('purchase', {'value': 1}));
        settle(async, module.logScreenView('/cart', null));
        settle(async, module.observedScreenView('/cart', 'Route'));
        settle(async, module.setUserProperty('plan', 'pro'));
        async.elapse(const Duration(minutes: 5));
        settle(async, core.record('crash', {'fatal': false}));

        expect([for (final item in items(core)) item['type']], ['crash']);
        expect(stored(core), isNull, reason: 'first_open still due');

        settle(async, core.setEnabled(CollectionKind.analytics, true));
        async.flushMicrotasks();

        expect(events(core), ['first_open', 'session_start']);
        expect(sessionsSeen(core), ['2026-12-11T12:05:00.000Z']);
        finish(async, core);
      });
    });

    test('turned off drops what is queued and records no session', () {
      fakeAsync((async) {
        final (core, module) = start(async);
        final sent = ingest.items.length;
        settle(async, module.logEvent('purchase', null));
        expect(core.queuedItems, hasLength(1));

        settle(async, core.setEnabled(CollectionKind.analytics, false));
        settle(async, module.logEvent('purchase', null));
        async.elapse(const Duration(minutes: 3));

        expect(core.queuedItems, isEmpty);
        expect(ingest.items, hasLength(sent));

        // Back on in the same session: the session again, no event twice.
        settle(async, core.setEnabled(CollectionKind.analytics, true));
        async.flushMicrotasks();
        expect(core.queuedItems.single, {
          'type': 'session',
          'id': core.session.id,
          'session_id': core.session.id,
          'at': '2026-12-11T12:00:00.000Z',
          'user_id': null,
          'last_seen_at': '2026-12-11T12:03:00.000Z',
          'engagement_ms': 0,
        });
        finish(async, core);
      });
    });
  });

  group('session refresh', () {
    test('rides along with every flush; an idle app makes no call', () {
      fakeAsync((async) {
        final (core, module) = start(async);
        expect(ingest.batches, hasLength(1), reason: 'initialize sends');

        async.elapse(const Duration(minutes: 10));
        expect(ingest.batches, hasLength(1), reason: 'nothing to send');

        settle(async, module.logEvent('purchase', null));
        async.elapse(const Duration(seconds: 30));
        expect(ingest.batches, hasLength(2));
        expect(sessionsSeen(core), [
          '2026-12-11T12:00:00.000Z',
          '2026-12-11T12:10:30.000Z',
        ]);
        expect(core.queuedItems, isEmpty);

        // Recorded while flushing, the session started no other flush.
        async.elapse(const Duration(minutes: 10));
        expect(ingest.batches, hasLength(2));
        finish(async, core);
      });
    });

    test('going to the background sends it with the time the app left', () {
      fakeAsync((async) {
        final (core, _) = start(async);
        async.elapse(const Duration(minutes: 5, seconds: 10));

        lifecycle(toBackground);
        async.flushMicrotasks();

        expect(ingest.batches, hasLength(2));
        expect(ingest.batches.last['items'], [
          containsPair('last_seen_at', '2026-12-11T12:05:10.000Z'),
        ]);
        finish(async, core);
      });
    });
  });

  group('engagement', () {
    List<Object?> engagement(CrashlyticsCore core) => [
      for (final item in items(core))
        if (item['type'] == 'session') item['engagement_ms'],
    ];

    test('counts the time resumed: the background pauses it', () {
      fakeAsync((async) {
        final (core, _) = start(async);
        async.elapse(const Duration(minutes: 5));
        lifecycle(toBackground);
        async.elapse(const Duration(minutes: 10));
        lifecycle(toForeground);
        async.elapse(const Duration(seconds: 30));
        // Not resumed: the app switcher, a system dialog.
        lifecycle([AppLifecycleState.inactive]);
        async.elapse(const Duration(seconds: 20));
        lifecycle([AppLifecycleState.resumed]);
        async.elapse(const Duration(seconds: 1));
        lifecycle(toBackground);
        async.flushMicrotasks();

        expect(engagement(core), [0, 300000, 331000]);
        finish(async, core);
      });
    });

    test('starts again from 0 with a new session', () {
      fakeAsync((async) {
        final (core, module) = start(async);
        async.elapse(const Duration(minutes: 5));
        lifecycle(toBackground);
        async.elapse(const Duration(minutes: 30));
        lifecycle(toForeground);
        async.elapse(const Duration(seconds: 7));
        settle(async, core.flush());
        expect(engagement(core), [0, 300000, 7000]);

        // A session that starts while the app is open.
        settle(async, module.resetAnalyticsData());
        async.elapse(const Duration(seconds: 3));
        settle(async, core.flush());
        expect(engagement(core).last, 3000);
        finish(async, core);
      });
    });

    test('is 0 for a launch in the background, until the app is resumed', () {
      fakeAsync((async) {
        lifecycle(toBackground);
        final (core, _) = start(async);
        async.elapse(const Duration(minutes: 5));
        settle(async, core.flush());
        lifecycle(toForeground);
        async.elapse(const Duration(seconds: 2));
        settle(async, core.flush());

        expect(engagement(core).first, 0);
        expect(engagement(core).last, 2000);
        finish(async, core);
      });
    });

    test('leaves out the time with collection off', () {
      fakeAsync((async) {
        final (core, _) = start(
          async,
          options: const CrashlyticsOptions(analyticsCollectionEnabled: false),
        );
        void collect(bool enabled) {
          settle(async, core.setEnabled(CollectionKind.analytics, enabled));
          async.flushMicrotasks();
        }

        async.elapse(const Duration(minutes: 5));
        collect(true);
        async.elapse(const Duration(seconds: 3));
        settle(async, core.flush());
        expect(engagement(core), [3000]);

        // Off and on again in the same session, resumed in between too.
        async.elapse(const Duration(seconds: 2));
        collect(false);
        async.elapse(const Duration(minutes: 10));
        lifecycle(toBackground);
        lifecycle(toForeground);
        async.elapse(const Duration(minutes: 10));
        collect(true);
        async.elapse(const Duration(seconds: 1));
        settle(async, core.flush());
        expect(engagement(core).last, 6000);
        finish(async, core);
      });
    });

    test('never goes back with the clock', () {
      fakeAsync((async) {
        var offset = Duration.zero;
        ingest = FakeIngest();
        final core = CrashlyticsCore(
          ingest: ingest.call,
          native: NativeBridge(supported: false),
          appInfo: testApp,
          deviceInfo: testDevice,
          now: () => epoch.add(async.elapsed + offset),
          random: Random(seed++),
        );
        settle(async, core.start([AnalyticsModule()]));
        async.elapse(const Duration(seconds: 5));
        settle(async, core.flush());
        offset = const Duration(hours: -1);
        settle(async, core.flush());
        async.elapse(const Duration(seconds: 2));
        settle(async, core.flush());

        expect(engagement(core), [0, 5000, 5000, 7000]);
        finish(async, core);
      });
    });
  });

  group('logEvent', () {
    test('records the event over the default parameters', () {
      fakeAsync((async) {
        final (core, module) = start(async);
        module.setDefaultEventParameters({'store': 'br', 'currency': 'USD'});

        settle(async, module.logEvent('purchase', {'currency': 'BRL'}));

        expect(lastEvent(core), {
          'type': 'event',
          'id': isA<String>(),
          'session_id': core.session.id,
          'at': '2026-12-11T12:00:00.000Z',
          'user_id': null,
          'name': 'purchase',
          'params': {'store': 'br', 'currency': 'BRL'},
        });
        finish(async, core);
      });
    });

    test('throws an invalid event, and records nothing', () {
      fakeAsync((async) {
        final (core, module) = start(async);
        final queued = core.queuedItems.length;

        for (final (name, parameters) in <(String, Map<String, Object>?)>[
          ('1bad', null),
          ('first_open', null),
          ('screen_view', null),
          ('purchase', {'s': 'x' * 101}),
        ]) {
          expect(
            () => settle(async, module.logEvent(name, parameters)),
            throwsA(isA<AnalyticsArgumentError>()),
            reason: name,
          );
        }
        expect(core.queuedItems, hasLength(queued));
        finish(async, core);
      });
    });

    test('without throwOnInvalid, drops it with a print', () {
      fakeAsync((async) {
        final (core, module) = start(async, throwOnInvalid: false);
        final queued = core.queuedItems.length;

        settle(async, module.logEvent('first_open', null));
        settle(async, module.setUserProperty('_plan', 'pro'));
        module.setDefaultEventParameters({'bad-key': 1});

        expect(core.queuedItems, hasLength(queued));
        expect(defaultsOf(async, core, module), isEmpty);
        expect(printed, [
          contains('event name'),
          contains('user_property name'),
          contains('parameters'),
        ]);
        finish(async, core);
      });
    });

    test('the default analytics module throws in debug builds', () {
      expect(AnalyticsModule().throwOnInvalid, kDebugMode);
    });
  });

  group('logScreenView', () {
    test('records screen_view, leaving out what is null', () {
      fakeAsync((async) {
        final (core, module) = start(async);

        settle(async, module.logScreenView('/cart', 'CartPage'));
        expect(lastEvent(core)['params'], {
          'screen_name': '/cart',
          'screen_class': 'CartPage',
        });
        settle(async, module.logScreenView(null, null));
        expect(lastEvent(core)['name'], 'screen_view');
        expect(lastEvent(core)['params'], isEmpty);
        expect(
          () => settle(async, module.logScreenView('x' * 101, null)),
          throwsA(isA<AnalyticsArgumentError>()),
        );
        finish(async, core);
      });
    });
  });

  group('setUserProperty', () {
    test('records the property, and null removes it', () {
      fakeAsync((async) {
        final (core, module) = start(async);

        settle(async, module.setUserProperty('plan', 'pro'));
        settle(async, module.setUserProperty('plan', null));

        expect(
          [
            for (final item in core.queuedItems)
              if (item['type'] == 'user_property') item['value'],
          ],
          ['pro', null],
        );
        expect(core.queuedItems.last, containsPair('name', 'plan'));
        expect(core.queuedItems.last.containsKey('value'), isTrue);
        expect(
          () => settle(async, module.setUserProperty('plan', 'v' * 37)),
          throwsA(isA<AnalyticsArgumentError>()),
        );
        finish(async, core);
      });
    });
  });

  group('setDefaultEventParameters', () {
    test('merges, removes a null value, and clears on null', () {
      fakeAsync((async) {
        final (core, module) = start(async);

        module.setDefaultEventParameters({'a': 1, 'b': 2});
        module.setDefaultEventParameters({'b': 3, 'a': null});
        expect(defaultsOf(async, core, module), {'b': 3});
        module.setDefaultEventParameters(null);
        expect(defaultsOf(async, core, module), isEmpty);
        finish(async, core);
      });
    });

    test('refuses what breaks the limits, and keeps the old ones', () {
      fakeAsync((async) {
        final (core, module) = start(async);
        module.setDefaultEventParameters({
          for (var n = 0; n < 20; n++) 'd$n': n,
        });

        expect(
          () => module.setDefaultEventParameters({
            for (var n = 0; n < 6; n++) 'e$n': n,
          }),
          throwsA(isA<AnalyticsArgumentError>()),
        );
        expect(defaultsOf(async, core, module), hasLength(20));
        // 20 defaults and 6 event parameters do not fit either.
        expect(
          () => settle(
            async,
            module.logEvent('purchase', {for (var n = 0; n < 6; n++) 'e$n': n}),
          ),
          throwsA(isA<AnalyticsArgumentError>()),
        );
        settle(
          async,
          module.logEvent('purchase', {for (var n = 0; n < 5; n++) 'e$n': n}),
        );
        expect(lastEvent(core)['params'], hasLength(25));
        finish(async, core);
      });
    });
  });

  group('resetAnalyticsData', () {
    test('changes the install id and clears only the analytics items', () {
      fakeAsync((async) {
        final (core, module) = start(async);
        final before = core.installId;
        settle(async, module.logEvent('purchase', null));
        settle(async, module.setUserProperty('plan', 'pro'));
        // What a flush records first: the session item.
        settle(async, module.onFlush());
        final analytics = {for (final item in core.queuedItems) item['id']};
        expect(
          [for (final item in core.queuedItems) item['type']],
          ['event', 'user_property', 'session'],
        );
        settle(async, core.record('crash', {'fatal': false}));
        settle(async, core.record('trace', {'name': 't'}));

        settle(async, module.resetAnalyticsData());

        expect(core.installId, isNot(before));
        expect(
          core.prefs.getString('supabase_crashlytics.install_id'),
          core.installId,
        );
        expect([
          for (final item in core.queuedItems)
            if (!analytics.contains(item['id'])) item['type'],
        ], containsAllInOrder(['crash', 'trace']));
        expect(
          core.queuedItems.where((item) => analytics.contains(item['id'])),
          isEmpty,
        );

        settle(async, module.logEvent('refund', null));
        async.elapse(const Duration(seconds: 30));
        expect(
          [for (final batch in ingest.batches) batch['install_id']],
          [before, core.installId],
        );
        expect(events(core), contains('refund'));
        expect(
          events(core).where((name) => name == 'first_open'),
          hasLength(1),
          reason: 'logged at start, not again',
        );
        expect(stored(core), isTrue);
        finish(async, core);
      });
    });
  });
}

/// Storage whose queue writes wait until [release], to see what reaches
/// the disk before the queue does.
class HeldQueueStore extends InMemorySharedPreferencesStore {
  HeldQueueStore(super.data) : super.withData();

  final _held = Completer<void>();

  void release() => _held.complete();

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key == 'flutter.supabase_crashlytics.queue') await _held.future;
    return super.setValue(valueType, key, value);
  }
}
