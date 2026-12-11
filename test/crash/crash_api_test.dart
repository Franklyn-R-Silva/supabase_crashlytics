import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_crashlytics/src/core/core.dart';
import 'package:supabase_crashlytics/src/crash/crash_module.dart';
import 'package:supabase_crashlytics/src/crash/fingerprint.dart';
import 'package:supabase_crashlytics/src/crash/stack_trace_parser.dart';
import 'package:supabase_crashlytics/supabase_crashlytics.dart';
import 'package:supabase_crashlytics/testing.dart';

final cartStack = StackTrace.fromString(
  '#0      Cart.firstItem (package:shop/cart.dart:4:31)\n'
  '#1      CartPage.build (package:shop/cart.dart:12:36)\n',
);

// App code that records without a stack.
Future<void> checkout(SupabaseCrashlytics crashlytics) =>
    crashlytics.recordError(StateError('checkout'), null);

Future<void> renderCart(SupabaseCrashlytics crashlytics) => crashlytics
    .recordFlutterError(FlutterErrorDetails(exception: StateError('render')));

Future<void> renderCartFatal(SupabaseCrashlytics crashlytics) =>
    crashlytics.recordFlutterFatalError(
      FlutterErrorDetails(exception: StateError('render')),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeCrashlyticsBackend backend;
  final printed = <String>[];
  final originalDebugPrint = debugPrint;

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
    printed.clear();
    debugPrint = (message, {wrapWidth}) => printed.add(message ?? '');
  });

  tearDown(() async {
    await SupabaseCrashlytics.dispose();
    await backend.dispose();
    debugPrint = originalDebugPrint;
  });

  Future<SupabaseCrashlytics> initialize({
    CrashlyticsOptions options = const CrashlyticsOptions(
      inAppPackages: ['shop'],
    ),
  }) async {
    await SupabaseCrashlytics.initialize(backend.client, options: options);
    return SupabaseCrashlytics.instance;
  }

  test('recordError and recordFlutterError reach the server', () async {
    final crashlytics = await initialize();
    await crashlytics.setUserIdentifier('u-42');
    await crashlytics.setCustomKey('screen', 'cart');
    await crashlytics.log('tapped checkout');

    await crashlytics.recordError(
      StateError('No element'),
      cartStack,
      reason: 'while loading the cart',
      information: ['cart id 7'],
    );
    final details = FlutterErrorDetails(
      exception: ArgumentError('bad'),
      stack: cartStack,
    );
    final presented = <FlutterErrorDetails>[];
    final present = FlutterError.presentError;
    FlutterError.presentError = presented.add;
    addTearDown(() => FlutterError.presentError = present);
    await crashlytics.recordFlutterError(details);
    await crashlytics.recordFlutterFatalError(details);
    await backend.flush();

    final crashes = backend.itemsOfType('crash');
    expect(
      [for (final crash in crashes) crash['kind']],
      ['dart', 'flutter', 'flutter'],
    );
    expect([for (final crash in crashes) crash['fatal']], [false, false, true]);
    expect(crashes.first, containsPair('user_id', 'u-42'));
    expect(crashes.first, containsPair('keys', {'screen': 'cart'}));
    expect(crashes.first['reason'], 'while loading the cart\ncart id 7');
    expect(crashes.first['title'], 'cart.dart - Cart.firstItem');
    expect(
      (crashes.first['logs']! as List).single,
      containsPair('message', 'tapped checkout'),
    );
    expect(presented, hasLength(2));
  });

  test('without a stack, the first frame is the code that called the '
      'package', () async {
    final crashlytics = await initialize();
    final present = FlutterError.presentError;
    FlutterError.presentError = (_) {};
    addTearDown(() => FlutterError.presentError = present);
    await checkout(crashlytics);
    await renderCart(crashlytics);
    await renderCartFatal(crashlytics);
    await backend.flush();

    final crashes = backend.itemsOfType('crash');
    expect(
      [
        for (final crash in crashes)
          ((crash['frames']! as List).first as Map)['symbol'],
      ],
      ['checkout', 'renderCart', 'renderCartFatal'],
    );
    for (final crash in crashes) {
      expect(
        crash['stack_trace'],
        isNot(contains('package:supabase_crashlytics/')),
      );
    }
  });

  test('setUserIdentifier and setCustomKey check their arguments', () async {
    final crashlytics = await initialize();
    await expectLater(
      crashlytics.setUserIdentifier('u' * 257),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      crashlytics.setCustomKey('key', Object()),
      throwsA(isA<ArgumentError>()),
    );
    await crashlytics.setUserIdentifier('u' * 256);
    expect(CrashlyticsCore.instance.userId, 'u' * 256);
  });

  test('collection off keeps crashes until they are sent or deleted', () async {
    final crashlytics = await initialize(
      options: const CrashlyticsOptions(crashCollectionEnabled: false),
    );
    expect(crashlytics.isCrashlyticsCollectionEnabled, isFalse);
    expect(await crashlytics.checkForUnsentReports(), isFalse);

    await crashlytics.recordError(StateError('a'), cartStack);
    await backend.flush();
    expect(backend.itemsOfType('crash'), isEmpty);
    expect(await crashlytics.checkForUnsentReports(), isTrue);

    await crashlytics.sendUnsentReports();
    expect(backend.itemsOfType('crash'), hasLength(1));

    await crashlytics.recordError(StateError('b'), cartStack);
    await crashlytics.deleteUnsentReports();
    expect(await crashlytics.checkForUnsentReports(), isFalse);

    await crashlytics.setCrashlyticsCollectionEnabled(true);
    expect(crashlytics.isCrashlyticsCollectionEnabled, isTrue);
  });

  test('didCrashOnPreviousExecution follows the fatal crash of the previous '
      'run', () async {
    var crashlytics = await initialize();
    expect(await crashlytics.didCrashOnPreviousExecution(), isFalse);
    await crashlytics.recordError(StateError('x'), cartStack, fatal: true);
    expect(await crashlytics.didCrashOnPreviousExecution(), isFalse);

    await SupabaseCrashlytics.dispose();
    crashlytics = await initialize();
    expect(await crashlytics.didCrashOnPreviousExecution(), isTrue);

    await SupabaseCrashlytics.dispose();
    crashlytics = await initialize();
    expect(await crashlytics.didCrashOnPreviousExecution(), isFalse);
  });

  test(
    'the root package is the one of the code that calls initialize',
    () async {
      final expected = rootPackage(parseStackTrace(StackTrace.current).frames);
      // The test's own file has no package: the test runner's comes first.
      expect(expected, isNotNull);
      await SupabaseCrashlytics.initialize(backend.client);

      final module = CrashlyticsCore.instance.module<CrashModule>();
      expect(module.inAppPackages, {?expected});
      expect(module.inAppPackages, isNot(contains('supabase_crashlytics')));
    },
  );

  group('runGuarded', () {
    test('records an error raised before initialize once it has run', () async {
      await SupabaseCrashlytics.runGuarded(() async {
        scheduleMicrotask(() => throw StateError('before initialize'));
        await Future<void>.delayed(Duration.zero);
        expect(printed.join('\n'), contains('before initialize'));

        await initialize();
        await backend.flush();
      });

      final crash = backend.itemsOfType('crash').single;
      expect(crash['message'], 'Bad state: before initialize');
      expect(crash['fatal'], isTrue);
    });

    test(
      'records an uncaught error, and completes when the body fails',
      () async {
        await SupabaseCrashlytics.runGuarded(() async {
          await initialize();
          scheduleMicrotask(() => throw StateError('later'));
          await Future<void>.delayed(Duration.zero);
          throw StateError('the body failed');
        });
        await Future<void>.delayed(Duration.zero);
        await backend.flush();

        expect(
          [for (final crash in backend.itemsOfType('crash')) crash['message']],
          ['Bad state: later', 'Bad state: the body failed'],
        );
      },
    );

    test('crash throws a StateError that nothing catches', () async {
      await SupabaseCrashlytics.runGuarded(() async {
        final crashlytics = await initialize();
        crashlytics.crash();
        await Future<void>.delayed(Duration.zero);
      });
      await backend.flush();

      final crash = backend.itemsOfType('crash').single;
      expect(crash['exception_type'], 'StateError');
      expect(crash['message'], contains('test crash'));
      expect(crash['fatal'], isTrue);
    });
  });
}
