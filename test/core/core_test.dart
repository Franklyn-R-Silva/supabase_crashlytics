import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_crashlytics/src/core/core.dart';
import 'package:supabase_crashlytics/src/core/module.dart';
import 'package:supabase_crashlytics/src/core/native_bridge.dart';
import 'package:supabase_crashlytics/src/core/options.dart';

import '../support/harness.dart';

/// Writes what the core tells it into [log].
class LogModule extends CrashlyticsModule {
  LogModule(this.name, this.log);

  final String name;
  final List<String> log;
  CrashlyticsCore? core;

  @override
  Future<void> attach(CrashlyticsCore core) async {
    this.core = core;
    log.add('$name attach');
  }

  @override
  void onSessionStart(CrashlyticsSession session) =>
      log.add('$name session ${session.id}');

  @override
  void onLifecycleChange(AppLifecycleState state) =>
      log.add('$name ${state.name}');

  @override
  void onConsentChange(CollectionKind kind, bool enabled) =>
      log.add('$name ${kind.name} $enabled');

  @override
  Future<void> onFlush() async => log.add('$name flush');

  @override
  Future<void> dispose() async => log.add('$name dispose');
}

/// Throws from every hook.
class BrokenModule extends CrashlyticsModule {
  @override
  Future<void> attach(CrashlyticsCore core) async => throw StateError('attach');

  @override
  void onSessionStart(CrashlyticsSession session) => throw StateError('s');

  @override
  void onLifecycleChange(AppLifecycleState state) => throw StateError('l');

  @override
  void onConsentChange(CollectionKind kind, bool enabled) =>
      throw StateError('c');

  @override
  Future<void> onFlush() async => throw StateError('flush');

  @override
  Future<void> dispose() async => throw StateError('dispose');
}

const queueKey = 'supabase_crashlytics.queue';

Map<String, Object?> stored(String type, String id, [String pad = '']) => {
  'type': type,
  'id': id,
  'session_id': null,
  'at': '2026-12-10T08:00:00.000Z',
  'user_id': null,
  if (pad.isNotEmpty) 'pad': pad,
};

/// [json] the way Postgres prints a jsonb: a space after every ':' and ','
/// outside strings.
String jsonbText(String json) {
  final out = StringBuffer();
  var inString = false;
  var escaped = false;
  for (final char in json.split('')) {
    out.write(char);
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (char == r'\') {
        escaped = true;
      } else if (char == '"') {
        inString = false;
      }
    } else if (char == '"') {
      inString = true;
    } else if (char == ':' || char == ',') {
      out.write(' ');
    }
  }
  return out.toString();
}

