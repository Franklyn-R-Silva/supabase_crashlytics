import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/crash/fingerprint.dart';
import 'package:supabase_crashlytics/src/crash/stack_trace_parser.dart';

List<CrashFrame> framesOf(String fixture) => parseStackTrace(
  File('test/fixtures/crash/$fixture').readAsStringSync(),
).frames;

Fingerprint dartFingerprint(
  String fixture, {
  String kind = 'dart',
  String exceptionType = 'StateError',
  String? message = 'Bad state: No element',
  Set<String> inAppPackages = const {'shop'},
}) => computeFingerprint(
  kind: kind,
  exceptionType: exceptionType,
  message: message,
  frames: framesOf(fixture),
  inAppPackages: inAppPackages,
);

String sha(String text) => sha256.convert(utf8.encode(text)).toString();

CrashFrame nativeFrame(String module, {String? symbol, String? offset}) =>
    CrashFrame(module: module, symbol: symbol, offset: offset);

const android =
    '/data/app/~~Qm9vbGVhbg==/com.example-SGVsbG8gd29ybGQ==/'
    'lib/arm64';
const ios =
    '/private/var/containers/Bundle/Application/'
    '5B2C7D1E-8F3A-4E6B-9C0D-1A2B3C4D5E6F/Runner.app';

