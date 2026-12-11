import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/crash/fingerprint.dart';
import 'package:supabase_crashlytics/src/crash/stack_trace_parser.dart';

String fixture(String name) =>
    File('test/fixtures/crash/$name').readAsStringSync();

Map<String, Object?> dart(
  String symbol,
  String file,
  int? line,
  int? column, [
  String? package,
]) => CrashFrame(
  symbol: symbol,
  file: file,
  line: line,
  column: column,
  package: package,
).toJson();

Map<String, Object?> native(String module, String address, String offset) =>
    CrashFrame(module: module, address: address, offset: offset).toJson();

List<Map<String, Object?>> framesOf(ParsedStackTrace trace) => [
  for (final frame in trace.frames) frame.toJson(),
];

void main() {
  group('VM symbolic traces (captured with dart run)', () {
    test('a sync trace', () {
      final parsed = parseStackTrace(fixture('vm_sync_v1.txt'));
      expect(framesOf(parsed), [
        dart('List.first', 'dart:core-patch/growable_array.dart', 352, 5),
        dart('Cart.firstItem', 'package:shop/cart.dart', 4, 31, 'shop'),
        dart('CartPage.build', 'package:shop/cart.dart', 12, 36, 'shop'),
        dart('main', 'file:///tmp/sbc-crash-gen/v1/bin/sync.dart', 5, 22),
        dart(
          '_delayEntrypointInvocation.<anonymous closure>',
          'dart:isolate-patch/isolate_patch.dart',
          313,
          19,
        ),
        dart(
          '_RawReceivePort._handleMessage',
          'dart:isolate-patch/isolate_patch.dart',
          192,
          12,
        ),
      ]);
      expect(parsed.obfuscated, isFalse);
      expect(parsed.buildId, isNull);
    });

    test('an async trace: the gaps are not frames', () {
      final parsed = parseStackTrace(fixture('vm_async_v1.txt'));
      expect(framesOf(parsed), [
        dart('List.first', 'dart:core-patch/growable_array.dart', 352, 5),
        dart('Cart.firstItem', 'package:shop/cart.dart', 4, 31, 'shop'),
        dart(
          'CheckoutService.loadCart',
          'package:shop/checkout.dart',
          8,
          17,
          'shop',
        ),
        dart(
          'CheckoutService.checkout',
          'package:shop/checkout.dart',
          12,
          18,
          'shop',
        ),
        dart('main', 'file:///tmp/sbc-crash-gen/v1/bin/async.dart', 5, 5),
      ]);
    });

    test('a Flutter framework error (captured with flutter test)', () {
      final parsed = parseStackTrace(fixture('flutter_build_error.txt'));
      expect(parsed.frames, hasLength(88));
      expect(framesOf(parsed).take(3), [
        dart('List.first', 'dart:core-patch/growable_array.dart', 352, 5),
        dart('CartPage.build', 'package:shop/cart_page.dart', 14, 28, 'shop'),
        dart(
          'StatelessElement.build',
          'package:flutter/src/widgets/framework.dart',
          5902,
          49,
          'flutter',
        ),
      ]);
      expect(
        parsed.frames.last.toJson(),
        dart(
          'StackZoneSpecification._registerCallback.<anonymous closure>',
          'package:stack_trace/src/stack_zone_specification.dart',
          114,
          42,
          'stack_trace',
        ),
      );
      expect(rootPackage(parsed.frames), 'shop');
    });

    test('a StackTrace object is read through its text', () {
      final parsed = parseStackTrace(StackTrace.current);
      expect(
        parsed.frames.first.file,
        endsWith('stack_trace_parser_test.dart'),
      );
      expect(parsed.frames.first.line, isNotNull);
    });

    test('a location without a column, or without a line', () {
      final parsed = parseStackTrace(
        '#0      Foo.bar (package:app/foo.dart:12)\n'
        '#1      _rootRun (dart:async)',
      );
      expect(framesOf(parsed), [
        dart('Foo.bar', 'package:app/foo.dart', 12, null, 'app'),
        dart('_rootRun', 'dart:async', null, null),
      ]);
    });
  });

  group('package:stack_trace (captured with dart run)', () {
    test('a Chain: the asynchronous gap is not a frame, <fn> is a closure', () {
      final parsed = parseStackTrace(fixture('stack_trace_chain.txt'));
      final frames = framesOf(parsed);
      expect(frames, hasLength(14));
      expect(frames.take(5), [
        dart('List.first', 'dart:core-patch/growable_array.dart', 352, 5),
        dart('Cart.firstItem', 'package:shop/cart.dart', 4, 31, 'shop'),
        dart(
          'CheckoutService.loadCart',
          'package:shop/checkout.dart',
          8,
          17,
          'shop',
        ),
        dart(
          '_CustomZone.registerBinaryCallback',
          'dart:async/zone.dart',
          849,
          35,
        ),
        dart('main.<anonymous closure>', 'bin/chain.dart', 6, 5),
      ]);
      expect(
        frames[5],
        dart(
          'Chain.capture.<anonymous closure>',
          'package:stack_trace/src/chain.dart',
          97,
          24,
          'stack_trace',
        ),
      );
    });

    test('a terse Chain, whose core frames have no line', () {
      final parsed = parseStackTrace(fixture('stack_trace_chain_terse.txt'));
      expect(framesOf(parsed), [
        dart('List.first', 'dart:core', null, null),
        dart('Cart.firstItem', 'package:shop/cart.dart', 4, 31, 'shop'),
        dart(
          'CheckoutService.loadCart',
          'package:shop/checkout.dart',
          8,
          17,
          'shop',
        ),
        dart('_CustomZone.registerBinaryCallback', 'dart:async', null, null),
        dart('main.<anonymous closure>', 'bin/chain.dart', 6, 5),
        dart('Chain.capture', 'package:stack_trace', null, null, 'stack_trace'),
        dart('main', 'bin/chain.dart', 5, 9),
      ]);
    });

    test('a Trace has the same frames as the VM trace it came from', () {
      final trace = parseStackTrace(fixture('stack_trace_trace.txt'));
      final vm = parseStackTrace(fixture('vm_async_v1.txt'));
      expect(framesOf(trace), framesOf(vm).take(3));
    });
  });

  group('the non-symbolic format of --split-debug-info builds', () {
    test('captured from a Linux x64 AOT build', () {
      final parsed = parseStackTrace(fixture('non_symbolic_linux_x64.txt'));
      expect(parsed.obfuscated, isTrue);
      expect(parsed.buildId, 'ba88d32b10f4ebba6ecf3b0b788a18b1');
      expect(framesOf(parsed), [
        native('libapp.so', '0x7f8702ce8bb3', '0x69bb3'),
        native('libapp.so', '0x7f8702ce8b61', '0x69b61'),
        native('libapp.so', '0x7f8702cf1eca', '0x72eca'),
        native('libapp.so', '0x7f8702cf1e1d', '0x72e1d'),
        native('libapp.so', '0x7f8702cf1daa', '0x72daa'),
      ]);
    });

    test('an Android arm64 release build', () {
      final parsed = parseStackTrace(fixture('non_symbolic_android_arm64.txt'));
      expect(parsed.obfuscated, isTrue);
      expect(parsed.buildId, '7d8a1f3c9b2e44c1a06f5e3b2d9c8a71');
      expect(framesOf(parsed), [
        native('libapp.so', '0x7b5bb6ad1c', '0x2a7d1c'),
        native('libapp.so', '0x7b5bb6ab48', '0x2a7b48'),
        native('libapp.so', '0x7b5bbe20e4', '0x31f0e4'),
        native('libapp.so', '0x7b5bbe1f58', '0x31ef58'),
        native('libapp.so', '0x7b5ba99fb0', '0x1d6fb0'),
        native('libapp.so', '0x7b5ba9a184', '0x1d7184'),
      ]);
    });

    test('iOS frames are in App; the warning line is not a frame', () {
      final parsed = parseStackTrace(
        'Warning: This VM has been configured to produce stack traces that '
        'violate the Dart standard.\n'
        '*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***\n'
        'pid: 401, tid: 6170718208, name io.flutter.1.ui\n'
        'os: ios arch: arm64 comp: yes sim: no\n'
        "build_id: '4c6e8a0b2d4f46a8b0c2e4f6a8b0c2d4'\n"
        'isolate_dso_base: 10561a000, vm_dso_base: 10561a000\n'
        'isolate_instructions: 105624000, vm_instructions: 10561c000\n'
        '    #00 abs 00000001058c2d1c virt 00000000002a8d1c '
        '_kDartIsolateSnapshotInstructions+0x29ed1c\n',
      );
      expect(framesOf(parsed), [native('App', '0x1058c2d1c', '0x2a8d1c')]);
      expect(parsed.buildId, '4c6e8a0b2d4f46a8b0c2e4f6a8b0c2d4');
    });

    test('without virt the offset comes from isolate_dso_base', () {
      final parsed = parseStackTrace(
        'os: android arch: arm64 comp: yes sim: no\n'
        'isolate_dso_base: 7b5b8c3000, vm_dso_base: 7b5b8c3000\n'
        '    #00 abs 0000007b5bb6ad1c _kDartIsolateSnapshotInstructions+0x1c8d9c',
      );
      expect(framesOf(parsed), [
        native('libapp.so', '0x7b5bb6ad1c', '0x2a7d1c'),
      ]);
    });

    test('without virt nor a base the symbol offset is kept', () {
      final parsed = parseStackTrace(
        '    #00 abs 0000007b5bb6ad1c _kDartSnapshotText+0x1c8d9c',
      );
      expect(
        parsed.frames.single.toJson(),
        const CrashFrame(
          symbol: '_kDartSnapshotText+0x1c8d9c',
          module: 'libapp.so',
          address: '0x7b5bb6ad1c',
        ).toJson(),
      );
    });
  });

  group('web traces', () {
    test('Dart2JS in V8 (captured with node): the message line is dropped', () {
      final parsed = parseStackTrace(fixture('web_dart2js_v8.txt'));
      final frames = framesOf(parsed);
      expect(frames, hasLength(10));
      const js = '/tmp/sbc-crash-gen/v1/sync_node.js';
      expect(frames.take(4), [
        dart('Object.wrapException', js, 397, 47),
        dart('JavaScriptObject.get\$first', js, 2333, 15),
        dart('Cart.firstItem\$0', js, 2592, 32),
        dart('main', js, 2280, 67),
      ]);
      expect(
        frames[4],
        const CrashFrame(file: js, line: 2700, column: 7).toJson(),
      );
      expect(
        frames.last,
        dart(
          'Module._extensions..js',
          'node:internal/modules/cjs/loader',
          1913,
          10,
        ),
      );
    });

    test('Firefox and Safari style', () {
      final parsed = parseStackTrace(
        'wrapException@http://localhost:8080/main.dart.js:406:47\n'
        'get\$first@http://localhost:8080/main.dart.js:3123:15\n'
        '@http://localhost:8080/main.dart.js:4006:53\n',
      );
      const js = 'http://localhost:8080/main.dart.js';
      expect(framesOf(parsed), [
        dart('wrapException', js, 406, 47),
        dart('get\$first', js, 3123, 15),
        const CrashFrame(file: js, line: 4006, column: 53).toJson(),
      ]);
    });

    test('a source-mapped DDC trace names the Dart package', () {
      final parsed = parseStackTrace(
        'dart-sdk/lib/_internal/js_dev_runtime/private/ddc_runtime/errors.dart '
        '296:3  throw_\n'
        'packages/shop/cart.dart 4:31                                     '
        'firstItem\n'
        'http://localhost:8080/packages/shop/cart.dart 12:36   build\n',
      );
      expect(framesOf(parsed), [
        dart(
          'throw_',
          'dart-sdk/lib/_internal/js_dev_runtime/private/ddc_runtime/'
              'errors.dart',
          296,
          3,
        ),
        dart('firstItem', 'package:shop/cart.dart', 4, 31, 'shop'),
        dart('build', 'package:shop/cart.dart', 12, 36, 'shop'),
      ]);
    });

    test('a dart2wasm frame keeps its location as the file', () {
      final parsed = parseStackTrace(
        'at CartPage.build (http://localhost/main.dart.wasm:wasm-function[812]:0x4f2a1)',
      );
      expect(
        parsed.frames.single.toJson(),
        dart(
          'CartPage.build',
          'http://localhost/main.dart.wasm:wasm-function[812]:0x4f2a1',
          null,
          null,
        ),
      );
    });
  });

  group('withoutTopFrames', () {
    test('drops the first frames of a VM trace', () {
      final text = withoutTopFrames(fixture('vm_async_v1.txt'), 2);
      expect(parseStackTrace(text).frames.map((frame) => frame.symbol), [
        'CheckoutService.loadCart',
        'CheckoutService.checkout',
        'main',
      ]);
    });

    test('keeps the header of a non-symbolic trace', () {
      final text = withoutTopFrames(
        fixture('non_symbolic_android_arm64.txt'),
        3,
      );
      final parsed = parseStackTrace(text);
      expect(parsed.buildId, '7d8a1f3c9b2e44c1a06f5e3b2d9c8a71');
      expect(parsed.frames.first.offset, '0x31ef58');
      expect(parsed.frames, hasLength(3));
    });

    test('keeps the message line of a JavaScript trace', () {
      final text = withoutTopFrames(fixture('web_dart2js_v8.txt'), 1);
      expect(text, startsWith('Bad state: No element'));
      expect(
        parseStackTrace(text).frames.first.symbol,
        'JavaScriptObject.get\$first',
      );
    });

    test('dropping more frames than there are leaves none', () {
      expect(
        parseStackTrace(withoutTopFrames(fixture('vm_sync_v1.txt'), 99)).frames,
        isEmpty,
      );
      expect(withoutTopFrames('', 3), '');
    });
  });

  group('robustness', () {
    test('an unknown line is kept as a frame with only symbol', () {
      final parsed = parseStackTrace(
        '#0      Foo.bar (package:app/foo.dart:1:2)\n'
        '...\n'
        'something the parser does not know\n',
      );
      expect(parsed.frames.map((frame) => frame.symbol), [
        'Foo.bar',
        '...',
        'something the parser does not know',
      ]);
      expect(
        parsed.frames[2].toJson(),
        const CrashFrame(symbol: 'something the parser does not know').toJson(),
      );
    });

    test('a line over 4 KiB is a frame with only symbol, unparsed', () {
      final long = '${'a' * 4100}@http://x/main.dart.js:1:2';
      final parsed = parseStackTrace(
        '$long\n#0      Foo.bar (package:app/foo.dart:1:2)',
      );
      expect(parsed.frames.first.toJson(), CrashFrame(symbol: long).toJson());
      expect(parsed.frames.last.symbol, 'Foo.bar');
    });

    test('Firefox frames parse in linear time', () {
      // Many @ and no location: the old pattern backtracked over each one.
      final hostile = '${'@' * 4000}x';
      final watch = Stopwatch()..start();
      parseStackTrace(List.filled(200, hostile).join('\n'));
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('an empty trace has no frames', () {
      expect(parseStackTrace('').frames, isEmpty);
      expect(parseStackTrace(StackTrace.empty).frames, isEmpty);
    });

    test('never throws, even on mangled traces', () {
      final sources = [
        for (final name in [
          'vm_async_v1.txt',
          'flutter_build_error.txt',
          'non_symbolic_android_arm64.txt',
          'stack_trace_chain.txt',
          'web_dart2js_v8.txt',
        ])
          fixture(name),
        '#0 (',
        '#0      Foo (:)',
        'at',
        'at ()',
        '@:1:2',
        '#00 abs zz virt',
        '#00 abs ffffffffffffffffffffffff virt ffffffffffffffffffffffffff',
        'isolate_dso_base: ffffffffffffffffffff\n#00 abs 1 x',
        'a' * 100000,
      ];
      final random = Random(5);
      for (final source in sources) {
        expect(() => parseStackTrace(source), returnsNormally);
        for (var i = 0; i < 50 && source.isNotEmpty; i++) {
          final chars = source.codeUnits.toList();
          for (var j = 0; j < 8; j++) {
            chars[random.nextInt(chars.length)] = random.nextInt(0x80);
          }
          final mangled = String.fromCharCodes(chars);
          expect(() => parseStackTrace(mangled), returnsNormally);
        }
      }
    });
  });
}