/// Answers like the database: jsonb refuses U+0000 (22P05) and an unpaired
/// surrogate (22P02); `jsonEncode` writes both as `\u` escapes.
Object? postgres(Map<String, Object?> batch) {
  final text = jsonEncode(batch);
  if (text.contains(r'\u0000')) {
    throw const PostgrestException(
      message: 'unsupported Unicode escape sequence',
      code: '22P05',
    );
  }
  if (RegExp(r'\\ud[89a-f][0-9a-f]{2}').hasMatch(text)) {
    throw const PostgrestException(
      message: 'invalid input syntax for type json',
      code: '22P02',
    );
  }
  return FakeIngest.accept(batch);
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> printed;
  final print = debugPrint;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    printed = [];
    debugPrint = (message, {wrapWidth}) => printed.add(message ?? '');
  });

  tearDown(() {
    debugPrint = print;
    // No listener is left, so the binding can jump back without the
    // listener's transition checks.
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

  // Disposing waits for a call in progress, which can take until its
  // timeout.
  void finish(FakeAsync async, CrashlyticsCore core) {
    var done = false;
    core.dispose().then((_) => done = true);
    async.elapse(CrashlyticsCore.callTimeout);
    expect(done, isTrue);
    expect(async.pendingTimers, isEmpty);
  }

  Map<String, Object?> record(
    FakeAsync async,
    CrashlyticsCore core,
    String type, [
    Map<String, Object?> fields = const {},
  ]) => settle(async, core.record(type, fields))!;

  List<Object?> queuedIds(CrashlyticsCore core) => [
    for (final item in core.queuedItems) item['id'],
  ];

  List<Object?> storedIds(SharedPreferences prefs) => [
    for (final item in jsonDecode(prefs.getString(queueKey) ?? '[]') as List)
      (item as Map)['id'],
  ];

  group('start', () {
    test('makes the install id once and keeps it', () {
      fakeAsync((async) {
        final first = startedCore(async, FakeIngest());
        final id = first.installId;
        finish(async, first);
        final second = startedCore(async, FakeIngest());

        expect(id, matches(RegExp(r'^[0-9a-f-]{36}$')));
        expect(second.installId, id);
        expect(second.prefs.getString('supabase_crashlytics.install_id'), id);
        finish(async, second);
      });
    });

    test('starts a session and stores it', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());

        expect(core.session.startedAt, epoch);
        expect(
          jsonDecode(core.prefs.getString('supabase_crashlytics.session')!),
          {'id': core.session.id, 'last_seen': '2026-12-11T12:00:00.000Z'},
        );
        expect(core.app, same(testApp));
        expect(core.device.toJson(), testDevice.toJson());
        expect(core.appStartedAt, epoch);
        finish(async, core);
      });
    });

    test('attaches the modules in order, then starts their session', () {
      fakeAsync((async) {
        final log = <String>[];
        final a = LogModule('a', log);
        final b = LogModule('b', log);
        final core = startedCore(async, FakeIngest(), modules: [a, b]);
        final id = core.session.id;

        expect(log, ['a attach', 'b attach', 'a session $id', 'b session $id']);
        expect(a.core, same(core));
        expect(core.modules, [a, b]);
        expect(core.module<LogModule>(), same(a));
        expect(CrashlyticsCore.current, same(core));
        expect(CrashlyticsCore.instance, same(core));

        log.clear();
        finish(async, core);
        expect(log, ['b dispose', 'a dispose']);
        expect(CrashlyticsCore.current, isNull);
        expect(() => CrashlyticsCore.instance, throwsStateError);
      });
    });

    test('a module that throws does not stop the others', () {
      fakeAsync((async) {
        final log = <String>[];
        final core = startedCore(
          async,
          FakeIngest(),
          modules: [BrokenModule(), LogModule('a', log)],
        );
        lifecycle(toBackground);
        async.flushMicrotasks();
        settle(async, core.setEnabled(CollectionKind.analytics, false));
        finish(async, core);

        expect(log, [
          'a attach',
          'a session ${core.session.id}',
          'a inactive',
          'a hidden',
          'a paused',
          'a flush',
          'a analytics false',
          'a dispose',
        ]);
        expect(printed.where((line) => line.contains('failed')), hasLength(8));
      });
    });

    test('cannot start twice', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());

        expect(() => settle(async, core.start(const [])), throwsStateError);
        finish(async, core);
      });
    });

    test('sends what an earlier run left in the queue', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({
          queueKey: jsonEncode([stored('event', 'e1'), stored('crash', 'c1')]),
        });
        final ingest = FakeIngest();
        final core = startedCore(async, ingest);

        expect(ingest.items, [stored('event', 'e1'), stored('crash', 'c1')]);
        expect(core.queuedItems, isEmpty);
        finish(async, core);
      });
    });

    test('drops queued items of an unknown type or of a kind turned off', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({
          queueKey: jsonEncode([
            stored('event', 'e1'),
            stored('crash', 'c1'),
            stored('trace', 't1'),
            stored('future_type', 'f1'),
          ]),
          'supabase_crashlytics.consent.analytics': false,
          'supabase_crashlytics.consent.crash': false,
        });
        final core = startedCore(
          async,
          FakeIngest(),
          options: const CrashlyticsOptions(
            performanceCollectionEnabled: false,
          ),
        );

        expect(queuedIds(core), ['c1']);
        expect(storedIds(core.prefs), ['c1']);
        finish(async, core);
      });
    });

    test('initializes the native side and sends it the metadata', () {
      fakeAsync((async) {
        const channel = MethodChannel('supabase_crashlytics');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return call.method == 'initialize'
              ? {'os_version': '14 (API 34)', 'model': 'Pixel 7'}
              : null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final core = startedCore(
          async,
          FakeIngest(),
          native: NativeBridge(supported: true),
        );

        expect(core.device.osVersion, '14 (API 34)');
        expect(core.device.model, 'Pixel 7');
        expect(core.device.manufacturer, 'Google');
        expect(calls.map((call) => call.method), ['initialize', 'setMetadata']);
        expect(calls.last.arguments, {
          'install_id': core.installId,
          'session_id': core.session.id,
          'user_id': null,
          'keys': <String, Object?>{},
          'logs': <Object?>[],
          'app': testApp.toJson(),
        });

        core
          ..setCustomKey('screen', 'cart')
          ..setCustomKey('step', 2)
          ..addLog('tapped checkout');
        async.elapse(const Duration(milliseconds: 249));
        expect(calls, hasLength(2));
        async.elapse(const Duration(milliseconds: 1));
        expect(calls, hasLength(3));
        expect(
          calls.last.arguments,
          containsPair('keys', {'screen': 'cart', 'step': 2}),
        );
        expect((calls.last.arguments as Map)['logs'], [
          {'at': '2026-12-11T12:00:00.000Z', 'message': 'tapped checkout'},
        ]);

        settle(async, core.setUserId('u-42'));
        core.setCustomKey('screen', 'pay');
        finish(async, core);
        expect(calls, hasLength(3));
      });
    });
  });

  group('record', () {
    test('stamps id, session, time and user', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());
        settle(async, core.setUserId('u-42'));
        async.elapse(const Duration(seconds: 3));

        final item = record(async, core, 'event', {'name': 'purchase'});

        expect(item, {
          'type': 'event',
          'id': matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4')),
          'session_id': core.session.id,
          'at': '2026-12-11T12:00:03.000Z',
          'user_id': 'u-42',
          'name': 'purchase',
        });
        expect(() => item['x'] = 1, throwsUnsupportedError);
        expect(core.queuedItems, [item]);
        finish(async, core);
      });
    });

    test('keeps the stamps it is given', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());
        settle(async, core.setUserId('u-42'));

        final item = record(async, core, 'crash', {
          'type': 'event',
          'id': null,
          'at': null,
          'session_id': null,
          'user_id': null,
          'reason': null,
          'fatal': true,
        });
        final given = record(async, core, 'session', {
          'id': 's-1',
          'session_id': 's-1',
          'at': '2026-12-11T09:00:00.000-03:00',
          'user_id': 'u-1',
        });

        expect(item['type'], 'crash');
        expect(item['id'], isA<String>());
        expect(item['at'], '2026-12-11T12:00:00.000Z');
        expect(item['session_id'], isNull);
        expect(item['user_id'], isNull);
        expect(item, containsPair('reason', null));
        expect(item['fatal'], isTrue);
        expect(given, {
          'type': 'session',
          'id': 's-1',
          'session_id': 's-1',
          'at': '2026-12-11T09:00:00.000-03:00',
          'user_id': 'u-1',
        });
        finish(async, core);
      });
    });

    test('a session item has id == session_id', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());
        final current = record(async, core, 'session');
        final byId = record(async, core, 'session', {'id': 's-1'});
        final bySession = record(async, core, 'session', {'session_id': 's-2'});
        final both = record(async, core, 'session', {
          'id': 's-3',
          'session_id': 's-3',
        });

        expect(
          [current['id'], current['session_id']],
          [core.session.id, core.session.id],
        );
        expect([byId['id'], byId['session_id']], ['s-1', 's-1']);
        expect([bySession['id'], bySession['session_id']], ['s-2', 's-2']);
        expect([both['id'], both['session_id']], ['s-3', 's-3']);
        expect(
          () => settle(
            async,
            core.record('session', {'id': 's-4', 'session_id': 's-5'}),
          ),
          throwsArgumentError,
        );
        finish(async, core);
      });
    });

    test('stores the queue before it returns', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());
        final item = record(async, core, 'trace', {'name': 'load'});

        expect(storedIds(core.prefs), [item['id']]);
        finish(async, core);
      });
    });

    test('refuses an unknown type, values that are not JSON, a huge item', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());

        expect(
          () => settle(async, core.record('log', const {})),
          throwsArgumentError,
        );
        expect(
          () => settle(async, core.record('event', {'when': DateTime(2026)})),
          throwsArgumentError,
        );
        expect(
          () => settle(async, core.record('event', {'id': 7})),
          throwsArgumentError,
        );
        expect(
          () => settle(async, core.record('crash', {'pad': 'x' * 921600})),
          throwsArgumentError,
        );
        expect(core.queuedItems, isEmpty);
        finish(async, core);
      });
    });

    test('is a StateError before start and nothing after dispose', () {
      fakeAsync((async) {
        final core = testCore(async, FakeIngest());
        expect(
          () => settle(async, core.record('event', const {})),
          throwsStateError,
        );
        settle(async, core.flush());
        settle(async, core.start(const []));
        finish(async, core);

        expect(settle(async, core.record('crash', const {})), isNull);
        settle(async, core.dispose());
      });
    });

    test('prints what it queues with debugPrintReports', () {
      fakeAsync((async) {
        final core = startedCore(
          async,
          FakeIngest(),
          options: const CrashlyticsOptions(debugPrintReports: true),
        );
        record(async, core, 'event', {'name': 'purchase'});
        async.elapse(const Duration(seconds: 30));

        expect(printed.first, startsWith('supabase_crashlytics: queued {'));
        expect(printed.first, contains('"name":"purchase"'));
        expect(printed.last, startsWith('supabase_crashlytics: sent 1 items'));
        finish(async, core);
      });
    });
  });

  group('flush triggers', () {
    test('30 seconds after the first unsent item', () {
      fakeAsync((async) {
        final ingest = FakeIngest();
        final core = startedCore(async, ingest);
        record(async, core, 'event');
        async.elapse(const Duration(seconds: 10));
        record(async, core, 'event');
        async.elapse(const Duration(seconds: 19));
        expect(ingest.batches, isEmpty);

        async.elapse(const Duration(seconds: 1));
        expect(ingest.batches.single['items'], hasLength(2));
        expect(core.queuedItems, isEmpty);
        expect(storedIds(core.prefs), isEmpty);

        record(async, core, 'event');
        async.elapse(const Duration(seconds: 30));
        expect(ingest.batches, hasLength(2));
        finish(async, core);
      });
    });

    test('debugView sends every item right away and prints the install id', () {
      fakeAsync((async) {
        final ingest = FakeIngest();
        final core = startedCore(
          async,
          ingest,
          options: const CrashlyticsOptions(debugView: true),
        );
        expect(printed, ['supabase_crashlytics: install id ${core.installId}']);
        record(async, core, 'event', {'name': 'one'});
        record(async, core, 'event', {'name': 'two'});
        expect(
          [for (final batch in ingest.batches) batch['items']],
          [hasLength(1), hasLength(1)],
        );
        expect(core.queuedItems, isEmpty);

        // A failed call still backs off, and what comes meanwhile waits.
        ingest.answer = (_) => throw Exception('offline');
        record(async, core, 'event', {'name': 'three'});
        record(async, core, 'event', {'name': 'four'});
        expect(ingest.batches, hasLength(3));
        ingest.answer = FakeIngest.accept;
        async.elapse(const Duration(seconds: 5));
        expect(ingest.batches.last['items'], hasLength(2));

        settle(async, core.resetInstallId());
        expect(
          printed.last,
          'supabase_crashlytics: install id ${core.installId}',
        );
        finish(async, core);
      });
    });

    test('flushInterval sets the wait', () {
      fakeAsync((async) {
        final ingest = FakeIngest();
        final core = startedCore(
          async,
          ingest,
          options: const CrashlyticsOptions(
            flushInterval: Duration(seconds: 5),
          ),
        );
        record(async, core, 'event');
        async.elapse(const Duration(seconds: 5));

        expect(ingest.batches, hasLength(1));
        finish(async, core);
      });
    });

    test('50 unsent items', () {
      fakeAsync((async) {
        final ingest = FakeIngest();
        final core = startedCore(async, ingest);
        for (var i = 0; i < 49; i++) {
          record(async, core, 'event');
        }
        expect(ingest.batches, isEmpty);

        record(async, core, 'event');
        expect(ingest.batches.single['items'], hasLength(50));
        finish(async, core);
      });
    });

    test('the app going to the background, after the modules hear it', () {
      fakeAsync((async) {
        final log = <String>[];
        final ingest = FakeIngest()
          ..answer = (batch) {
            log.add('sent');
            return FakeIngest.accept(batch);
          };
        final core = startedCore(async, ingest, modules: [LogModule('m', log)]);
        record(async, core, 'event');
        log.clear();

        lifecycle([AppLifecycleState.inactive]);
        async.flushMicrotasks();
        expect(ingest.batches, isEmpty);
        lifecycle([AppLifecycleState.hidden]);
        async.flushMicrotasks();

        expect(log, ['m inactive', 'm hidden', 'm flush', 'sent']);
        lifecycle([AppLifecycleState.paused]);
        async.flushMicrotasks();
        expect(ingest.batches, hasLength(1));
        finish(async, core);
      });
    });
  });

  group('sending', () {
    test('sends the batch of the contract', () {
      fakeAsync((async) {
        final ingest = FakeIngest();
        final core = startedCore(async, ingest);
        final item = record(async, core, 'event', {'name': 'purchase'});
        settle(async, core.flush());

        expect(ingest.batches.single, {
          'v': 1,
          'install_id': core.installId,
          'app': testApp.toJson(),
          'device': testDevice.toJson(),
          'items': [item],
        });
        finish(async, core);
      });
    });

    test('sourceRevision is app.revision, also in the native metadata', () {
      final sha = 'a1b2' * 16;
      for (final (given, sent) in [
        ('0123abc', {'revision': '0123abc'}),
        (sha, {'revision': sha}),
        // String.fromEnvironment in a build without the define.
        ('', <String, String>{}),
        // Ingest would refuse the whole batch.
        ('${sha}0', <String, String>{}),
      ]) {
        fakeAsync((async) {
          final ingest = FakeIngest();
          final core = startedCore(
            async,
            ingest,
            options: CrashlyticsOptions(sourceRevision: given),
          );
          record(async, core, 'event', {'name': 'purchase'});
          settle(async, core.flush());

          final app = {...testApp.toJson(), ...sent};
          expect(ingest.batches.single['app'], app);
          expect(core.metadata['app'], app);
          finish(async, core);
        });
      }
    });

    test('splits by count', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({
          queueKey: jsonEncode([
            for (var i = 0; i < 1000; i++) stored('event', 'e$i'),
          ]),
        });
        final ingest = FakeIngest();
        final core = startedCore(async, ingest);

        expect(ingest.batches.map((b) => (b['items']! as List).length), [
          500,
          500,
        ]);
        expect(ingest.items.first['id'], 'e0');
        expect(ingest.items.last['id'], 'e999');
        finish(async, core);
      });
    });

    test('splits by size', () {
      fakeAsync((async) {
        final pad = 'x' * (200 * 1024);
        SharedPreferences.setMockInitialValues({
          queueKey: jsonEncode([
            for (var i = 0; i < 9; i++) stored('crash', 'c$i', pad),
          ]),
        });
        final ingest = FakeIngest();
        final core = startedCore(async, ingest);

        expect(ingest.batches.map((b) => (b['items']! as List).length), [
          4,
          4,
          1,
        ]);
        for (final batch in ingest.batches) {
          expect(utf8.encode(jsonEncode(batch)).length, lessThan(900 * 1024));
        }
        finish(async, core);
      });
    });

    test(
      'a full call stays under the 2 MiB of jsonb text the server allows',
      () {
        fakeAsync((async) {
          final ingest = FakeIngest();
          final core = startedCore(async, ingest);
          // One-digit array elements: the most ':' and ',' per byte, so the
          // most that jsonb's spaces can add.
          for (var i = 0; i < 12; i++) {
            record(async, core, 'crash', {'pad': List.filled(48000, 0)});
          }
          settle(async, core.flush());

          final compact = jsonEncode(ingest.batches.first);
          expect(ingest.batches.first['items'], hasLength(9));
          expect(utf8.encode(compact).length, lessThanOrEqualTo(900 * 1024));
          expect(
            utf8.encode(jsonbText(compact)).length,
            lessThanOrEqualTo(2 * 1024 * 1024),
          );
          finish(async, core);
        });
      },
    );

    test('a record during a flush is not lost', () {
      fakeAsync((async) {
        final held = Completer<Object?>();
        final ingest = FakeIngest()..answer = (batch) => held.future;
        final core = startedCore(async, ingest);
        final first = record(async, core, 'event');
        unawaited(core.flush());
        async.flushMicrotasks();
        expect(ingest.batches, hasLength(1));

        final second = record(async, core, 'event');
        held.complete(FakeIngest.accept(ingest.batches.single));
        async.flushMicrotasks();

        expect(queuedIds(core), [second['id']]);
        expect(storedIds(core.prefs), [second['id']]);
        expect(ingest.items.single['id'], first['id']);

        ingest.answer = FakeIngest.accept;
        async.elapse(const Duration(seconds: 30));
        expect(ingest.items.last['id'], second['id']);
        expect(core.queuedItems, isEmpty);
        finish(async, core);
      });
    });

    test('a session sent again during a flush replaces the queued one', () {
      fakeAsync((async) {
        final held = Completer<Object?>();
        final ingest = FakeIngest()..answer = (batch) => held.future;
        final core = startedCore(async, ingest);
        record(async, core, 'session', {'id': 's', 'last_seen_at': 'a'});
        unawaited(core.flush());
        async.flushMicrotasks();
        record(async, core, 'session', {'id': 's', 'last_seen_at': 'b'});
        held.complete(FakeIngest.accept(ingest.batches.single));
        async.flushMicrotasks();

        expect(core.queuedItems.single['last_seen_at'], 'b');
        finish(async, core);
      });
    });

    // 600 items of [type] left by an earlier run: the flush at start plans
    // two calls, 500 and 100, and the first is held open.
    (CrashlyticsCore, FakeIngest, Completer<Object?>) heldFlush(
      FakeAsync async, [
      String type = 'event',
    ]) {
      SharedPreferences.setMockInitialValues({
        queueKey: jsonEncode([
          for (var i = 0; i < 600; i++) stored(type, '$type$i'),
        ]),
      });
      final first = Completer<Object?>();
      final ingest = FakeIngest();
      ingest.answer = (batch) =>
          ingest.batches.length == 1 ? first.future : FakeIngest.accept(batch);
      final core = startedCore(async, ingest);
      expect(ingest.batches.single['items'], hasLength(500));
      return (core, ingest, first);
    }

    test('analytics turned off during a flush: no later call sends it', () {
      fakeAsync((async) {
        final (core, ingest, first) = heldFlush(async);

        settle(async, core.setEnabled(CollectionKind.analytics, false));
        expect(core.queuedItems, isEmpty);
        // The call on the wire still arrives; the second is not made.
        first.complete(FakeIngest.accept(ingest.batches.single));
        async.elapse(const Duration(minutes: 1));

        expect(ingest.batches, hasLength(1));
        finish(async, core);
      });
    });

    test('resetAnalyticsData during a flush: no old item under the new id', () {
      fakeAsync((async) {
        final (core, ingest, first) = heldFlush(async);
        final old = core.installId;

        // What AnalyticsModule.resetAnalyticsData does.
        settle(
          async,
          core.removeQueued(
            (item) =>
                CollectionKind.ofType[item['type']] == CollectionKind.analytics,
          ),
        );
        settle(async, core.resetInstallId());
        first.complete(FakeIngest.accept(ingest.batches.single));
        async.elapse(const Duration(minutes: 1));

        expect(ingest.batches.single['install_id'], old);
        finish(async, core);
      });
    });

    test(
      'crashes deleted or held during a flush: no later call sends them',
      () {
        for (final (drop, held)
            in <(Future<void> Function(CrashlyticsCore), int)>[
              // What CrashModule.deleteUnsentReports does.
              (
                (core) => core.removeQueued((item) => item['type'] == 'crash'),
                0,
              ),
              ((core) => core.setEnabled(CollectionKind.crash, false), 100),
            ]) {
          fakeAsync((async) {
            final (core, ingest, first) = heldFlush(async, 'crash');

            settle(async, drop(core));
            first.complete(FakeIngest.accept(ingest.batches.single));
            async.elapse(const Duration(minutes: 1));

            expect(ingest.batches, hasLength(1));
            expect(core.queuedItems, hasLength(held));
            finish(async, core);
          });
        }
      },
    );

    test('the halves of a timed-out call leave out what was dropped', () {
      fakeAsync((async) {
        final ingest = FakeIngest()
          ..answer = (batch) => Completer<Object?>().future;
        final core = startedCore(async, ingest);
        for (var i = 0; i < 2; i++) {
          record(async, core, 'crash', {'id': 'c$i'});
          record(async, core, 'event', {'id': 'e$i'});
        }
        unawaited(core.flush());
        async.flushMicrotasks();
        ingest.answer = FakeIngest.accept;

        settle(async, core.setEnabled(CollectionKind.analytics, false));
        async.elapse(CrashlyticsCore.callTimeout);

        expect(
          [
            for (final batch in ingest.batches)
              [for (final item in batch['items']! as List) (item as Map)['id']],
          ],
          [
            ['c0', 'e0', 'c1', 'e1'],
            ['c0'],
            ['c1'],
          ],
        );
        expect(core.queuedItems, isEmpty);
        finish(async, core);
      });
    });

    test('one flush at a time, then once more for what came meanwhile', () {
      fakeAsync((async) {
        final held = Completer<Object?>();
        final ingest = FakeIngest()..answer = (batch) => held.future;
        final core = startedCore(async, ingest);
        record(async, core, 'event');
        final flush = core.flush();
        async.flushMicrotasks();
        record(async, core, 'event');
        final again = core.flush();

        expect(again, same(flush));
        async.flushMicrotasks();
        expect(ingest.batches, hasLength(1));

        ingest.answer = FakeIngest.accept;
        held.complete(FakeIngest.accept(ingest.batches.single));
        settle(async, again);
        expect(ingest.batches, hasLength(2));
        expect(core.queuedItems, isEmpty);
        finish(async, core);
      });
    });

    test('backs off from 5 seconds, doubling, while the network fails', () {
      fakeAsync((async) {
        final times = <Duration>[];
        final ingest = FakeIngest()
          ..answer = (batch) {
            times.add(async.elapsed);
            throw http.ClientException('offline');
          };
        final core = startedCore(async, ingest);
        record(async, core, 'event');
        unawaited(core.flush());
        async.elapse(const Duration(minutes: 31));

        expect(times.map((time) => time.inSeconds), [
          0,
          5,
          15,
          35,
          75,
          155,
          315,
          635,
          1235,
          1835,
        ]);
        expect(core.queuedItems, hasLength(1));

        // A success resets the schedule.
        ingest.answer = FakeIngest.accept;
        async.elapse(const Duration(minutes: 10));
        expect(core.queuedItems, isEmpty);
        ingest.answer = (batch) {
          times.add(async.elapsed);
          throw http.ClientException('offline');
        };
        times.clear();
        record(async, core, 'event');
        unawaited(core.flush());
        async.elapse(const Duration(seconds: 5));
        expect(times, hasLength(2));
        expect(times.last - times.first, const Duration(seconds: 5));
        finish(async, core);
      });
    });

    test('jitter keeps the backoff within 20%', () {
      for (final (value, seconds) in [(0.0, 4), (0.999999, 6)]) {
        fakeAsync((async) {
          final times = <Duration>[];
          final ingest = FakeIngest()
            ..answer = (batch) {
              times.add(async.elapsed);
              throw http.ClientException('offline');
            };
          final core = startedCore(async, ingest, random: FixedRandom(value));
          record(async, core, 'event');
          unawaited(core.flush());
          async.elapse(const Duration(seconds: 7));

          expect(times[1].inMilliseconds, closeTo(seconds * 1000, 1));
          finish(async, core);
        });
      }
    });

    test('nothing is sent while a backoff is pending', () {
      fakeAsync((async) {
        final ingest = FakeIngest()
          ..answer = (batch) => throw http.ClientException('offline');
        final core = startedCore(async, ingest);
        record(async, core, 'event');
        unawaited(core.flush());
        async.flushMicrotasks();
        expect(ingest.batches, hasLength(1));

        settle(async, core.flush());
        for (var i = 0; i < 60; i++) {
          record(async, core, 'event');
        }
        lifecycle(toBackground);
        async.elapse(const Duration(milliseconds: 4999));
        expect(ingest.batches, hasLength(1));

        async.elapse(const Duration(milliseconds: 1));
        expect(ingest.batches, hasLength(2));
        expect(ingest.batches.last['items'], hasLength(61));
        finish(async, core);
      });
    });

    test('a string jsonb refuses does not block the queue', () {
      fakeAsync((async) {
        final lead = String.fromCharCode(0xd800);
        final ingest = FakeIngest()..answer = postgres;
        final core = startedCore(async, ingest);
        record(async, core, 'crash', {
          'id': 'bad',
          'message': 'nul \u0000 here',
          'keys': {'k$lead': 'v$lead'},
        });
        for (var i = 0; i < 3; i++) {
          record(async, core, 'event', {'id': 'e$i'});
        }
        settle(async, core.flush());

        expect(core.queuedItems, isEmpty);
        expect(ingest.items.map((item) => item['id']), [
          'bad',
          'e0',
          'e1',
          'e2',
        ]);
        expect(ingest.items.first['message'], 'nul \u{fffd} here');
        expect(ingest.items.first['keys'], {'k\u{fffd}': 'v\u{fffd}'});
        finish(async, core);
      });
    });

    test('22P02 and 22P05 drop only the items of that call', () {
      for (final code in ['22P02', '22P05']) {
        fakeAsync((async) {
          SharedPreferences.setMockInitialValues({
            queueKey: jsonEncode([
              for (var i = 0; i < 600; i++) stored('event', 'e$i'),
            ]),
          });
          var calls = 0;
          final ingest = FakeIngest()
            ..answer = (batch) => ++calls == 1
                ? throw PostgrestException(message: 'bad text', code: code)
                : FakeIngest.accept(batch);
          final core = startedCore(async, ingest);

          expect(ingest.batches, hasLength(2));
          expect(core.queuedItems, isEmpty);
          expect(ingest.items.first['id'], 'e0');
          expect(printed, contains(contains('ingest refused 500 items')));
          finish(async, core);
        });
      }
    });

    test('a statement timeout sends the batch again in halves', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({
          queueKey: jsonEncode([
            for (var i = 0; i < 10; i++) stored('event', 'e$i'),
          ]),
        });
        final ingest = FakeIngest()
          ..answer = (batch) => (batch['items']! as List).length > 3
              ? throw const PostgrestException(
                  message: 'canceling statement due to statement timeout',
                  code: '57014',
                )
              : FakeIngest.accept(batch);
        final core = startedCore(async, ingest);

        expect(
          ingest.batches.map((batch) => (batch['items']! as List).length),
          [10, 5, 2, 3, 5, 2, 3],
        );
        expect(core.queuedItems, isEmpty);
        expect(
          [
            for (final batch in ingest.batches)
              if ((batch['items']! as List).length <= 3)
                for (final item in batch['items']! as List) (item as Map)['id'],
          ],
          [for (var i = 0; i < 10; i++) 'e$i'],
        );
        finish(async, core);
      });
    });

    test('one item that times out alone is dropped and printed', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({
          queueKey: jsonEncode([
            for (var i = 0; i < 4; i++)
              {...stored('event', 'e$i'), 'slow': i == 1},
          ]),
        });
        final sent = <Object?>[];
        final ingest = FakeIngest()
          ..answer = (batch) {
            final items = (batch['items']! as List)
                .cast<Map<String, Object?>>();
            if (items.any((item) => item['slow'] == true)) {
              throw const PostgrestException(message: 'timeout', code: '57014');
            }
            sent.addAll(items.map((item) => item['id']));
            return FakeIngest.accept(batch);
          };
        final core = startedCore(async, ingest);

        expect(sent, ['e0', 'e2', 'e3']);
        expect(core.queuedItems, isEmpty);
        expect(
          printed,
          contains(contains('dropped an item the database timed out on')),
        );
        finish(async, core);
      });
    });

    test('22023 drops only the items of that call', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({
          queueKey: jsonEncode([
            for (var i = 0; i < 600; i++) stored('event', 'e$i'),
          ]),
        });
        final ingest = FakeIngest()
          ..answer = (batch) => (batch['items']! as List).length == 500
              ? throw const PostgrestException(
                  message: 'crashlytics: too many items',
                  code: '22023',
                )
              : throw http.ClientException('offline');
        final core = startedCore(async, ingest);

        expect(ingest.batches, hasLength(2));
        expect(queuedIds(core), [for (var i = 500; i < 600; i++) 'e$i']);
        expect(storedIds(core.prefs), queuedIds(core));
        expect(
          printed,
          contains(contains('ingest refused 500 items: crashlytics: too many')),
        );
        finish(async, core);
      });
    });

    test('any other database error keeps the items and backs off', () {
      fakeAsync((async) {
        final times = <Duration>[];
        final ingest = FakeIngest()
          ..answer = (batch) {
            times.add(async.elapsed);
            throw const PostgrestException(
              message: 'Could not find the function',
              code: 'PGRST202',
            );
          };
        final core = startedCore(async, ingest);
        record(async, core, 'event');
        unawaited(core.flush());
        async.elapse(const Duration(seconds: 15));

        expect(times.map((time) => time.inSeconds), [0, 5, 15]);
        expect(core.queuedItems, hasLength(1));
        finish(async, core);
      });
    });

    test('an answer that is not the contract keeps the items', () {
      fakeAsync((async) {
        final ingest = FakeIngest()..answer = (batch) => null;
        final core = startedCore(async, ingest);
        record(async, core, 'event');
        unawaited(core.flush());
        async.elapse(const Duration(seconds: 5));

        expect(ingest.batches, hasLength(2));
        expect(core.queuedItems, hasLength(1));
        finish(async, core);
      });
    });

    test('a call that takes over 10 seconds fails', () {
      fakeAsync((async) {
        final times = <Duration>[];
        final ingest = FakeIngest()
          ..answer = (batch) {
            times.add(async.elapsed);
            return Completer<Object?>().future;
          };
        final core = startedCore(async, ingest);
        record(async, core, 'event');
        unawaited(core.flush());
        async.elapse(const Duration(seconds: 15));

        expect(times.map((time) => time.inSeconds), [0, 15]);
        expect(core.queuedItems, hasLength(1));
        finish(async, core);
      });
    });

    test('a 576 kbit/s uplink drains a full call in halves', () {
      fakeAsync((async) {
        // The server answers once the body is uploaded at 72,000 bytes/s, and
        // stores the items then, even for a call the client gave up on.
        final stored = <Object?, int>{};
        final ingest = FakeIngest()
          ..answer = (batch) {
            final bytes = utf8.encode(jsonEncode(batch)).length;
            final upload = Duration(microseconds: bytes * 1000000 ~/ 72000);
            return Future.delayed(upload, () {
              for (final item in batch['items']! as List) {
                stored.update(
                  (item as Map)['id'],
                  (n) => n + 1,
                  ifAbsent: () => 1,
                );
              }
              return FakeIngest.accept(batch);
            });
          };
        final core = startedCore(async, ingest);
        for (var i = 0; i < 450; i++) {
          record(async, core, 'event', {'name': 'e', 'pad': 'x' * 2000});
        }
        async.elapse(const Duration(hours: 1));

        expect(core.queuedItems, isEmpty);
        expect(stored, hasLength(450));
        expect(stored.values.every((copies) => copies <= 2), isTrue);
        expect(
          ingest.batches.map((batch) => (batch['items']! as List).length),
          [50, 400, 200, 200],
        );
        finish(async, core);
      });
    });

    test('one item that times out alone is kept and backs off', () {
      fakeAsync((async) {
        final slowCalls = <int>[];
        final accepted = <Object?>[];
        final ingest = FakeIngest()
          ..answer = (batch) {
            final items = batch['items']! as List;
            if (items.any((item) => (item as Map)['id'] == 'slow')) {
              if (items.length == 1) slowCalls.add(async.elapsed.inSeconds);
              return Completer<Object?>().future;
            }
            accepted.addAll(items.map((item) => (item as Map)['id']));
            return FakeIngest.accept(batch);
          };
        final core = startedCore(async, ingest);
        record(async, core, 'event', {'id': 'e0'});
        record(async, core, 'crash', {'id': 'slow'});
        unawaited(core.flush());
        async.elapse(const Duration(minutes: 2));

        expect(accepted, ['e0']);
        expect(queuedIds(core), ['slow']);
        // 10 s for each timeout, then 5, 10, 20 s of backoff.
        expect(slowCalls, [10, 25, 45, 75]);
        expect(printed, isNot(contains(contains('dropped'))));
        finish(async, core);
      });
    });

    test('with every call timing out, the items are kept and backed off', () {
      fakeAsync((async) {
        final fullCalls = <int>[];
        final ingest = FakeIngest()
          ..answer = (batch) {
            if ((batch['items']! as List).length == 4) {
              fullCalls.add(async.elapsed.inSeconds);
            }
            return Completer<Object?>().future;
          };
        final core = startedCore(async, ingest);
        for (var i = 0; i < 4; i++) {
          record(async, core, 'event', {'id': 'e$i'});
        }
        unawaited(core.flush());
        async.elapse(const Duration(hours: 1));

        expect(queuedIds(core), ['e0', 'e1', 'e2', 'e3']);
        // Each round: calls of 4, 2 and 1 item time out (30 s), then the
        // backoff: 5 s doubling to 10 minutes.
        expect(
          [
            for (var i = 1; i < fullCalls.length; i++)
              fullCalls[i] - fullCalls[i - 1],
          ].take(9),
          [35, 40, 50, 70, 110, 190, 350, 630, 630],
        );
        finish(async, core);
      });
    });

    test('retry_after_s keeps the items and waits that long', () {
      fakeAsync((async) {
        final times = <Duration>[];
        var limited = true;
        final ingest = FakeIngest()
          ..answer = (batch) {
            times.add(async.elapsed);
            if (!limited) return FakeIngest.accept(batch);
            limited = false;
            return {
              'accepted': 0,
              'duplicates': 0,
              'rejected': <Object?>[],
              'retry_after_s': 42,
            };
          };
        final core = startedCore(async, ingest);
        record(async, core, 'event');
        unawaited(core.flush());
        async.elapse(const Duration(seconds: 41));
        expect(times, hasLength(1));
        expect(core.queuedItems, hasLength(1));

        async.elapse(const Duration(seconds: 1));
        expect(times.map((time) => time.inSeconds), [0, 42]);
        expect(core.queuedItems, isEmpty);
        finish(async, core);
      });
    });

    test('retry_after_s of 0 still waits a second', () {
      fakeAsync((async) {
        var calls = 0;
        final ingest = FakeIngest()
          ..answer = (batch) =>
              ++calls == 1 ? {'retry_after_s': 0} : FakeIngest.accept(batch);
        final core = startedCore(async, ingest);
        record(async, core, 'event');
        unawaited(core.flush());
        async.elapse(const Duration(milliseconds: 999));
        expect(calls, 1);
        async.elapse(const Duration(milliseconds: 1));
        expect(calls, 2);
        finish(async, core);
      });
    });

    test('rejected items are printed and not sent again', () {
      fakeAsync((async) {
        final ingest = FakeIngest()
          ..answer = (batch) => {
            'accepted': 0,
            'duplicates': 0,
            'rejected': [
              {'index': 0, 'reason': 'event name'},
            ],
            'retry_after_s': null,
          };
        final core = startedCore(async, ingest);
        record(async, core, 'event', {'name': '1bad'});
        settle(async, core.flush());

        expect(core.queuedItems, isEmpty);
        expect(printed, contains(contains('ingest rejected')));
        finish(async, core);
      });
    });
  });

  group('consent', () {
    test('off by option: analytics and performance are not recorded', () {
      fakeAsync((async) {
        final core = startedCore(
          async,
          FakeIngest(),
          options: const CrashlyticsOptions(
            analyticsCollectionEnabled: false,
            performanceCollectionEnabled: false,
          ),
        );

        for (final type in ['event', 'user_property', 'session', 'trace']) {
          expect(settle(async, core.record(type, const {})), isNull);
        }
        expect(core.isEnabled(CollectionKind.analytics), isFalse);
        expect(core.isEnabled(CollectionKind.performance), isFalse);
        expect(core.isEnabled(CollectionKind.crash), isTrue);
        record(async, core, 'crash');
        expect(core.queuedItems, hasLength(1));
        finish(async, core);
      });
    });

    test('turning analytics off drops its queued items and is kept', () {
      fakeAsync((async) {
        final log = <String>[];
        final core = startedCore(
          async,
          FakeIngest(),
          modules: [LogModule('m', log)],
        );
        for (final type in [
          'event',
          'user_property',
          'session',
          'crash',
          'trace',
        ]) {
          record(async, core, type, {'id': type});
        }
        log.clear();

        settle(async, core.setEnabled(CollectionKind.analytics, false));
        settle(async, core.setEnabled(CollectionKind.analytics, false));

        expect(queuedIds(core), ['crash', 'trace']);
        expect(storedIds(core.prefs), ['crash', 'trace']);
        expect(log, ['m analytics false']);
        finish(async, core);

        final restarted = startedCore(async, FakeIngest());
        expect(restarted.isEnabled(CollectionKind.analytics), isFalse);
        expect(settle(async, restarted.record('event', const {})), isNull);
        settle(async, restarted.setEnabled(CollectionKind.analytics, true));
        expect(settle(async, restarted.record('event', const {})), isNotNull);
        finish(async, restarted);
      });
    });

    test('turning performance off drops queued traces', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());
        record(async, core, 'trace', {'id': 't'});
        record(async, core, 'event', {'id': 'e'});

        settle(async, core.setEnabled(CollectionKind.performance, false));

        expect(queuedIds(core), ['e']);
        finish(async, core);
      });
    });

    test('the stored choice wins over the option', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({
          'supabase_crashlytics.consent.performance': true,
        });
        final core = startedCore(
          async,
          FakeIngest(),
          options: const CrashlyticsOptions(
            performanceCollectionEnabled: false,
          ),
        );

        expect(core.isEnabled(CollectionKind.performance), isTrue);
        finish(async, core);
      });
    });

    test('crashes are kept unsent while crash collection is off', () {
      fakeAsync((async) {
        final ingest = FakeIngest();
        final core = startedCore(
          async,
          ingest,
          options: const CrashlyticsOptions(crashCollectionEnabled: false),
        );
        record(async, core, 'crash', {'id': 'c1'});
        async.elapse(const Duration(minutes: 5));
        expect(ingest.batches, isEmpty);

        record(async, core, 'event', {'id': 'e1'});
        settle(async, core.flush());
        expect(ingest.items.map((item) => item['id']), ['e1']);
        expect(queuedIds(core), ['c1']);

        settle(async, core.sendHeldCrashes());
        expect(ingest.items.map((item) => item['id']), ['e1', 'c1']);

        record(async, core, 'crash', {'id': 'c2'});
        settle(async, core.flush());
        expect(queuedIds(core), ['c2']);

        settle(async, core.setEnabled(CollectionKind.crash, true));
        async.elapse(const Duration(seconds: 30));
        expect(ingest.items.last['id'], 'c2');
        expect(core.queuedItems, isEmpty);
        finish(async, core);
      });
    });

    test('removeQueued removes what the test matches', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());
        record(async, core, 'crash', {'id': 'c'});
        record(async, core, 'event', {'id': 'e'});

        expect(
          settle(async, core.removeQueued((item) => item['type'] == 'crash')),
          1,
        );
        expect(settle(async, core.removeQueued((item) => false)), 0);
        expect(storedIds(core.prefs), ['e']);
        finish(async, core);
      });
    });
  });

  group('session', () {
    test('a new one after 30 minutes in the background, not before', () {
      fakeAsync((async) {
        final log = <String>[];
        final core = startedCore(
          async,
          FakeIngest(),
          modules: [LogModule('m', log)],
        );
        final first = core.session;

        lifecycle(toBackground);
        async.elapse(const Duration(minutes: 29, seconds: 59));
        lifecycle(toForeground);
        async.flushMicrotasks();
        expect(core.session, same(first));

        lifecycle(toBackground);
        async.elapse(const Duration(minutes: 30));
        log.clear();
        lifecycle(toForeground);
        async.flushMicrotasks();

        final second = core.session;
        expect(second.id, isNot(first.id));
        expect(second.startedAt, epoch.add(async.elapsed));
        expect(log, [
          'm hidden',
          'm inactive',
          'm session ${second.id}',
          'm resumed',
        ]);
        expect(
          jsonDecode(core.prefs.getString('supabase_crashlytics.session')!),
          containsPair('id', second.id),
        );
        expect(record(async, core, 'event')['session_id'], second.id);
        finish(async, core);
      });
    });

    test('the time in the background counts from hidden', () {
      fakeAsync((async) {
        final core = startedCore(
          async,
          FakeIngest(),
          options: const CrashlyticsOptions(
            sessionTimeout: Duration(minutes: 1),
          ),
        );
        final first = core.session;
        lifecycle([AppLifecycleState.inactive]);
        async.elapse(const Duration(minutes: 5));
        lifecycle([AppLifecycleState.resumed]);
        expect(core.session, same(first));

        lifecycle([AppLifecycleState.inactive, AppLifecycleState.hidden]);
        async.elapse(const Duration(seconds: 30));
        lifecycle([AppLifecycleState.paused]);
        async.elapse(const Duration(seconds: 30));
        lifecycle(toForeground);
        expect(core.session.id, isNot(first.id));
        finish(async, core);
      });
    });

    test('stores when it was last seen on going to the background', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());
        async.elapse(const Duration(minutes: 2));
        lifecycle(toBackground);
        async.flushMicrotasks();

        expect(
          jsonDecode(core.prefs.getString('supabase_crashlytics.session')!),
          {'id': core.session.id, 'last_seen': '2026-12-11T12:02:00.000Z'},
        );
        finish(async, core);
      });
    });
  });

  group('state', () {
    test('the user id is stamped, kept and limited to 256 characters', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());
        settle(async, core.setUserId('u' * 256));
        expect(core.userId, 'u' * 256);
        expect(
          () => settle(async, core.setUserId('u' * 257)),
          throwsArgumentError,
        );
        expect(core.userId, 'u' * 256);
        finish(async, core);

        final restarted = startedCore(async, FakeIngest());
        expect(restarted.userId, 'u' * 256);
        settle(async, restarted.setUserId(null));
        expect(record(async, restarted, 'event')['user_id'], isNull);
        expect(
          restarted.prefs.containsKey('supabase_crashlytics.user_id'),
          isFalse,
        );
        finish(async, restarted);
      });
    });

    test('custom keys and the last 64 logs are in the metadata', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());
        core.setCustomKey('screen', 'cart');
        core.setCustomKey('screen', 'pay');
        core.setCustomKey('paid', true);
        for (var i = 0; i < 70; i++) {
          core.addLog('line $i');
        }

        expect(core.customKeys, {'screen': 'pay', 'paid': true});
        expect(() => core.customKeys['x'] = 1, throwsUnsupportedError);
        expect(core.logs, hasLength(64));
        expect(core.logs.first['message'], 'line 6');
        expect(core.logs.last, {
          'at': '2026-12-11T12:00:00.000Z',
          'message': 'line 69',
        });
        expect(core.metadata, {
          'install_id': core.installId,
          'session_id': core.session.id,
          'user_id': null,
          'keys': {'screen': 'pay', 'paid': true},
          'logs': core.logs,
          'app': testApp.toJson(),
        });
        finish(async, core);
      });
    });

    test('resetInstallId starts a new session', () {
      fakeAsync((async) {
        final log = <String>[];
        final core = startedCore(
          async,
          FakeIngest(),
          modules: [LogModule('m', log)],
        );
        final before = core.session;
        log.clear();

        settle(async, core.resetInstallId());

        expect(core.session.id, isNot(before.id));
        expect(log, ['m session ${core.session.id}']);
        expect(
          jsonDecode(core.prefs.getString('supabase_crashlytics.session')!),
          containsPair('id', core.session.id),
        );
        expect(record(async, core, 'event')['session_id'], core.session.id);
        expect(core.metadata['session_id'], core.session.id);
        finish(async, core);
      });
    });

    test('resetInstallId makes a new one for what is sent next', () {
      fakeAsync((async) {
        final ingest = FakeIngest();
        final core = startedCore(async, ingest);
        final old = core.installId;
        record(async, core, 'crash');

        settle(async, core.resetInstallId());
        settle(async, core.flush());

        expect(core.installId, isNot(old));
        expect(
          core.prefs.getString('supabase_crashlytics.install_id'),
          core.installId,
        );
        expect(ingest.batches.single['install_id'], core.installId);
        expect(core.metadata['install_id'], core.installId);
        finish(async, core);
      });
    });

    test('routeChanges emits each change of the current route once', () {
      fakeAsync((async) {
        final core = startedCore(async, FakeIngest());
        final routes = <String?>[];
        var closed = false;
        core.routeChanges.listen(routes.add, onDone: () => closed = true);

        expect(core.currentRoute, isNull);
        core
          ..setCurrentRoute(null)
          ..setCurrentRoute('/cart')
          ..setCurrentRoute('/cart')
          ..setCurrentRoute('/pay')
          ..setCurrentRoute(null)
          ..setCurrentRoute(null);
        async.flushMicrotasks();

        expect(routes, ['/cart', '/pay', null]);
        expect(core.currentRoute, isNull);
        finish(async, core);
        expect(closed, isTrue);
        core.setCurrentRoute('/after');
        expect(core.currentRoute, '/after');
      });
    });
  });

  group('dispose', () {
    test('leaves no timer running', () {
      fakeAsync((async) {
        const channel = MethodChannel('supabase_crashlytics');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async => null);
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final ingest = FakeIngest()
          ..answer = (batch) => throw http.ClientException('offline');
        final core = startedCore(
          async,
          ingest,
          native: NativeBridge(supported: true),
        );
        record(async, core, 'event');
        unawaited(core.flush());
        async.flushMicrotasks();
        record(async, core, 'crash');
        core.setCustomKey('screen', 'cart');
        expect(async.pendingTimers, isNotEmpty);

        finish(async, core);
        settle(async, core.dispose());
        expect(settle(async, core.record('event', const {})), isNull);
        settle(async, core.flush());
        async.elapse(const Duration(hours: 1));
        expect(ingest.batches, hasLength(1));
      });
    });

    test('waits for the call in progress', () {
      fakeAsync((async) {
        final held = Completer<Object?>();
        final ingest = FakeIngest()..answer = (batch) => held.future;
        final core = startedCore(async, ingest);
        record(async, core, 'event');
        unawaited(core.flush());
        async.flushMicrotasks();

        var disposed = false;
        core.dispose().then((_) => disposed = true);
        async.flushMicrotasks();
        expect(disposed, isFalse);

        held.complete(FakeIngest.accept(ingest.batches.single));
        async.flushMicrotasks();
        expect(disposed, isTrue);
        expect(storedIds(core.prefs), isEmpty);
        expect(async.pendingTimers, isEmpty);
      });
    });
  });

  test('supabaseIngest calls crashlytics_ingest with the batch', () async {
    final requests = <http.Request>[];
    final client = SupabaseClient(
      'https://project.supabase.co',
      'anon-key',
      httpClient: MockClient((request) async {
        requests.add(request);
        return http.Response(
          '{"accepted": 1}',
          200,
          headers: {'content-type': 'application/json'},
          request: request,
        );
      }),
    );
    addTearDown(client.dispose);

    final answer = await supabaseIngest(client)({'v': 1});

    expect(answer, {'accepted': 1});
    expect(requests.single.url.path, CrashlyticsCore.ingestPath);
    expect(jsonDecode(requests.single.body), {
      'p_batch': {'v': 1},
    });
  });

  test('CollectionKind knows every item type', () {
    expect(CollectionKind.ofType.keys, {
      'session',
      'event',
      'user_property',
      'crash',
      'trace',
    });
    expect(() => CollectionKind.of('log'), throwsArgumentError);
  });
}