void main() {
  group('the same bug', () {
    test('on two app versions with shifted lines has one fingerprint', () {
      final v1 = dartFingerprint('vm_sync_v1.txt');
      final v2 = dartFingerprint('vm_sync_v2.txt');
      expect(v1.hash, v2.hash);
      expect(
        dartFingerprint('vm_async_v1.txt').hash,
        dartFingerprint('vm_async_v2.txt').hash,
      );
      // The lines did move: the traces are not the same text.
      expect(framesOf('vm_sync_v1.txt')[1].line, 4);
      expect(framesOf('vm_sync_v2.txt')[1].line, 6);
    });

    test('is the exact string of section 6.5, hashed', () {
      final fingerprint = dartFingerprint('vm_sync_v1.txt');
      const key =
          'dart\n'
          'StateError\n'
          'package:shop/cart.dart#Cart.firstItem\n'
          'package:shop/cart.dart#CartPage.build';
      expect(fingerprint.hash, sha(key));
      // Computed apart, with Python's hashlib.
      expect(
        fingerprint.hash,
        'b4371c1c43c26ea9d17b8fa964c14e2bfda4923bedcbd6ed76e94365e504a784',
      );
    });

    test('reported through a Chain groups with the plain VM trace', () {
      expect(
        dartFingerprint('stack_trace_trace.txt').hash,
        computeFingerprint(
          kind: 'dart',
          exceptionType: 'StateError',
          frames: framesOf('vm_async_v1.txt').take(3).toList(),
          inAppPackages: {'shop'},
        ).hash,
      );
    });

    test('as dart or flutter kind groups the same', () {
      expect(
        dartFingerprint('vm_sync_v1.txt').hash,
        dartFingerprint('vm_sync_v1.txt', kind: 'flutter').hash,
      );
    });
  });

  group('different crashes', () {
    test('a different exception type gives a different fingerprint', () {
      expect(
        dartFingerprint('vm_sync_v1.txt').hash,
        isNot(
          dartFingerprint('vm_sync_v1.txt', exceptionType: 'RangeError').hash,
        ),
      );
    });

    test('a different kind group gives a different fingerprint', () {
      final frames = [nativeFrame('libapp.so', offset: '0x10')];
      expect(
        computeFingerprint(
          kind: 'signal',
          exceptionType: 'X',
          frames: frames,
        ).hash,
        isNot(
          computeFingerprint(
            kind: 'nsexception',
            exceptionType: 'X',
            frames: frames,
          ).hash,
        ),
      );
    });

    test('the message does not change the fingerprint', () {
      expect(
        dartFingerprint('vm_sync_v1.txt', message: 'one').hash,
        dartFingerprint('vm_sync_v1.txt', message: 'two').hash,
      );
    });
  });

  group('significant frames', () {
    test('are the first 5 in-app frames', () {
      final frames = [
        for (var i = 0; i < 8; i++) ...[
          CrashFrame(symbol: 'core$i', file: 'dart:core'),
          CrashFrame(symbol: 'f$i', file: 'package:app/a.dart', package: 'app'),
        ],
      ];
      final fingerprint = computeFingerprint(
        kind: 'dart',
        exceptionType: 'E',
        frames: frames,
        inAppPackages: {'app'},
      );
      expect(
        fingerprint.hash,
        sha(
          'dart\nE\n${[for (var i = 0; i < 5; i++) 'package:app/a.dart#f$i'].join('\n')}',
        ),
      );
      expect(fingerprint.title, 'a.dart - f0');
    });

    test('are the first 5 frames when none is in-app', () {
      final frames = [
        for (var i = 0; i < 7; i++)
          CrashFrame(symbol: 'core$i', file: 'dart:core', line: i),
      ];
      final fingerprint = computeFingerprint(
        kind: 'dart',
        exceptionType: 'E',
        frames: frames,
      );
      expect(
        fingerprint.hash,
        sha(
          'dart\nE\n${[for (var i = 0; i < 5; i++) 'dart:core#core$i'].join('\n')}',
        ),
      );
      expect(fingerprint.title, 'dart:core - core0');
    });

    test('of no frames at all hash the kind and type only', () {
      final fingerprint = computeFingerprint(
        kind: 'anr',
        exceptionType: 'ANR',
        frames: const [],
      );
      expect(fingerprint.hash, sha('anr\nANR\n'));
      expect(fingerprint.title, 'ANR');
    });

    test('the frames own in_app is ignored: they are marked again', () {
      final frames = [
        const CrashFrame(symbol: 'a', file: 'dart:core', inApp: true),
        const CrashFrame(symbol: 'b', file: 'package:x/b.dart', package: 'x'),
      ];
      expect(
        computeFingerprint(
          kind: 'dart',
          exceptionType: 'E',
          frames: frames,
          inAppPackages: {'x'},
        ).hash,
        sha('dart\nE\npackage:x/b.dart#b'),
      );
    });
  });

  group('in-app Dart frames', () {
    test('are those of inAppPackages', () {
      final frames = framesOf('flutter_build_error.txt');
      final marked = markInAppFrames(frames, inAppPackages: {'shop'});
      expect(
        [
          for (final frame in marked)
            if (frame.inApp) frame.symbol,
        ],
        ['CartPage.build'],
      );
      final fingerprint = dartFingerprint(
        'flutter_build_error.txt',
        kind: 'flutter',
      );
      expect(fingerprint.title, 'cart_page.dart - CartPage.build');
      expect(
        fingerprint.hash,
        sha('dart\nStateError\npackage:shop/cart_page.dart#CartPage.build'),
      );
    });

    test('come from inAppPackages when given', () {
      final fingerprint = dartFingerprint(
        'flutter_build_error.txt',
        inAppPackages: {'flutter'},
      );
      expect(fingerprint.title, 'framework.dart - StatelessElement.build');
    });

    test('are none without inAppPackages: there is no per-crash guess', () {
      final marked = markInAppFrames(framesOf('flutter_build_error.txt'));
      expect(marked.where((frame) => frame.inApp), isEmpty);
      expect(
        computeFingerprint(
          kind: 'dart',
          exceptionType: 'StateError',
          frames: framesOf('vm_sync_v1.txt'),
        ).title,
        'growable_array.dart - List.first',
      );
    });

    test('the root package skips dart:, Flutter, this package and '
        'packageless frames', () {
      expect(
        rootPackage(const [
          CrashFrame(symbol: 'a', file: 'dart:core'),
          CrashFrame(
            symbol: 'SupabaseCrashlytics.initialize',
            file: 'package:supabase_crashlytics/src/supabase_crashlytics.dart',
            package: 'supabase_crashlytics',
          ),
          CrashFrame(symbol: 'b', file: 'file:///main.dart'),
          CrashFrame(
            symbol: 'c',
            file: 'package:flutter/a.dart',
            package: 'flutter',
          ),
          CrashFrame(module: 'libapp.so', offset: '0x1'),
          CrashFrame(symbol: 'd', file: 'package:shop/d.dart', package: 'shop'),
        ]),
        'shop',
      );
      expect(rootPackage(const []), isNull);
    });
  });

  group('native frames', () {
    test('are in-app when their path is in the app, but not the engine', () {
      const system = [
        '/apex/com.android.runtime/lib64/bionic/libc.so',
        '/apex/com.android.art/lib64/libart.so',
        '/system/lib64/libandroid_runtime.so',
        '/vendor/lib64/libGLESv2_adreno.so',
        '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
        '/usr/lib/libobjc.A.dylib',
        '/usr/lib/system/libdyld.dylib',
        '$android/libflutter.so',
        '$ios/Frameworks/Flutter.framework/Flutter',
        // Only the bare snapshot names count, not any path ending in them.
        '/system/lib64/libapp.so',
        '/usr/lib/App',
        'libc.so',
      ];
      const app = [
        '$android/libapp.so',
        '$android/libshop_native.so',
        '/data/data/com.example/files/libplugin.so',
        '/mnt/expand/0b1c2d3e-4f5a-6b7c-8d9e-0f1a2b3c4d5e/app/~~x==/'
            'com.example-y==/lib/arm64/libapp.so',
        '$ios/Runner',
        '$ios/Frameworks/App.framework/App',
        '/Applications/Shop.app/Contents/Frameworks/App.framework/App',
        // The app's AOT snapshot in a non-symbolic Dart trace.
        'libapp.so',
        'App',
      ];
      final marked = markInAppFrames([
        for (final module in [...system, ...app]) nativeFrame(module),
        const CrashFrame(address: '0x1234'),
      ]);
      expect(
        [for (final frame in marked) frame.inApp],
        [for (final _ in system) false, for (final _ in app) true, false],
      );
    });

    test('on Android are those of the app package when it is known', () {
      const others = [
        '/data/app/~~x==/com.google.android.webview-y==/base.apk!/lib/'
            'arm64-v8a/libwebviewchromium.so',
        '/data/user_de/0/com.google.android.gms/app_chimera/m/00000a/'
            'oat/arm64/DynamiteModulesC.odex',
        '/data/misc/apexdata/com.android.art/dalvik-cache/arm64/boot.oat',
        '/data/app/~~x==/com.example.shopping-y==/lib/arm64/libother.so',
        '/data/data/com.example.shopping/files/libplugin.so',
      ];
      const own = [
        '$android/libapp.so',
        '/data/app/~~x==/com.example-y==/base.apk!/lib/arm64-v8a/libapp.so',
        '/mnt/expand/0b1c2d3e/app/~~x==/com.example-y==/lib/arm64/libapp.so',
        '/data/data/com.example/files/libplugin.so',
        '/data/user/10/com.example/files/libplugin.so',
        'libapp.so',
        '$ios/Runner',
      ];
      List<bool> marked(String? appPackage) => [
        for (final frame in markInAppFrames([
          for (final module in [...others, ...own]) nativeFrame(module),
        ], appPackage: appPackage))
          frame.inApp,
      ];

      expect(marked('com.example'), [
        for (final _ in others) false,
        for (final _ in own) true,
      ]);
      // Without the package, anything under /data/ counts; `unknown`, what
      // the client reports when package_info fails, is no package.
      expect(marked(null), everyElement(isTrue));
      expect(marked('unknown'), everyElement(isTrue));
    });

    test('with a symbol are keyed module#symbol', () {
      final fingerprint = computeFingerprint(
        kind: 'signal',
        exceptionType: 'SIGABRT',
        message: null,
        frames: [
          nativeFrame(
            '/apex/com.android.runtime/lib64/bionic/libc.so',
            symbol: 'abort',
            offset: '0x5bf1c',
          ),
          nativeFrame(
            '$android/libshop.so',
            symbol: 'crash_now',
            offset: '0x10',
          ),
        ],
      );
      expect(fingerprint.hash, sha('signal\nSIGABRT\nlibshop.so#crash_now'));
      expect(fingerprint.title, 'libshop.so - crash_now');
      expect(fingerprint.subtitle, 'SIGABRT');
    });

    test('without a symbol are keyed module+offset', () {
      final fingerprint = computeFingerprint(
        kind: 'signal',
        exceptionType: 'SIGSEGV',
        message: 'SEGV_MAPERR at 0x0000000000000010',
        frames: [
          nativeFrame('$android/libshop_native.so', offset: '0x1e26d7'),
          nativeFrame('$android/libshop_native.so', offset: '0x1e2210'),
          nativeFrame('$android/libapp.so', offset: '0x2a7d1c'),
          nativeFrame(
            '$android/libflutter.so',
            offset: '0x6f13a8',
            symbol: 'Main',
          ),
        ],
      );
      expect(
        fingerprint.hash,
        '21362a62e0e8694560b870aa24c5bf174ac1acf388e5b364ba799c967c79bf0e',
      );
      expect(fingerprint.title, 'libshop_native.so - 0x1e26d7');
      expect(
        fingerprint.subtitle,
        'SIGSEGV: SEGV_MAPERR at 0x0000000000000010',
      );
    });

    test('group the same across installs: the module is keyed by name', () {
      Fingerprint at(String dir) => computeFingerprint(
        kind: 'signal',
        exceptionType: 'SIGSEGV',
        frames: [nativeFrame('$dir/libapp.so', offset: '0x2a7d1c')],
      );
      expect(
        at('/data/app/~~one==/com.example-a==/lib/arm64').hash,
        at('/data/app/~~two==/com.example-b==/lib/arm64').hash,
      );
      expect(at('/x').title, 'libapp.so - 0x2a7d1c');
    });

    test('of an obfuscated Dart trace are keyed by offset', () {
      final fingerprint = dartFingerprint('non_symbolic_android_arm64.txt');
      expect(
        fingerprint.hash,
        sha(
          'dart\nStateError\nlibapp.so+0x2a7d1c\nlibapp.so+0x2a7b48\n'
          'libapp.so+0x31f0e4\nlibapp.so+0x31ef58\nlibapp.so+0x1d6fb0',
        ),
      );
      expect(fingerprint.title, 'libapp.so - 0x2a7d1c');
      expect(
        markInAppFrames(framesOf('non_symbolic_android_arm64.txt')),
        everyElement(predicate<CrashFrame>((frame) => frame.inApp)),
      );
    });
  });

  group('JVM frames', () {
    List<bool> marked(
      List<String> symbols, {
      String? appPackage,
      Set<String> inAppPackages = const {},
    }) => [
      for (final frame in markInAppFrames(
        [for (final symbol in symbols) CrashFrame(symbol: symbol)],
        appPackage: appPackage,
        inAppPackages: inAppPackages,
      ))
        frame.inApp,
    ];

    const symbols = [
      'com.example.shop.CartRepository.first',
      'com.example.shopping.Other.run',
      'com.example.lib.Util.check',
      'android.app.Activity.performCreate',
    ];

    test('are in-app when the class is in the app package', () {
      expect(marked(symbols, appPackage: 'com.example.shop'), [
        true,
        false,
        false,
        false,
      ]);
    });

    test('or in an inAppPackages entry', () {
      expect(
        marked(
          symbols,
          appPackage: 'com.example.shop',
          inAppPackages: {'com.example.lib'},
        ),
        [true, false, true, false],
      );
    });

    test('are not in-app without either', () {
      expect(marked(symbols), [false, false, false, false]);
      expect(marked(['unknown.Foo.bar', ...symbols], appPackage: 'unknown'), [
        false,
        false,
        false,
        false,
        false,
      ]);
    });

    test('the app package does not mark Dart frames', () {
      final frames = markInAppFrames(
        const [
          CrashFrame(
            symbol: 'shop.Foo.bar',
            file: 'package:other/a.dart',
            package: 'other',
          ),
          CrashFrame(
            symbol: 'Cart.first',
            file: 'package:shop/a.dart',
            package: 'shop',
          ),
        ],
        appPackage: 'shop',
        inAppPackages: {'other'},
      );
      expect([for (final frame in frames) frame.inApp], [true, false]);
    });

    test('group a JVM crash by its in-app frames', () {
      final fingerprint = computeFingerprint(
        kind: 'jvm',
        exceptionType: 'java.lang.IllegalStateException',
        frames: [
          for (final symbol in symbols)
            CrashFrame(symbol: symbol, file: 'A.kt', line: 1),
        ],
        appPackage: 'com.example.shop',
      );
      expect(
        fingerprint.hash,
        sha(
          'jvm\njava.lang.IllegalStateException\n'
          'A.kt#com.example.shop.CartRepository.first',
        ),
      );
      expect(fingerprint.title, 'A.kt - com.example.shop.CartRepository.first');
    });
  });

  group('title and subtitle', () {
    test('are <file name> - <symbol> and <type>: <message>', () {
      final fingerprint = dartFingerprint('vm_async_v1.txt');
      expect(fingerprint.title, 'cart.dart - Cart.firstItem');
      expect(fingerprint.subtitle, 'StateError: Bad state: No element');
    });

    test('the subtitle is the type alone without a message', () {
      expect(
        dartFingerprint('vm_sync_v1.txt', message: null).subtitle,
        'StateError',
      );
      expect(
        dartFingerprint('vm_sync_v1.txt', message: '').subtitle,
        'StateError',
      );
    });

    test('the subtitle is cut to 200 characters, not bytes', () {
      final subtitle = dartFingerprint(
        'vm_sync_v1.txt',
        exceptionType: 'E',
        message: 'é' * 300,
      ).subtitle;
      expect(subtitle, 'E: ${'é' * 197}');
      expect(subtitle.runes, hasLength(200));
    });

    test('the cut never splits a surrogate pair', () {
      // 'E: ' and 98 characters, then emoji of two UTF-16 units each.
      final subtitle = dartFingerprint(
        'vm_sync_v1.txt',
        exceptionType: 'E',
        message: '${'a' * 98}${'😀' * 150}',
      ).subtitle;
      expect(subtitle.runes, hasLength(200));
      expect(subtitle, 'E: ${'a' * 98}${'😀' * 99}');
      expect(subtitle.length, 3 + 98 + 99 * 2);
      expect(subtitle.codeUnits.last, 0xde00);
    });

    test('the title is cut to 200 characters, never inside a pair', () {
      String title(String symbol) => computeFingerprint(
        kind: 'dart',
        exceptionType: 'E',
        frames: [CrashFrame(symbol: symbol)],
      ).title;

      expect(title('é' * 200), 'é' * 200);
      expect(title('é' * 201), 'é' * 200);
      expect(title('😀' * 201), '😀' * 200);
      expect(title('😀' * 201).length, 400);
      expect(
        computeFingerprint(
          kind: 'dart',
          exceptionType: 'T' * 201,
          frames: const [],
        ).title,
        'T' * 200,
      );
    });

    test('a subtitle of 200 characters is kept whole', () {
      final message = 'x' * 197;
      expect(
        dartFingerprint(
          'vm_sync_v1.txt',
          exceptionType: 'E',
          message: message,
        ).subtitle,
        'E: $message',
      );
    });
  });

  group('CrashFrame', () {
    test('round-trips the JSON of the contract', () {
      const json = {
        'symbol': 'CartPage.build',
        'file': 'package:shop/cart.dart',
        'line': 42,
        'column': 7,
        'package': 'shop',
        'module': null,
        'address': null,
        'offset': null,
        'in_app': true,
      };
      expect(CrashFrame.fromJson(json).toJson(), json);
    });

    test('reads a field of the wrong type as null', () {
      final frame = CrashFrame.fromJson(const {
        'symbol': 3,
        'file': ['x'],
        'line': '42',
        'column': 7.0,
        'module': 'libapp.so',
        'in_app': 'yes',
      });
      expect(frame.toJson(), {
        'symbol': null,
        'file': null,
        'line': null,
        'column': 7,
        'package': null,
        'module': 'libapp.so',
        'address': null,
        'offset': null,
        'in_app': false,
      });
    });
  });
}
