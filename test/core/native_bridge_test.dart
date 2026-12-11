import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/core/native_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('supabase_crashlytics');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];

  void answer(Object? Function(MethodCall call) handler) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return handler(call);
    });
  }

  setUp(calls.clear);
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('is supported on Android and iOS only', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final supported = <TargetPlatform, bool>{};
    for (final platform in TargetPlatform.values) {
      debugDefaultTargetPlatformOverride = platform;
      supported[platform] = NativeBridge().supported;
    }

    expect(supported, {
      TargetPlatform.android: true,
      TargetPlatform.iOS: true,
      TargetPlatform.fuchsia: false,
      TargetPlatform.linux: false,
      TargetPlatform.macOS: false,
      TargetPlatform.windows: false,
    });
  });

  test('skips every call where there is no native side', () async {
    answer((call) => throw StateError('called'));
    final bridge = NativeBridge(supported: false);

    expect(await bridge.initialize(), isNull);
    await bridge.setMetadata({'install_id': 'a'});
    bridge.scheduleMetadata(() => {'install_id': 'b'});
    expect(await bridge.pendingReports(), isEmpty);
    await bridge.deleteReports(['a']);
    await bridge.crash('jvm');
    bridge.dispose();

    expect(calls, isEmpty);
  });

  test('calls the methods of the contract', () async {
    answer(
      (call) => switch (call.method) {
        'initialize' => {'os_version': '15 (API 35)', 'model': 'Pixel 8'},
        'pendingReports' => [
          {'id': 'a', 'json': '{"id": "a"}'},
          '{"id": "x"}',
          {'id': 'y'},
          {'id': 7, 'json': '{}'},
          {'id': 'b', 'json': 'corrupt'},
        ],
        _ => null,
      },
    );
    final bridge = NativeBridge(supported: true);

    expect(await bridge.initialize(), {
      'os_version': '15 (API 35)',
      'model': 'Pixel 8',
    });
    await bridge.setMetadata({'install_id': 'a'});
    final reports = await bridge.pendingReports();
    expect(reports.map((report) => [report.id, report.json]), [
      ['a', '{"id": "a"}'],
      ['b', 'corrupt'],
    ]);
    await bridge.deleteReports(['a', 'b']);
    await bridge.crash('signal');

    expect(calls.map((call) => call.method), [
      'initialize',
      'setMetadata',
      'pendingReports',
      'deleteReports',
      'crash',
    ]);
    expect(calls.map((call) => call.arguments), [
      {'reports_dir_name': 'supabase_crashlytics'},
      {'install_id': 'a'},
      null,
      {
        'ids': ['a', 'b'],
      },
      {'kind': 'signal'},
    ]);
  });

  test('a failing native side answers empty, except crash', () async {
    answer((call) => throw PlatformException(code: 'broken'));
    final bridge = NativeBridge(supported: true);

    expect(await bridge.initialize(), isNull);
    await bridge.setMetadata(const {});
    expect(await bridge.pendingReports(), isEmpty);
    await bridge.deleteReports(const []);
    await expectLater(bridge.crash('anr'), throwsA(isA<PlatformException>()));
  });

  test('a missing plugin or a wrong answer is not an error', () async {
    final bridge = NativeBridge(supported: true);
    expect(await bridge.initialize(), isNull);

    answer((call) => {'not': 'a list'});
    expect(await bridge.pendingReports(), isEmpty);
  });

  test('scheduled metadata is sent once per 250 ms, the latest', () {
    fakeAsync((async) {
      answer((call) => null);
      final bridge = NativeBridge(supported: true);
      var version = 0;
      Map<String, Object?> metadata() => {'version': version};

      version = 1;
      bridge.scheduleMetadata(metadata);
      async.elapse(const Duration(milliseconds: 100));
      version = 2;
      bridge.scheduleMetadata(metadata);
      async.elapse(const Duration(milliseconds: 149));
      expect(calls, isEmpty);

      async.elapse(const Duration(milliseconds: 1));
      expect(calls.single.arguments, {'version': 2});

      version = 3;
      bridge.scheduleMetadata(metadata);
      async.elapse(const Duration(milliseconds: 250));
      expect(calls.last.arguments, {'version': 3});
      expect(calls, hasLength(2));

      bridge.scheduleMetadata(metadata);
      // Sending now drops the scheduled one.
      unawaited(bridge.setMetadata({'version': 4}));
      async.elapse(const Duration(seconds: 1));
      expect(calls.last.arguments, {'version': 4});
      expect(calls, hasLength(3));

      bridge.scheduleMetadata(metadata);
      bridge.dispose();
      async.elapse(const Duration(seconds: 1));
      expect(calls, hasLength(3));
      expect(async.pendingTimers, isEmpty);
    });
  });
}
