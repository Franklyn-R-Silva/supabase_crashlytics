import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_crashlytics/src/core/core.dart';
import 'package:supabase_crashlytics/src/core/ids.dart';
import 'package:supabase_crashlytics/src/core/native_bridge.dart';
import 'package:supabase_crashlytics/src/core/options.dart';
import 'package:supabase_crashlytics/src/crash/crash_module.dart';
import 'package:supabase_crashlytics/src/crash/fingerprint.dart';
import 'package:supabase_crashlytics/src/crash/stack_trace_parser.dart';

import '../support/harness.dart';

String fixture(String name) =>
    File('test/fixtures/crash/$name').readAsStringSync();

// The app called initialize from package:shop.
final shopCaller = StackTrace.fromString(
  '#0      main (package:shop/main.dart:12:3)',
);

final cartStack = StackTrace.fromString(fixture('vm_sync_v1.txt'));

const crashedKey = 'supabase_crashlytics.crashed_last_run';

class Throwing {
  @override
  String toString() => throw StateError('toString failed');
}

class Reentrant {
  Reentrant(this.module);

  final CrashModule module;

  @override
  String toString() {
    unawaited(module.recordError(StateError('nested'), StackTrace.empty));
    return 'Reentrant';
  }
}

// Two call sites of the app that record without a stack.
Future<void> loadCart(CrashModule module) =>
    module.recordError(StateError('cart'), null);

Future<void> payOrder(CrashModule module) =>
    module.recordError(StateError('pay'), null);

Future<void> reportWithoutStack(CrashModule module) =>
    module.recordFlutterError(FlutterErrorDetails(exception: StateError('x')));

