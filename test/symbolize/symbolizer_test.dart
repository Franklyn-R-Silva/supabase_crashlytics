import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/symbolize/symbolizer.dart';
import 'package:supabase_crashlytics/src/symbolize/tools.dart';

import 'helpers.dart';

// The build ID in the header of fixtures/symbolize/dart_trace.txt.
const _dartBuildId = '66cf252b621516e6dc834cbb7f285842';
const _soBuildId = '5dcd874900ddb3f0e7bb09da5491f3c7129bb8ca';
const _uuidArm64 = '3f1e2d4c5b6a79880123456789abcdef';
const _uuidX86 = 'aabbccddeeff00112233445566778899';
const _apk = '/data/app/~~x==/com.example.shop-1==/lib/arm64';
const _ipa = '/private/var/containers/Bundle/Application/X/Runner.app';

void main() {
  late Directory root;
  late Directory work;
  late Map<String, String> env;
  late FakeRunner run;

  setUp(() {
    root = Directory.systemTemp.createTempSync('symbolizer_test');
    work = Directory('${root.path}/work')..createSync();
    env = fakeToolchain(Directory('${root.path}/tools'));
    run = FakeRunner();
  });
  tearDown(() => root.deleteSync(recursive: true));

  Symbolizer symbolizer({
    String? debugInfo,
    String? mapping,
    String? nativeLibs,
    String? dsym,
    String os = 'linux',
    Map<String, String>? environment,
    Set<String> inAppPackages = const {},
  }) => Symbolizer(
    debugInfo: debugInfo,
    mapping: mapping,
    appVersion: '1.4.0',
    appBuild: '37',
    nativeLibs: nativeLibs,
    dsym: dsym,
    workDir: work,
    inAppPackages: inAppPackages,
    environment: environment ?? env,
    os: os,
    run: run.call,
  );

  File put(String path, List<int> bytes) => File('${root.path}/$path')
    ..createSync(recursive: true)
    ..writeAsBytesSync(bytes);

  group('obfuscated Dart', () {
    late String debugInfo;
    late File symbols;
    final crash = {
      'id': 'c1',
      'kind': 'dart',
      'platform': 'android',
      'exception_type': 'StateError',
      'message': 'Bad state: No element',
      'stack_trace': fixture('dart_trace.txt').readAsStringSync(),
      'frames': <Object?>[],
      'build_id': _dartBuildId.toUpperCase(),
    };

    setUp(() {
      debugInfo = '${root.path}/symbols';
      put('symbols/app.android-arm.symbols', elf('${'0' * 30}01'));
      symbols = put('symbols/app.android-arm64.symbols', elf(_dartBuildId));
      run.answers['flutter'] = (args) {
        File(args[args.indexOf('-o') + 1]).writeAsStringSync(
          fixture('flutter_symbolize.txt').readAsStringSync(),
        );
        return result('');
      };
    });

    test('runs flutter symbolize on the .symbols file of its build ID and '
        'groups the crash as an unobfuscated build would', () async {
      // `shop`: the name in the app's pubspec.yaml.
      final outcome = await symbolizer(
        debugInfo: debugInfo,
        inAppPackages: {'shop'},
      ).symbolize(crash);

      final call = run.calls.single;
      expect(call.first, endsWith('/bin/flutter'));
      expect(call.sublist(1, 2), ['symbolize']);
      expect(call[call.indexOf('-d') + 1], symbols.path);
      expect(
        File(call[call.indexOf('-i') + 1]).readAsStringSync(),
        crash['stack_trace'],
      );
      outcome as Symbolicated;
      expect(
        outcome.stackTrace,
        fixture('flutter_symbolize.txt').readAsStringSync(),
      );
      expect(outcome.frames, hasLength(5));
      expect(outcome.frames.first, {
        'symbol': 'CartPage.build',
        'file': 'package:shop/cart.dart',
        'line': 7,
        'column': 24,
        'package': 'shop',
        'module': null,
        'address': null,
        'offset': null,
        'in_app': true,
      });
      expect(outcome.frames.map((f) => f['in_app']), [
        true,
        true,
        false,
        false,
        false,
      ]);
      expect(
        outcome.fingerprint,
        contractHash('dart', 'StateError', [
          'package:shop/cart.dart#CartPage.build',
          'package:shop/cart.dart#checkout',
        ]),
      );
      expect(outcome.title, 'cart.dart - CartPage.build');
      expect(outcome.subtitle, 'StateError: Bad state: No element');
      expect(outcome.exceptionType, null);
    });

    test('marks only the packages it is given', () async {
      final outcome =
          await symbolizer(
                debugInfo: debugInfo,
                inAppPackages: {'shop_core'},
              ).symbolize(crash)
              as Symbolicated;
      expect(outcome.frames.map((f) => f['in_app']), everyElement(isFalse));
    });

    test('is skipped without --debug-info, a build ID or its file', () async {
      expect(
        (await symbolizer().symbolize(crash) as Skipped).reason,
        contains('--debug-info'),
      );
      expect(
        (await symbolizer(
                  debugInfo: debugInfo,
                ).symbolize({...crash, 'build_id': null})
                as Skipped)
            .reason,
        'the crash has no build ID',
      );
      final missing =
          await symbolizer(
                debugInfo: debugInfo,
              ).symbolize({...crash, 'build_id': 'ffff'})
              as Skipped;
      expect(
        missing.reason,
        'no .symbols file with build ID ffff in $debugInfo',
      );
      expect(run.calls, isEmpty);
    });

    test('is skipped, naming PATH, when flutter is missing', () async {
      final outcome = await symbolizer(
        debugInfo: debugInfo,
        environment: {'PATH': '${root.path}/nothing'},
      ).symbolize(crash);
      expect((outcome as Skipped).reason, missingToolHints['flutter']);
    });

    test('fails with the reason flutter symbolize gives', () async {
      run.answers['flutter'] = (_) => result(
        '',
        exitCode: 1,
        stderr: fixture('flutter_symbolize_failure.txt').readAsStringSync(),
      );
      final outcome = await symbolizer(debugInfo: debugInfo).symbolize(crash);
      expect(
        (outcome as Failed).reason,
        'flutter symbolize exited with 1: Cannot locate isolate instructions '
        'section in snapshot',
      );
    });

    test('fails when flutter symbolize changes nothing', () async {
      run.answers['flutter'] = (args) {
        File(
          args[args.indexOf('-o') + 1],
        ).writeAsStringSync(crash['stack_trace']! as String);
        return result('');
      };
      final outcome = await symbolizer(debugInfo: debugInfo).symbolize(crash);
      expect((outcome as Failed).reason, contains('found no frame'));
    });
  });

  group('R8-shrunk JVM and ANR', () {
    final mapping = fixture('mapping.txt').path;
    final crash = {
      'id': 'c2',
      'kind': 'jvm',
      'platform': 'android',
      'app_version': '1.4.0',
      'app_build': '37',
      'app_package': 'com.example.shop',
      'exception_type': 'java.lang.IllegalStateException',
      'message': 'empty',
      'stack_trace': fixture('jvm_trace.txt').readAsStringSync(),
      'frames': <Object?>[],
      'build_id': null,
    };

    test('retraces the root cause, its type included', () async {
      run.answers['retrace'] = (_) =>
          result(fixture('retrace.txt').readAsStringSync());
      final outcome = await symbolizer(mapping: mapping).symbolize(crash);

      final call = run.calls.single;
      expect(call.first, endsWith('/cmdline-tools/latest/bin/retrace'));
      expect(call[1], mapping);
      expect(File(call[2]).readAsStringSync(), crash['stack_trace']);
      outcome as Symbolicated;
      expect(outcome.stackTrace, fixture('retrace.txt').readAsStringSync());
      expect(outcome.exceptionType, 'java.lang.IllegalStateException');
      expect(outcome.frames.first, {
        'symbol': 'com.example.shop.CartRepository.load',
        'file': 'CartRepository.kt',
        'line': 14,
        'column': null,
        'package': null,
        'module': null,
        'address': null,
        'offset': null,
        'in_app': true,
      });
      expect(outcome.frames.map((f) => (f['symbol'], f['in_app'])), [
        ('com.example.shop.CartRepository.load', true),
        ('com.example.shop.CartRepository.delete', true),
        ('com.example.shop.MainActivity.onCreate', true),
        ('android.app.Activity.performCreate', false),
      ]);
      expect(
        outcome.fingerprint,
        contractHash('jvm', 'java.lang.IllegalStateException', [
          'CartRepository.kt#com.example.shop.CartRepository.load',
          'CartRepository.kt#com.example.shop.CartRepository.delete',
          'MainActivity.kt#com.example.shop.MainActivity.onCreate',
        ]),
      );
      expect(
        outcome.title,
        'CartRepository.kt - com.example.shop.CartRepository.load',
      );
      expect(outcome.subtitle, 'java.lang.IllegalStateException: empty');
    });

    test('retraces the main thread of an ANR', () async {
      run.answers['retrace'] = (_) =>
          result(fixture('retrace_anr.txt').readAsStringSync());
      final outcome =
          await symbolizer(mapping: mapping).symbolize({
                ...crash,
                'kind': 'anr',
                'exception_type': 'ANR',
                'message': 'Input dispatching timed out',
                'stack_trace': fixture('anr_trace.txt').readAsStringSync(),
              })
              as Symbolicated;
      expect(outcome.exceptionType, null);
      expect(outcome.frames.map((f) => f['symbol']), [
        'java.lang.Thread.sleep',
        'com.example.shop.CartRepository.load',
        'com.example.shop.MainActivity.onCreate',
        'android.app.Activity.performCreate',
      ]);
      expect(
        outcome.title,
        'CartRepository.kt - com.example.shop.CartRepository.load',
      );
    });

    test(
      'is only applied to the build of --app-version and --app-build',
      () async {
        for (final other in [
          {'app_version': '1.3.0'},
          {'app_build': '36'},
          {'app_build': null},
        ]) {
          final outcome = await symbolizer(
            mapping: mapping,
          ).symbolize({...crash, ...other});
          expect(
            (outcome as Skipped).reason,
            'another app version or build than --app-version and --app-build',
          );
        }
        expect(run.calls, isEmpty);
      },
    );

    test('is skipped without --mapping or retrace', () async {
      expect(
        (await symbolizer().symbolize(crash) as Skipped).reason,
        contains('--mapping'),
      );
      final outcome = await symbolizer(
        mapping: mapping,
        environment: const {},
      ).symbolize(crash);
      expect((outcome as Skipped).reason, missingToolHints['retrace']);
    });

    test('fails with the reason retrace gives, or without frames', () async {
      run.answers['retrace'] = (_) => result(
        '',
        exitCode: 1,
        stderr: fixture('retrace_failure.txt').readAsStringSync(),
      );
      final outcome = await symbolizer(mapping: mapping).symbolize(crash);
      expect(
        (outcome as Failed).reason,
        "retrace exited with 1: Error: Could not find mapping file 'nope.txt'.",
      );

      run.answers['retrace'] = (_) => result('a.b: empty\n');
      final empty = await symbolizer(mapping: mapping).symbolize(crash);
      expect((empty as Failed).reason, 'retrace printed no frame');
    });

    test('cuts a retraced exception type to 1024 characters', () async {
      run.answers['retrace'] = (_) =>
          result('${'x' * 2000}: empty\n\tat com.example.shop.A.b(A.kt:1)\n');
      final outcome =
          await symbolizer(mapping: mapping).symbolize(crash) as Symbolicated;
      expect(outcome.exceptionType, 'x' * 1024);
      expect(outcome.subtitle, startsWith('x' * 199));
    });

    test(
      'cuts the readable trace to 128 KiB, never inside a character',
      () async {
        // 3 bytes per character: 128 KiB is not a multiple of it.
        final long =
            '${fixture('retrace.txt').readAsStringSync()}${'€' * 50000}';
        run.answers['retrace'] = (_) => result(long);
        final outcome =
            await symbolizer(mapping: mapping).symbolize(crash) as Symbolicated;
        final bytes = utf8.encode(outcome.stackTrace).length;
        expect(bytes, lessThanOrEqualTo(128 * 1024));
        expect(bytes, greaterThan(128 * 1024 - 3));
        expect(long, startsWith(outcome.stackTrace));
      },
    );

    test('counts U+0000 as the 3 bytes of the U+FFFD it is sent as', () async {
      const limit = 128 * 1024;
      final head = fixture('retrace.txt').readAsStringSync();
      // U+0000 as the last byte that fits when it counts 1.
      final long = '$head${'a' * (limit - 1 - head.length)}\u0000${'b' * 10}';
      run.answers['retrace'] = (_) => result(long);
      final outcome =
          await symbolizer(mapping: mapping).symbolize(crash) as Symbolicated;
      expect(outcome.stackTrace, isNot(contains('\u0000')));
      expect(utf8.encode(outcome.stackTrace).length, limit - 1);
      expect(outcome.stackTrace, endsWith('a'));
    });
  });

  group('Android native', () {
    late String libs;
    late File so;
    final crash = {
      'id': 'c3',
      'kind': 'signal',
      'platform': 'android',
      'exception_type': 'SIGSEGV',
      'message': 'SEGV_MAPERR at 0x0000000000000000',
      'stack_trace': '…',
      'frames': [
        _native('$_apk/libcrash.so', '0x43f0'),
        _native('$_apk/libcrash.so', '0x440c'),
        _native('/apex/com.android.runtime/lib64/bionic/libc.so', '0x5a2f0'),
        _native('$_apk/libcrash.so', '0x9999999'),
      ],
      'build_id': _soBuildId,
    };

    setUp(() {
      libs = '${root.path}/libs';
      put(
        'libs/armeabi-v7a/libcrash.so',
        fixture('libcrash32.so').readAsBytesSync(),
      );
      so = put(
        'libs/arm64-v8a/libcrash.so',
        fixture('libcrash.so').readAsBytesSync(),
      );
      run.answers['llvm-symbolizer'] = (_) =>
          result(fixture('llvm_symbolizer.json').readAsStringSync());
    });

    test('runs llvm-symbolizer on the .so of its build ID, looking up the '
        'call before each return address', () async {
      final outcome = await symbolizer(nativeLibs: libs).symbolize(crash);

      expect(run.calls.single.first, contains('/ndk/28.2.13676358/'));
      expect(run.calls.single.sublist(1), [
        '--output-style=JSON',
        '--obj=${so.path}',
        // Frame 0 faulted there; the others return after their call.
        '0x43f0',
        '0x440b',
        '0x9999998',
      ]);
      outcome as Symbolicated;
      expect(
        outcome.frames.map(
          (f) => (f['symbol'], f['line'], f['offset'], f['in_app']),
        ),
        [
          ('store', 4, '0x43f0', true),
          ('write_target', 8, '0x43f0', true),
          ('crash_now', 13, '0x440c', true),
          (null, null, '0x5a2f0', false),
          (null, null, '0x9999999', true),
        ],
      );
      expect(outcome.frames.first['module'], '$_apk/libcrash.so');
      expect(
        outcome.stackTrace.split('\n').first,
        '#00 0x43f0 libcrash.so store (/tmp/sbc-sym/native/crash.c:4:11)',
      );
      expect(outcome.stackTrace.split('\n')[3], '#03 0x5a2f0 libc.so');
      expect(
        outcome.fingerprint,
        contractHash('signal', 'SIGSEGV', [
          'libcrash.so#store',
          'libcrash.so#write_target',
          'libcrash.so#crash_now',
          'libcrash.so+0x9999999',
        ]),
      );
      expect(outcome.title, 'libcrash.so - store');
    });

    test('adds the vaddr of the first PT_LOAD to each offset', () async {
      final moved = put(
        'moved/libcrash.so',
        elf('ab' * 20, firstLoad: 0x10000),
      );
      await symbolizer(
        nativeLibs: '${root.path}/moved',
      ).symbolize({...crash, 'build_id': 'ab' * 20});
      expect(run.calls.single.sublist(2), [
        '--obj=${moved.path}',
        '0x143f0',
        '0x1440b',
        '0x99a9998',
      ]);
    });

    test(
      'drops an arm64 frame 1 that repeats the function of frame 0',
      () async {
        run.answers['llvm-symbolizer'] = (_) =>
            result(fixture('llvm_symbolizer_lr.json').readAsStringSync());
        final lr = {
          ...crash,
          'frames': [
            _native('$_apk/libcrash.so', '0x43f0'),
            // The link register: inside write_target, after its call.
            _native('$_apk/libcrash.so', '0x43f4'),
            _native('$_apk/libcrash.so', '0x440c'),
          ],
        };
        final arm64 =
            await symbolizer(nativeLibs: libs).symbolize(lr) as Symbolicated;
        expect(run.calls.last.sublist(3), ['0x43f0', '0x43f3', '0x440b']);
        expect(arm64.frames.map((f) => (f['symbol'], f['offset'])), [
          ('store', '0x43f0'),
          ('write_target', '0x43f0'),
          ('crash_now', '0x440c'),
        ]);

        // Not on 32-bit ARM, where the unwinder does not report it.
        final arm =
            await symbolizer(nativeLibs: libs).symbolize({
                  ...lr,
                  'build_id': '1d1961820afaae0b49b29a5cbad32c0dfa6da7da',
                })
                as Symbolicated;
        expect(arm.frames, hasLength(5));
      },
    );

    test('reads the .so.sym and .so.dbg files of AGP too', () async {
      for (final suffix in ['sym', 'dbg']) {
        final debug = '${so.path}.$suffix';
        so.renameSync(debug);
        final outcome = await symbolizer(nativeLibs: libs).symbolize(crash);
        expect(outcome, isA<Symbolicated>());
        expect(run.calls.last[2], '--obj=$debug');
        File(debug).renameSync(so.path);
      }
    });

    test(
      'symbolicates other modules with the file of that name next to it',
      () async {
        final other = put('libs/arm64-v8a/libother.so', elf('aa' * 20));
        put('libs/armeabi-v7a/libother.so', elf('bb' * 20));
        // Not next to the matched file: no proof it is of the same ABI.
        put('libs/x86_64/libthird.so', elf('cc' * 20));
        run.answers['llvm-symbolizer'] = (args) =>
            args.contains('--obj=${other.path}')
            ? result(_llvm('other_fn'))
            : result(fixture('llvm_symbolizer.json').readAsStringSync());
        final outcome =
            await symbolizer(nativeLibs: libs).symbolize({
                  ...crash,
                  'frames': [
                    ...crash['frames']! as List,
                    _native('$_apk/libother.so', '0x10'),
                    _native('$_apk/libthird.so', '0x20'),
                  ],
                })
                as Symbolicated;
        expect(run.calls.map((c) => c[2]), [
          '--obj=${so.path}',
          '--obj=${other.path}',
        ]);
        expect(outcome.frames.map((f) => f['symbol']), [
          'store',
          'write_target',
          'crash_now',
          null,
          null,
          'other_fn',
          null,
        ]);
      },
    );

    test(
      'without a build ID, finds the .so by name in the ABI it ran',
      () async {
        final arm64 = put(
          'libs/arm64-v8a/libnoid.so',
          fixture('libnoid.so').readAsBytesSync(),
        );
        put(
          'libs/armeabi-v7a/libnoid.so',
          fixture('libnoid.so').readAsBytesSync(),
        );
        run.answers['llvm-symbolizer'] = (_) => result(_llvm('crash_now'));
        final outcome = await symbolizer(nativeLibs: libs).symbolize({
          ...crash,
          'build_id': null,
          'frames': [_native('$_apk/libnoid.so', '0x10')],
        });
        expect(run.calls.single[2], '--obj=${arm64.path}');
        expect((outcome as Symbolicated).frames.single['symbol'], 'crash_now');

        // Neither ABI directory is the one it ran from: no guess.
        final unknown = await symbolizer(nativeLibs: libs).symbolize({
          ...crash,
          'build_id': null,
          'frames': [
            _native(
              '/data/app/~~x==/com.example.shop-1==/lib/x86/libnoid.so',
              '0x10',
            ),
          ],
        });
        expect(
          (unknown as Skipped).reason,
          'no .so file named as a module of its frames in $libs',
        );
      },
    );

    test('cuts a title longer than 200 characters', () async {
      run.answers['llvm-symbolizer'] = (_) => result(_llvm('f' * 300));
      final outcome =
          await symbolizer(nativeLibs: libs).symbolize({
                ...crash,
                'frames': [_native('$_apk/libcrash.so', '0x43f0')],
              })
              as Symbolicated;
      expect(outcome.title, hasLength(200));
      expect(outcome.title, startsWith('libcrash.so - fff'));
    });

    test(
      'is skipped without the .so, llvm-symbolizer or frames in it',
      () async {
        expect(
          (await symbolizer().symbolize(crash) as Skipped).reason,
          contains('--native-libs'),
        );
        expect(
          (await symbolizer(
                    nativeLibs: libs,
                  ).symbolize({...crash, 'build_id': 'beef'})
                  as Skipped)
              .reason,
          'no .so file with build ID beef in $libs',
        );
        expect(
          (await symbolizer(
                    nativeLibs: libs,
                    environment: const {},
                  ).symbolize(crash)
                  as Skipped)
              .reason,
          missingToolHints['llvm-symbolizer'],
        );
        expect(
          (await symbolizer(nativeLibs: libs).symbolize({
                    ...crash,
                    'frames': [_native('$_apk/libother.so', '0x10')],
                  })
                  as Skipped)
              .reason,
          'no frame in libcrash.so',
        );
        expect(run.calls, isEmpty);
      },
    );

    test('fails when llvm-symbolizer cannot read the file', () async {
      run.answers['llvm-symbolizer'] = (_) => result(
        fixture('llvm_symbolizer_missing.json').readAsStringSync(),
        exitCode: 1,
      );
      final outcome = await symbolizer(nativeLibs: libs).symbolize(crash);
      expect((outcome as Failed).reason, contains('No such file or directory'));

      run.answers['llvm-symbolizer'] = (_) =>
          result(fixture('llvm_symbolizer_missing.json').readAsStringSync());
      final short = await symbolizer(nativeLibs: libs).symbolize(crash);
      expect((short as Failed).reason, contains('1 results for 3 addresses'));

      run.answers['llvm-symbolizer'] = (_) => result('[{}, {}, {}]');
      final none = await symbolizer(nativeLibs: libs).symbolize(crash);
      expect(
        (none as Failed).reason,
        startsWith('llvm-symbolizer found no symbol'),
      );
    });
  });

  group('iOS native', () {
    late String dsym;
    late File dwarf;
    final crash = {
      'id': 'c4',
      'kind': 'nsexception',
      'platform': 'ios',
      'exception_type': 'NSInvalidArgumentException',
      'message': 'unrecognized selector',
      'stack_trace': '…',
      'frames': [
        _native('$_ipa/Runner', '0x10'),
        _native('$_ipa/Runner', '0x2f40'),
        _native('/usr/lib/system/libdyld.dylib', '0x1a2b'),
        _native('$_ipa/Runner', '0x99'),
        _native('$_ipa/Runner', '0x4abc'),
      ],
      'build_id': _uuidArm64,
    };

    setUp(() {
      dsym = '${root.path}/dsyms';
      dwarf = put(
        'dsyms/Runner.app.dSYM/Contents/Resources/DWARF/Runner',
        fat([
          (x8664, machO(x8664, _uuidX86)),
          (arm64, machO(arm64, _uuidArm64)),
        ]),
      );
      run.answers['atos'] = (_) =>
          result(fixture('atos.txt').readAsStringSync());
    });

    test('runs atos on the slice of its UUID', () async {
      final outcome = await symbolizer(
        dsym: dsym,
        os: 'macos',
      ).symbolize(crash);

      expect(run.calls.single.sublist(1), [
        '-o',
        dwarf.path,
        '-arch',
        'arm64',
        '-l',
        '0x100000000',
        // An NSException's frames are all return addresses.
        '0x10000000f',
        '0x100002f3f',
        '0x100000098',
        '0x100004abb',
      ]);
      outcome as Symbolicated;
      expect(outcome.frames.map((f) => (f['symbol'], f['file'], f['line'])), [
        ('-[CartViewController checkout]', 'CartViewController.m', 42),
        ('CartStore.load()', 'CartStore.swift', 17),
        (null, null, null),
        ('main', null, null),
        (null, null, null),
      ]);
      expect(
        outcome.fingerprint,
        contractHash('nsexception', 'NSInvalidArgumentException', [
          'Runner#-[CartViewController checkout]',
          'Runner#CartStore.load()',
          'Runner#main',
          'Runner+0x4abc',
        ]),
      );
    });

    test('looks up the faulting address of a signal as it is, and drops a '
        'frame 1 in the same function', () async {
      run.answers['atos'] = (_) => result(
        '-[Cart load] (in Runner) (Cart.m:3)\n'
        '-[Cart load] (in Runner) (Cart.m:5)\n'
        'main (in Runner) (main.m:9)\n',
      );
      final outcome =
          await symbolizer(dsym: dsym, os: 'macos').symbolize({
                ...crash,
                'kind': 'signal',
                'exception_type': 'SIGSEGV',
                'frames': [
                  _native('$_ipa/Runner', '0x10'),
                  _native('$_ipa/Runner', '0x14'),
                  _native('$_ipa/Runner', '0x99'),
                ],
              })
              as Symbolicated;
      expect(run.calls.single.sublist(7), [
        '0x100000010',
        '0x100000013',
        '0x100000098',
      ]);
      expect(outcome.frames.map((f) => f['line']), [3, 9]);
    });

    test('symbolicates other frameworks with the dSYM of that name', () async {
      final app = put(
        'dsyms/App.framework.dSYM/Contents/Resources/DWARF/App',
        fat([
          (x8664, machO(x8664, 'dd' * 16)),
          (arm64, machO(arm64, 'ee' * 16)),
        ]),
      );
      run.answers['atos'] = (args) => args[1] == app.path
          ? result('CartPage.build (in App) + 4\n')
          : result(fixture('atos.txt').readAsStringSync());
      final outcome =
          await symbolizer(dsym: dsym, os: 'macos').symbolize({
                ...crash,
                'frames': [
                  ...crash['frames']! as List,
                  _native('$_ipa/Frameworks/App.framework/App', '0x40'),
                ],
              })
              as Symbolicated;
      expect(run.calls.last.sublist(1), [
        '-o',
        app.path,
        '-arch',
        'arm64',
        '-l',
        '0x100000000',
        '0x10000003f',
      ]);
      expect(outcome.frames.last['symbol'], 'CartPage.build');
    });

    test('is skipped off macOS and without the dSYM', () async {
      final linux = await symbolizer(dsym: dsym).symbolize(crash);
      expect((linux as Skipped).reason, missingToolHints['atos']);
      final missing = await symbolizer(
        dsym: dsym,
        os: 'macos',
      ).symbolize({...crash, 'build_id': _uuidX86.replaceAll('a', 'b')});
      expect((missing as Skipped).reason, startsWith('no dSYM with build ID'));
    });
  });

  test('skips kinds that have nothing to symbolicate', () async {
    final outcome = await symbolizer(
      mapping: fixture('mapping.txt').path,
    ).symbolize({'id': 'c5', 'kind': 'jvm', 'platform': 'ios'});
    expect(
      (outcome as Skipped).reason,
      'nothing symbolicates jvm crashes on ios',
    );
  });

  test('throws when a tool cannot start, for the caller to count', () async {
    final outcome = symbolizer(mapping: fixture('mapping.txt').path).symbolize({
      'id': 'c6',
      'kind': 'jvm',
      'platform': 'android',
      'app_version': '1.4.0',
      'app_build': '37',
      'stack_trace': 'x',
    });
    await expectLater(outcome, throwsA(isA<ProcessException>()));
  });
}

Map<String, Object?> _native(String module, String offset) => {
  'symbol': null,
  'file': null,
  'line': null,
  'column': null,
  'package': null,
  'module': module,
  'address': null,
  'offset': offset,
  'in_app': false,
};

// llvm-symbolizer's JSON for one address in [function], without line info.
String _llvm(String function) =>
    '[{"Address":"0x10","ModuleName":"lib.so","Symbol":[{"Column":0,'
    '"Discriminator":0,"FileName":"","FunctionName":"$function","Line":0,'
    '"StartAddress":"0x0","StartFileName":"","StartLine":0}]}]';
