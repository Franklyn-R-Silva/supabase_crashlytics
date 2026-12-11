import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/symbolize/tools.dart';

import 'helpers.dart';

void main() {
  group('findTool', () {
    late Directory root;
    setUp(() => root = Directory.systemTemp.createTempSync('tools_test'));
    tearDown(() => root.deleteSync(recursive: true));

    File touch(String path) =>
        File('${root.path}/$path')..createSync(recursive: true);

    test('finds flutter on PATH', () {
      final flutter = touch('flutter/bin/flutter');
      final env = {'PATH': '${root.path}/none::${root.path}/flutter/bin'};
      expect(findTool('flutter', env, 'linux'), flutter.path);
      expect(findTool('flutter', {'PATH': '${root.path}/none'}, 'linux'), null);
    });

    test('finds retrace in cmdline-tools/latest, else the newest', () {
      final old = touch('sdk/cmdline-tools/9.0/bin/retrace');
      final newer = touch('sdk/cmdline-tools/16.0/bin/retrace');
      expect(
        findTool('retrace', {'ANDROID_HOME': '${root.path}/sdk'}, 'linux'),
        newer.path,
      );
      final latest = touch('sdk/cmdline-tools/latest/bin/retrace');
      expect(
        findTool('retrace', {'ANDROID_SDK_ROOT': '${root.path}/sdk'}, 'linux'),
        latest.path,
      );
      expect(old.existsSync(), isTrue);
      expect(findTool('retrace', const {}, 'linux'), null);
    });

    test('finds llvm-symbolizer in ANDROID_NDK_HOME, else the newest NDK', () {
      const bin = 'toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-symbolizer';
      touch('sdk/ndk/9.1.0/$bin');
      final newest = touch('sdk/ndk/28.2.13676358/$bin');
      touch('sdk/ndk/27.0.12077973/$bin');
      final sdk = {'ANDROID_HOME': '${root.path}/sdk'};
      expect(findTool('llvm-symbolizer', sdk, 'linux'), newest.path);

      final pinned = touch('ndk-r26/$bin');
      expect(
        findTool('llvm-symbolizer', {
          ...sdk,
          'ANDROID_NDK_HOME': '${root.path}/ndk-r26',
        }, 'linux'),
        pinned.path,
      );
      expect(findTool('llvm-symbolizer', const {}, 'linux'), null);
    });

    test('finds atos on macOS only', () {
      final atos = touch('bin/atos');
      final env = {'PATH': '${root.path}/bin'};
      expect(findTool('atos', env, 'macos'), atos.path);
      expect(findTool('atos', env, 'linux'), null);
    });

    test(
      'each missing tool says what to install and which variable to set',
      () {
        expect(missingToolHints['flutter'], contains('PATH'));
        expect(missingToolHints['retrace'], contains('ANDROID_HOME'));
        expect(
          missingToolHints['llvm-symbolizer'],
          contains('ANDROID_NDK_HOME'),
        );
        expect(missingToolHints['atos'], contains('macOS'));
      },
    );
  });

  group('parseLlvmSymbolizer', () {
    test('reads functions, inlined ones first, and unknown addresses', () {
      final found = parseLlvmSymbolizer(
        fixture('llvm_symbolizer.json').readAsStringSync(),
      );
      expect(found, [
        [
          (
            symbol: 'store',
            file: '/tmp/sbc-sym/native/crash.c',
            line: 4,
            column: 11,
          ),
          (
            symbol: 'write_target',
            file: '/tmp/sbc-sym/native/crash.c',
            line: 8,
            column: 3,
          ),
        ],
        [
          (
            symbol: 'crash_now',
            file: '/tmp/sbc-sym/native/crash.c',
            line: 13,
            column: 10,
          ),
        ],
        isEmpty,
      ]);
    });

    test('gives one empty result for a module it cannot open', () {
      final found = parseLlvmSymbolizer(
        fixture('llvm_symbolizer_missing.json').readAsStringSync(),
      );
      expect(found, [isEmpty]);
    });

    test('throws a FormatException on text that is not its JSON', () {
      expect(
        () => parseLlvmSymbolizer('write_target\n'),
        throwsFormatException,
      );
    });
  });

  test('parseAtos reads symbols, files and lines, and bare addresses', () {
    expect(parseAtos(fixture('atos.txt').readAsStringSync()), [
      [
        (
          symbol: '-[CartViewController checkout]',
          file: 'CartViewController.m',
          line: 42,
          column: null,
        ),
      ],
      [
        (
          symbol: 'CartStore.load()',
          file: 'CartStore.swift',
          line: 17,
          column: null,
        ),
      ],
      [(symbol: 'main', file: null, line: null, column: null)],
      isEmpty,
    ]);
  });

  group('parseJavaTrace', () {
    test('reads the root cause of a retraced trace', () {
      final parsed = parseJavaTrace(fixture('retrace.txt').readAsStringSync());
      expect(parsed.exceptionType, 'java.lang.IllegalStateException');
      expect(parsed.frames, [
        (
          symbol: 'com.example.shop.CartRepository.load',
          file: 'CartRepository.kt',
          line: 14,
          column: null,
        ),
        // `... 3 more`: the last 3 frames of the throwable it caused. The
        // ambiguous frame keeps retrace's first candidate, not the <OR> one.
        (
          symbol: 'com.example.shop.CartRepository.delete',
          file: 'CartRepository.kt',
          line: null,
          column: null,
        ),
        (
          symbol: 'com.example.shop.MainActivity.onCreate',
          file: 'MainActivity.kt',
          line: 20,
          column: null,
        ),
        (
          symbol: 'android.app.Activity.performCreate',
          file: 'Activity.java',
          line: 8000,
          column: null,
        ),
      ]);
    });

    test('follows nested causes and skips suppressed blocks', () {
      final parsed = parseJavaTrace(
        'java.lang.RuntimeException: outer\n'
        '\tat a.A.one(A.java:1)\n'
        '\tat a.A.two(A.java:2)\n'
        '\tat a.A.three(A.java:3)\n'
        '\tSuppressed: java.io.IOException: close\n'
        '\t\tat a.C.close(C.java:9)\n'
        '\t\t... 3 more\n'
        'Caused by: java.lang.IllegalStateException: middle: of it\n'
        '\tat a.B.four(B.java:4)\n'
        '\t... 2 more\n'
        'Caused by: java.lang.NullPointerException\n'
        '\tat a.D.five(D.java:5)\n'
        '\t... 3 more\n',
      );
      expect(parsed.exceptionType, 'java.lang.NullPointerException');
      expect(parsed.frames.map((f) => f.symbol), [
        'a.D.five',
        'a.B.four',
        'a.A.two',
        'a.A.three',
      ]);
    });

    test('reads a trace without causes', () {
      final plain = parseJavaTrace(
        'java.lang.NullPointerException\n'
        '\tat a.b.c(Unknown Source:4)\n\tat a.b.d(Native Method)',
      );
      expect(plain.exceptionType, 'java.lang.NullPointerException');
      expect(plain.frames.map((f) => (f.file, f.line)), [
        (null, 4),
        (null, null),
      ]);
    });
  });

  group('parseAnrTrace', () {
    test('reads the main thread of an ART thread dump', () {
      final frames = parseAnrTrace(
        fixture('retrace_anr.txt').readAsStringSync(),
      );
      expect(frames.map((f) => (f.symbol, f.file, f.line)), [
        ('java.lang.Thread.sleep', null, null),
        ('com.example.shop.CartRepository.load', 'CartRepository.kt', 15),
        ('com.example.shop.MainActivity.onCreate', 'MainActivity.kt', 20),
        ('android.app.Activity.performCreate', 'Activity.java', 8000),
      ]);
    });

    test('reads every frame when there is no thread header', () {
      expect(
        parseAnrTrace(
          'at a.b.c(C.java:1)\n\nat a.b.d(D.java:2)\n',
        ).map((f) => f.symbol),
        ['a.b.c', 'a.b.d'],
      );
    });
  });
}