// The non-symbolic trace StackTrace.current gives in an obfuscated build,
// read at the fallback: three frames of the package, then the caller.
final obfuscatedCurrent = StackTrace.fromString(
  '*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***\n'
  'pid: 21934, tid: 21968, name 1.ui\n'
  'os: android arch: arm64 comp: yes sim: no\n'
  "build_id: '7d8a1f3c9b2e44c1a06f5e3b2d9c8a71'\n"
  'isolate_dso_base: 7b5b8c3000, vm_dso_base: 7b5b8c3000\n'
  'isolate_instructions: 7b5b9a1f80, vm_instructions: 7b5b98c000\n'
  '    #00 abs 0000007b5bb01000 virt 000000000023e000 _kDartSnapshotText+0x1\n'
  '    #01 abs 0000007b5bb01100 virt 000000000023e100 _kDartSnapshotText+0x2\n'
  '    #02 abs 0000007b5bb01200 virt 000000000023e200 _kDartSnapshotText+0x3\n'
  '    #03 abs 0000007b5bb6ad1c virt 00000000002a7d1c _kDartSnapshotText+0x4\n'
  '    #04 abs 0000007b5bb6ab48 virt 00000000002a7b48 _kDartSnapshotText+0x5\n',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('supabase_crashlytics');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final printed = <String>[];
  late List<Object?> pending;
  late List<List<String>> deleted;
  late List<int> queuedAtDelete;
  final originalDebugPrint = debugPrint;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    printed.clear();
    debugPrint = (message, {wrapWidth}) => printed.add(message ?? '');
    pending = [];
    deleted = [];
    queuedAtDelete = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'pendingReports':
          return pending;
        case 'deleteReports':
          deleted.add(
            ((call.arguments as Map)['ids'] as List).cast<String>().toList(),
          );
          final prefs = await SharedPreferences.getInstance();
          final queue = prefs.getString('supabase_crashlytics.queue') ?? '[]';
          queuedAtDelete.add((jsonDecode(queue) as List).length);
      }
      return null;
    });
  });

  tearDown(() {
    CrashModule.debugCurrentStack = null;
    debugPrint = originalDebugPrint;
    messenger.setMockMethodCallHandler(channel, null);
  });

  // A started core with a crash module whose app package is shop.
  (CrashlyticsCore, CrashModule, FakeIngest) start(
    FakeAsync async, {
    CrashlyticsOptions options = const CrashlyticsOptions(),
    StackTrace? caller,
  }) {
    final ingest = FakeIngest();
    final module = CrashModule(caller: caller ?? shopCaller);
    final core = startedCore(
      async,
      ingest,
      options: options,
      modules: [module],
      native: NativeBridge(supported: true),
    );
    return (core, module, ingest);
  }

  List<Map<String, Object?>> crashes(CrashlyticsCore core) => [
    for (final item in core.queuedItems)
      if (item['type'] == 'crash') item,
  ];

  group('recordError', () {
    test('queues a dart crash with every field of the contract', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        settle(async, core.setUserId('u-42'));
        module.setCustomKey('screen', 'cart');
        module.log('tapped checkout');

        settle(
          async,
          module.recordError(
            StateError('No element'),
            cartStack,
            reason: 'while loading the cart',
            information: ['first', 2],
          ),
        );

        final item = crashes(core).single;
        final fingerprint = computeFingerprint(
          kind: 'dart',
          exceptionType: 'StateError',
          message: 'Bad state: No element',
          frames: parseStackTrace(cartStack).frames,
          inAppPackages: {'shop'},
        );
        expect(item, {
          'type': 'crash',
          'id': isA<String>(),
          'session_id': core.session.id,
          'at': isoTimestamp(epoch),
          'user_id': 'u-42',
          'fatal': false,
          'kind': 'dart',
          'exception_type': 'StateError',
          'message': 'Bad state: No element',
          'reason': 'while loading the cart\nfirst\n2',
          'stack_trace': '$cartStack',
          'frames': [
            for (final frame in markInAppFrames(
              parseStackTrace(cartStack).frames,
              inAppPackages: {'shop'},
            ))
              frame.toJson(),
          ],
          'fingerprint': fingerprint.hash,
          'title': 'cart.dart - Cart.firstItem',
          'subtitle': 'StateError: Bad state: No element',
          'obfuscated': false,
          'build_id': null,
          'keys': {'screen': 'cart'},
          'logs': [
            {'at': isoTimestamp(epoch), 'message': 'tapped checkout'},
          ],
          'app': testApp.toJson(),
        });
        settle(async, core.dispose());
      });
    });

    test('a crash sent after an update keeps the commit of its build', () {
      fakeAsync((async) {
        final (old, module, _) = start(
          async,
          options: const CrashlyticsOptions(sourceRevision: 'aaa'),
        );
        settle(async, module.recordError(StateError('x'), cartStack));
        settle(async, old.dispose());

        final (core, _, ingest) = start(
          async,
          options: const CrashlyticsOptions(sourceRevision: 'bbb'),
        );
        settle(async, core.flush());
        expect((ingest.batches.single['app']! as Map)['revision'], 'bbb');
        final crash = ingest.items.singleWhere((i) => i['type'] == 'crash');
        expect(crash['app'], {...testApp.toJson(), 'revision': 'aaa'});
        settle(async, core.dispose());
      });
    });

    test('information alone becomes the reason', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        settle(async, module.recordError('x', cartStack, information: ['a']));
        settle(async, module.recordError('y', cartStack));

        expect([for (final item in crashes(core)) item['reason']], ['a', null]);
        expect(crashes(core).first['exception_type'], 'String');
        settle(async, core.dispose());
      });
    });

    test('a non-fatal crash waits for the flush interval', () {
      fakeAsync((async) {
        final (core, module, ingest) = start(async);
        settle(async, module.recordError(StateError('x'), cartStack));

        expect(ingest.batches, isEmpty);
        expect(core.prefs.getBool(crashedKey), isNull);
        async.elapse(const Duration(seconds: 30));
        expect(ingest.items.single['type'], 'crash');
        settle(async, core.dispose());
      });
    });

    test('a fatal crash sets crashed_last_run and is sent at once', () {
      fakeAsync((async) {
        final (core, module, ingest) = start(async);
        settle(
          async,
          module.recordError(StateError('x'), cartStack, fatal: true),
        );

        expect(core.prefs.getBool(crashedKey), isTrue);
        expect(ingest.items.single['fatal'], isTrue);
        expect(async.elapsed, Duration.zero);
        settle(async, core.dispose());
      });
    });

    test('frames come from the first 128 KiB of the stack trace, so the '
        'crash fits in one call', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        // 300 unparsable lines of 5000 characters: 1.5 MB of frames whole.
        final huge = StackTrace.fromString('${'x' * 5000}\n' * 300);
        settle(async, module.recordError(StateError('deep'), huge));

        final item = crashes(core).single;
        expect(utf8.encode(item['stack_trace']! as String).length, 131072);
        expect(item['frames'], hasLength(27));
        settle(async, core.dispose());
      });
    });

    test('a crash with U+0000 near its byte limits is sent within them', () {
      fakeAsync((async) {
        final (core, module, ingest) = start(async);
        final over = <String>[];
        // The server's byte limits, measured on what arrives.
        ingest.answer = (batch) {
          for (final item
              in (batch['items']! as List).cast<Map<String, Object?>>()) {
            for (final (field, limit) in [
              ('message', 4096),
              ('reason', 4096),
              ('stack_trace', 131072),
            ]) {
              if (item[field] case final String text
                  when utf8.encode(text).length > limit) {
                over.add(field);
              }
            }
          }
          return FakeIngest.accept(batch);
        };
        final binary = '\u0000\u0001PNG' * 40000;
        settle(
          async,
          module.recordError(
            Exception(binary),
            StackTrace.fromString(
              '#0      f (package:shop/a.dart:1:2)\n$binary',
            ),
            reason: binary,
            fatal: true,
          ),
        );

        expect(ingest.items, hasLength(1));
        expect(over, isEmpty);
        settle(async, core.dispose());
      });
    });

    test('a missing or empty stack is replaced with the current one', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        settle(async, module.recordError(StateError('a'), null));
        settle(async, module.recordError(StateError('b'), StackTrace.empty));

        for (final item in crashes(core)) {
          expect(item['stack_trace'], contains('crash_module_test.dart'));
          expect(item['frames'], isNotEmpty);
        }
        settle(async, core.dispose());
      });
    });

    test('without a stack, errors from two places are two issues, none named '
        'after the package', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        settle(async, loadCart(module));
        settle(async, payOrder(module));

        final [cart, pay] = crashes(core);
        expect(cart['fingerprint'], isNot(pay['fingerprint']));
        for (final crash in [cart, pay]) {
          expect(crash['title'], isNot(startsWith('crash_module.dart')));
          expect(crash['stack_trace'], isNot(contains('CrashModule.')));
        }
        expect(((cart['frames']! as List).first as Map)['symbol'], 'loadCart');
        expect(((pay['frames']! as List).first as Map)['symbol'], 'payOrder');
        settle(async, core.dispose());
      });
    });

    test('without a stack in an obfuscated build, the first frame is the '
        "caller's", () {
      fakeAsync((async) {
        CrashModule.debugCurrentStack = () => obfuscatedCurrent;
        final (core, module, _) = start(async);
        settle(async, module.recordError(StateError('x'), null));

        final item = crashes(core).single;
        final frames = item['frames']! as List;
        expect(frames, hasLength(2));
        expect((frames.first as Map)['offset'], '0x2a7d1c');
        expect(item['title'], 'libapp.so - 0x2a7d1c');
        expect(item['obfuscated'], isTrue);
        expect(item['build_id'], '7d8a1f3c9b2e44c1a06f5e3b2d9c8a71');
        expect(item['stack_trace'], startsWith('*** ***'));
        settle(async, core.dispose());
      });
    });

    test('a Flutter error without a stack gets the stack of its caller', () {
      fakeAsync((async) {
        final present = FlutterError.presentError;
        FlutterError.presentError = (_) {};
        addTearDown(() => FlutterError.presentError = present);
        final (core, module, _) = start(async);
        settle(async, reportWithoutStack(module));

        final item = crashes(core).single;
        expect(
          ((item['frames']! as List).first as Map)['symbol'],
          'reportWithoutStack',
        );
        settle(async, core.dispose());
      });
    });

    test('prints the error when printDetails, by default in debug', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        settle(async, module.recordError(StateError('shown'), cartStack));
        expect(printed.join('\n'), contains('Bad state: shown'));

        printed.clear();
        settle(
          async,
          module.recordError(
            StateError('hidden'),
            cartStack,
            printDetails: false,
          ),
        );
        expect(printed.join('\n'), isNot(contains('hidden')));
        settle(async, core.dispose());
      });
    });

    test('an exception whose toString throws is still recorded', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        settle(async, module.recordError(Throwing(), cartStack));

        expect(crashes(core).single['message'], "Instance of 'Throwing'");
        settle(async, core.dispose());
      });
    });

    test('an error raised while recording is printed, dropped and not '
        'recorded', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        final details = FlutterErrorDetails(
          exception: StateError('x'),
          informationCollector: () => throw StateError('collector failed'),
        );

        expect(
          () => settle(async, module.recordFlutterError(details)),
          returnsNormally,
        );
        expect(printed.join('\n'), contains('recording failed'));
        expect(printed.join('\n'), contains('collector failed'));
        expect(crashes(core), isEmpty);
        settle(async, core.dispose());
      });
    });

    test('an error recorded while recording is not recorded', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        settle(async, module.recordError(Reentrant(module), cartStack));
        async.flushMicrotasks();

        expect(crashes(core).single['message'], 'Reentrant');
        settle(async, core.dispose());
      });
    });
  });

  group('Flutter errors', () {
    final details = FlutterErrorDetails(
      exception: StateError('No element'),
      stack: StackTrace.fromString(fixture('flutter_build_error.txt')),
      library: 'widgets library',
      context: ErrorDescription('building CartPage(dirty)'),
      informationCollector: () => [
        DiagnosticsNode.message('The relevant widget was CartPage'),
      ],
    );

    test('recordFlutterError presents and records a flutter crash', () {
      fakeAsync((async) {
        final presented = <FlutterErrorDetails>[];
        final present = FlutterError.presentError;
        FlutterError.presentError = presented.add;
        addTearDown(() => FlutterError.presentError = present);
        final (core, module, ingest) = start(async);

        settle(async, module.recordFlutterError(details));

        expect(presented, [details]);
        final item = crashes(core).single;
        expect(item['kind'], 'flutter');
        expect(item['fatal'], isFalse);
        expect(item['exception_type'], 'StateError');
        expect(item['message'], 'Bad state: No element');
        expect(
          item['reason'],
          'building CartPage(dirty)\nThe relevant widget was CartPage',
        );
        expect(item['title'], 'cart_page.dart - CartPage.build');
        expect(ingest.batches, isEmpty);

        settle(async, module.recordFlutterError(details, fatal: true));
        expect(ingest.items.last['fatal'], isTrue);
        expect(core.prefs.getBool(crashedKey), isTrue);
        settle(async, core.dispose());
      });
    });

    test('FlutterError.onError records a non-fatal crash and calls the '
        'previous handler', () {
      fakeAsync((async) {
        final previous = <FlutterErrorDetails>[];
        final original = FlutterError.onError;
        FlutterError.onError = previous.add;
        addTearDown(() => FlutterError.onError = original);
        final (core, _, _) = start(async);

        FlutterError.reportError(details);
        async.flushMicrotasks();

        expect(previous, [details]);
        final item = crashes(core).single;
        expect(item['kind'], 'flutter');
        expect(item['fatal'], isFalse);

        settle(async, core.dispose());
        expect(FlutterError.onError, isNot(same(previous.add)));
        FlutterError.reportError(details);
        expect(previous, hasLength(2), reason: 'restored at dispose');
      });
    });

    test('an error reported while recording a Flutter error is not '
        'recorded', () {
      fakeAsync((async) {
        final previous = <FlutterErrorDetails>[];
        final original = FlutterError.onError;
        FlutterError.onError = previous.add;
        addTearDown(() => FlutterError.onError = original);
        final (core, _, _) = start(async);
        final looping = FlutterErrorDetails(
          exception: StateError('outer'),
          stack: cartStack,
          informationCollector: () {
            FlutterError.reportError(
              FlutterErrorDetails(exception: StateError('inner')),
            );
            return const [];
          },
        );

        FlutterError.reportError(looping);
        async.flushMicrotasks();

        expect(crashes(core).single['message'], 'Bad state: outer');
        expect(previous, hasLength(2), reason: 'both still presented');
        settle(async, core.dispose());
      });
    });
  });

  group('uncaught errors', () {
    test('PlatformDispatcher.onError records a fatal crash, calls the '
        'previous handler and handles the error', () {
      fakeAsync((async) {
        final dispatcher = PlatformDispatcher.instance;
        final seen = <Object>[];
        bool previous(Object error, StackTrace stack) {
          seen.add(error);
          return false;
        }

        dispatcher.onError = previous;
        addTearDown(() => dispatcher.onError = null);
        final (core, _, ingest) = start(async);

        final handled = dispatcher.onError!(StateError('boom'), cartStack);
        async.flushMicrotasks();

        expect(handled, isTrue);
        expect(seen, hasLength(1));
        expect(ingest.items.single['fatal'], isTrue);
        expect(ingest.items.single['kind'], 'dart');

        settle(async, core.dispose());
        expect(dispatcher.onError, previous);
      });
    });

    test('an error that arrives without a stack has no frames', () {
      fakeAsync((async) {
        final (core, module, ingest) = start(async);
        module.onIsolateError(['Bad state: no trace', '']);
        CrashModule.onZoneError(StateError('zone'), StackTrace.empty);
        PlatformDispatcher.instance.onError!(
          StateError('platform'),
          StackTrace.empty,
        );
        async.flushMicrotasks();

        expect(ingest.items, hasLength(3));
        for (final item in ingest.items) {
          expect(item['frames'], isEmpty);
          expect(item['stack_trace'], isNull);
          expect(item['title'], item['exception_type']);
        }
        expect(ingest.items.first['title'], 'IsolateError');
        settle(async, core.dispose());
      });
    });

    test('a Flutter error reported without a stack gets the stack of the '
        'code that reported it', () {
      fakeAsync((async) {
        final original = FlutterError.onError;
        FlutterError.onError = (_) {};
        addTearDown(() => FlutterError.onError = original);
        final (core, _, _) = start(async);

        FlutterError.reportError(
          FlutterErrorDetails(exception: StateError('x')),
        );
        async.flushMicrotasks();

        final frames = crashes(core).single['frames']! as List;
        expect((frames.first as Map)['symbol'], 'FlutterError.reportError');
        settle(async, core.dispose());
      });
    });

    test('an isolate error is a fatal crash', () {
      fakeAsync((async) {
        final (core, module, ingest) = start(async);
        module.onIsolateError([
          'Bad state: from the isolate',
          '#0      Cart.firstItem (package:shop/cart.dart:4:31)',
        ]);
        module.onIsolateError('not a pair');
        async.flushMicrotasks();

        final item = ingest.items.single;
        expect(item['exception_type'], 'IsolateError');
        expect(item['message'], 'Bad state: from the isolate');
        expect(item['fatal'], isTrue);
        expect(item['title'], 'cart.dart - Cart.firstItem');
        settle(async, core.dispose());
      });
    });

    test('without catchErrors no handler is installed', () {
      fakeAsync((async) {
        final onError = FlutterError.onError;
        final (core, _, _) = start(
          async,
          options: const CrashlyticsOptions(catchErrors: false),
        );

        expect(FlutterError.onError, same(onError));
        expect(PlatformDispatcher.instance.onError, isNull);
        settle(async, core.dispose());
      });
    });

    test('zone errors before attach are printed, the first 16 kept and '
        'recorded as fatal; later ones are recorded at once', () {
      fakeAsync((async) {
        for (var i = 0; i < 17; i++) {
          CrashModule.onZoneError(StateError('early $i'), cartStack);
        }
        expect(printed.where((line) => line.contains('early')), hasLength(17));

        final (core, _, ingest) = start(async);
        expect(
          [for (final item in ingest.items) item['message']],
          [for (var i = 0; i < 16; i++) 'Bad state: early $i'],
        );
        expect(ingest.items.every((item) => item['fatal'] == true), isTrue);

        CrashModule.onZoneError(StateError('late'), cartStack);
        async.flushMicrotasks();
        expect(ingest.items.last['message'], 'Bad state: late');
        settle(async, core.dispose());

        // Nothing is left for the next module.
        final (next, _, nextIngest) = start(async);
        expect(nextIngest.items, isEmpty);
        expect(crashes(next), isEmpty);
        settle(async, next.dispose());
      });
    });
  });

  group('native reports at launch', () {
    test('are queued, then deleted, corrupt ones too', () {
      fakeAsync((async) {
        pending = [
          for (final name in [
            'native_jvm.json',
            'native_nsexception.json',
            'native_signal.json',
            'native_anr.json',
            'native_anr_no_metadata.json',
          ])
            {
              'id': (jsonDecode(fixture(name)) as Map)['id'],
              'json': fixture(name),
            },
          {'id': 'f00dfeed-0000-4000-8000-000000000001', 'json': '{"v": 1'},
          {'id': 'f00dfeed-0000-4000-8000-000000000002', 'json': '{"v": 2}'},
        ];
        final (core, module, ingest) = start(async);

        expect(
          [for (final item in ingest.items) item['kind']],
          ['jvm', 'nsexception', 'signal', 'anr', 'anr'],
        );
        expect(deleted, [
          [for (final report in pending) (report! as Map)['id'] as String],
        ]);
        expect(queuedAtDelete, [5], reason: 'deleted after being stored');
        expect(printed.join('\n'), contains('not JSON'));
        expect(module.crashedLastRun, isTrue);
        // Without metadata, the reader's package (com.example.app here)
        // marks the frames, so the com.example.shop classes are not in-app.
        final anr = ingest.items.last;
        expect(anr['app'], isNull);
        expect(anr['session_id'], isNull);
        expect(((anr['frames']! as List)[2] as Map)['in_app'], isFalse);
        settle(async, core.dispose());
      });
    });

    test('one too large for an ingest call is dropped and deleted', () {
      fakeAsync((async) {
        final signal = jsonDecode(fixture('native_signal.json')) as Map;
        pending = [
          {
            'id': signal['id'],
            'json': jsonEncode({
              ...signal,
              'frames': [
                for (var i = 0; i < 256; i++)
                  {'module': 'libc.so', 'offset': '0x$i', 'symbol': 's' * 4000},
              ],
            }),
          },
        ];
        final (core, _, ingest) = start(async);

        expect(ingest.items, isEmpty);
        expect(deleted, [
          [signal['id']],
        ]);
        expect(printed.join('\n'), contains('does not fit'));
        settle(async, core.dispose());
      });
    });

    test('none: nothing is deleted', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        expect(deleted, isEmpty);
        expect(module.crashedLastRun, isFalse);
        settle(async, core.dispose());
      });
    });
  });

  group('didCrashOnPreviousExecution', () {
    test('is crashed_last_run of the previous run, cleared for the next', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({crashedKey: true});
        final (core, module, _) = start(async);

        expect(module.crashedLastRun, isTrue);
        expect(core.prefs.getBool(crashedKey), isNull);
        settle(async, core.dispose());

        final (next, nextModule, _) = start(async);
        expect(nextModule.crashedLastRun, isFalse);
        settle(async, next.dispose());
      });
    });
  });

  group('state for crashes', () {
    test('log keeps lines of at most 1024 characters', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        module.log('x' * 2000);
        expect(core.logs.single['message'], 'x' * 1024);
        settle(async, core.dispose());
      });
    });

    test('setCustomKey checks the key and value, and keeps 64 keys', () {
      fakeAsync((async) {
        final (core, module, _) = start(async);
        expect(
          () => module.setCustomKey('k' * 65, 1),
          throwsA(isA<ArgumentError>()),
        );
        expect(
          () => module.setCustomKey('list', const [1]),
          throwsA(isA<ArgumentError>()),
        );
        module
          ..setCustomKey('text', 'v' * 2000)
          ..setCustomKey('huge', double.infinity)
          ..setCustomKey('tiny', 1e-320);
        expect(core.customKeys, {
          'text': 'v' * 1024,
          'huge': 'Infinity',
          'tiny': '1e-320',
        });

        for (var i = 0; i < 70; i++) {
          module.setCustomKey('k$i', i);
        }
        expect(core.customKeys, hasLength(64));
        expect(core.customKeys.containsKey('k60'), isTrue);
        expect(core.customKeys.containsKey('k61'), isFalse);
        module.setCustomKey('text', 'replaced');
        expect(core.customKeys['text'], 'replaced');
        settle(async, core.dispose());
      });
    });
  });

  group('consent', () {
    test('crashes are kept while collection is off, then sent or deleted', () {
      fakeAsync((async) {
        final (core, module, ingest) = start(
          async,
          options: const CrashlyticsOptions(crashCollectionEnabled: false),
        );
        expect(module.collectionEnabled, isFalse);
        expect(module.hasUnsentReports, isFalse);

        settle(async, module.recordError(StateError('a'), cartStack));
        async.elapse(const Duration(minutes: 1));
        expect(ingest.batches, isEmpty);
        expect(module.hasUnsentReports, isTrue);

        settle(async, module.sendUnsentReports());
        expect(ingest.items, hasLength(1));
        expect(module.hasUnsentReports, isFalse);

        settle(async, module.recordError(StateError('b'), cartStack));
        settle(async, module.deleteUnsentReports());
        expect(module.hasUnsentReports, isFalse);

        settle(async, module.setCollectionEnabled(true));
        expect(module.collectionEnabled, isTrue);
        settle(async, core.dispose());
      });
    });
  });

  group('in-app packages', () {
    test('default to the root package of the caller of initialize', () {
      fakeAsync((async) {
        final (core, module, _) = start(
          async,
          caller: StackTrace.fromString(
            '#0      CrashModule.new (package:supabase_crashlytics/a.dart:1)\n'
            '#1      SupabaseCrashlytics.initialize '
            '(package:supabase_crashlytics/b.dart:2)\n'
            '#2      main (package:shop/main.dart:12:3)\n',
          ),
        );
        expect(module.inAppPackages, {'shop'});
        settle(async, core.dispose());
      });
    });

    test('are the option when given', () {
      fakeAsync((async) {
        final (core, module, _) = start(
          async,
          options: const CrashlyticsOptions(inAppPackages: ['a', 'b']),
        );
        expect(module.inAppPackages, {'a', 'b'});
        settle(async, core.dispose());
      });
    });

    test('are empty when the caller has no package', () {
      fakeAsync((async) {
        final (core, module, _) = start(
          async,
          caller: StackTrace.fromString('#0      main (file:///main.dart:1)'),
        );
        expect(module.inAppPackages, isEmpty);
        settle(async, core.dispose());
      });
    });
  });
}
