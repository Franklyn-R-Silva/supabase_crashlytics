import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/crash/native_report.dart';

String fixture(String name) =>
    File('test/fixtures/crash/$name').readAsStringSync();

Map<String, Object?> report(String name) =>
    jsonDecode(fixture(name)) as Map<String, Object?>;

Map<String, Object?> convert(Map<String, Object?> json) =>
    convertNativeReport(jsonEncode(json)).item!;

String sha(String text) => sha256.convert(utf8.encode(text)).toString();

const crashItemKeys = {
  'type', 'id', 'session_id', 'at', 'user_id', 'fatal', 'kind', //
  'exception_type', 'message', 'reason', 'stack_trace', 'frames',
  'fingerprint', 'title', 'subtitle', 'obfuscated', 'build_id', 'keys',
  'logs', 'app',
};

void main() {
  group('a report of each kind converts to the crash item', () {
    test('signal', () {
      final json = report('native_signal.json');
      final result = convertNativeReport(fixture('native_signal.json'));
      expect(result.error, isNull);
      final frames = json['frames']! as List<Object?>;
      expect(result.item, {
        'type': 'crash',
        'id': '9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d',
        'session_id': '5e6f7a8b-9c0d-4e1f-a2b3-c4d5e6f7a8b9',
        'at': '2025-12-11T13:20:00.123Z',
        'user_id': 'u-7',
        'fatal': true,
        'kind': 'signal',
        'exception_type': 'SIGSEGV',
        'message': 'SEGV_MAPERR at 0x10',
        'reason': null,
        'stack_trace': json['stack_trace'],
        'frames': [
          for (final (index, frame) in frames.indexed)
            {
              ...frame! as Map<String, Object?>,
              'column': null,
              'package': null,
              // libshop_native.so twice and libapp.so; not libflutter.so
              // nor libc.so.
              'in_app': index < 3,
            },
        ],
        'fingerprint':
            '21362a62e0e8694560b870aa24c5bf174ac1acf388e5b364ba799c967c79bf0e',
        'title': 'libshop_native.so - 0x1e26d7',
        'subtitle': 'SIGSEGV: SEGV_MAPERR at 0x10',
        'obfuscated': true,
        'build_id': 'c0ffee5a1b2c3d4e5f60718293a4b5c6d7e8f901',
        'keys': {'screen': 'scanner'},
        'logs': [
          {'at': '2025-12-11T13:19:59.900Z', 'message': 'started scan'},
        ],
        'app': {
          'version': '1.3.2',
          'build': '35',
          'package': 'com.example.shop',
        },
      });
    });

    test('jvm', () {
      final item = convertNativeReport(fixture('native_jvm.json')).item!;
      expect(item.keys.toSet(), crashItemKeys);
      expect(item['id'], '3f2b8c1e-5d4a-4e7b-9c1f-2a6d8e0b4c71');
      expect(item['kind'], 'jvm');
      expect(item['fatal'], true);
      expect(item['at'], '2025-12-11T13:20:00.123Z');
      expect(item['exception_type'], 'java.lang.IllegalStateException');
      expect(
        item['subtitle'],
        'java.lang.IllegalStateException: Cart is empty',
      );
      expect(item['user_id'], 'u-42');
      expect(item['session_id'], '0b7e6f52-2c1d-4a8b-9e3f-5d6c7b8a9f01');
      // The classes of metadata.app.package are in-app; android.* are not.
      expect(
        [for (final frame in item['frames']! as List) (frame as Map)['in_app']],
        [true, true, false, false, false, false, false, false, false],
      );
      expect(
        item['fingerprint'],
        sha(
          'jvm\njava.lang.IllegalStateException\n'
          'CartRepository.kt#com.example.shop.CartRepository.first\n'
          'MainActivity.kt#com.example.shop.MainActivity.onCreate',
        ),
      );
      expect(
        item['title'],
        'CartRepository.kt - com.example.shop.CartRepository.first',
      );
      expect(item['obfuscated'], false);
      expect(item['build_id'], isNull);
      expect(item['keys'], {'screen': 'cart', 'items': 0, 'premium': false});
      expect(item['logs'], [
        {'at': '2025-12-11T13:19:58.001Z', 'message': 'opened cart'},
        {'at': '2025-12-11T13:19:59.420Z', 'message': 'tapped checkout'},
      ]);
      expect(item['app'], {
        'version': '1.4.0',
        'build': '37',
        'package': 'com.example.shop',
      });
      expect(item['frames'], hasLength(9));
      expect((item['frames']! as List).first, {
        'symbol': 'com.example.shop.CartRepository.first',
        'file': 'CartRepository.kt',
        'line': 42,
        'column': null,
        'package': null,
        'module': null,
        'address': null,
        'offset': null,
        'in_app': true,
      });
    });

    test('anr', () {
      final item = convertNativeReport(fixture('native_anr.json')).item!;
      expect(item.keys.toSet(), crashItemKeys);
      expect(item['kind'], 'anr');
      expect(item['exception_type'], 'ANR');
      expect(item['at'], '2025-12-11T13:30:00.456Z');
      expect(item['user_id'], isNull);
      expect(
        item['title'],
        'CartRepository.kt - com.example.shop.CartRepository.loadBlocking',
      );
      expect(
        item['fingerprint'],
        sha(
          'anr\nANR\n'
          'CartRepository.kt#com.example.shop.CartRepository.loadBlocking\n'
          'MainActivity.kt#com.example.shop.MainActivity.onResume',
        ),
      );
      expect(item['obfuscated'], false);
      expect(item['build_id'], isNull);
      expect(item['keys'], isEmpty);
      expect(item['logs'], isEmpty);
    });

    test('nsexception', () {
      final item = convertNativeReport(
        fixture('native_nsexception.json'),
      ).item!;
      expect(item.keys.toSet(), crashItemKeys);
      expect(item['kind'], 'nsexception');
      expect(item['at'], '2025-12-11T13:40:00.789Z');
      final inApp = [
        for (final frame in item['frames']! as List) (frame as Map)['in_app'],
      ];
      // CoreFoundation, libobjc, CoreFoundation, Runner, App, Flutter, libdyld.
      expect(inApp, [false, false, false, true, true, false, false]);
      expect(
        item['fingerprint'],
        sha(
          'nsexception\nNSInvalidArgumentException\nRunner+0x24f3c\nApp+0x2a7d1c',
        ),
      );
      expect(item['title'], 'Runner - 0x24f3c');
      expect(
        item['subtitle'],
        'NSInvalidArgumentException: *** -[__NSArrayM insertObject:atIndex:]: '
        'object cannot be nil',
      );
      // The app's frames have no symbols: the symbolize command needs them.
      expect(item['obfuscated'], true);
      expect(item['build_id'], '4c6e8a0b2d4f46a8b0c2e4f6a8b0c2d4');
    });
  });

  group('obfuscated and build_id', () {
    // The fixture's metadata names com.example.shop.
    const libapp = '/data/app/~~x==/com.example.shop-y==/lib/arm64/libapp.so';

    test('the example of the contract', () {
      final item = convert({
        ...report('native_signal.json'),
        'frames': [
          {
            'module': libapp,
            'address': '0x7a3c1e26d7',
            'offset': '0x1e26d7',
            'symbol': null,
            'file': null,
            'line': null,
          },
        ],
        'images': [
          {
            'name': '/apex/com.android.runtime/lib64/bionic/libc.so',
            'base': '0x7d1f000000',
            'build_id': 'aa',
          },
          {'name': libapp, 'base': '0x7a3c000000', 'build_id': 'c0ffee'},
        ],
      });
      expect(item['obfuscated'], true);
      expect(item['build_id'], 'c0ffee');
      expect(item['title'], 'libapp.so - 0x1e26d7');
      expect(((item['frames']! as List).single as Map)['in_app'], true);
    });

    test('a native crash whose frames all have symbols is not obfuscated', () {
      for (final releaseBuild in [false, true]) {
        final result = convertNativeReport(
          jsonEncode({
            ...report('native_signal.json'),
            'frames': [
              {'module': libapp, 'offset': '0x10', 'symbol': 'crash_now'},
            ],
            'images': [
              {'name': libapp, 'base': '0x0', 'build_id': 'beef'},
            ],
          }),
          releaseBuild: releaseBuild,
        );
        expect(result.item!['obfuscated'], false);
        expect(result.item!['build_id'], 'beef');
      }
    });

    test('a module of another package under /data/ is not in-app', () {
      final item = convert({
        ...report('native_signal.json'),
        'frames': [
          {
            'module':
                '/data/app/~~x==/com.google.android.webview-y==/lib/'
                'arm64/libwebviewchromium.so',
            'offset': '0x10',
          },
          {'module': libapp, 'offset': '0x20'},
        ],
        'images': [
          {'name': libapp, 'base': '0x0', 'build_id': 'beef'},
        ],
      });
      final frames = item['frames']! as List;
      expect(
        [for (final frame in frames) (frame as Map)['in_app']],
        [false, true],
      );
      expect(item['title'], 'libapp.so - 0x20');
      expect(item['build_id'], 'beef');
    });

    test('a type, title or build ID over the server limits is cut or '
        'dropped', () {
      final item = convert({
        ...report('native_signal.json'),
        'exception_type': 'S' * 1025,
        'frames': [
          {'module': libapp, 'offset': '0x10', 'symbol': 'f' * 201},
        ],
        'images': [
          {'name': libapp, 'base': '0x0', 'build_id': 'b' * 129},
        ],
      });
      expect(item['exception_type'], 'S' * 1024);
      expect(item['title'], 'libapp.so - ${'f' * 188}');
      expect((item['title']! as String).length, 200);
      expect(item['build_id'], isNull);
    });

    test('jvm and anr reports are obfuscated when read by a release build', () {
      for (final name in ['native_jvm.json', 'native_anr.json']) {
        expect(
          convertNativeReport(fixture(name)).item!['obfuscated'],
          false,
          reason: name,
        );
        expect(
          convertNativeReport(
            fixture(name),
            releaseBuild: true,
          ).item!['obfuscated'],
          true,
          reason: name,
        );
      }
    });

    test('no in-app frame, or no image for it, gives no build_id', () {
      expect(
        convert({
          ...report('native_signal.json'),
          'frames': [
            {'module': 'libc.so', 'offset': '0x10', 'symbol': 'abort'},
          ],
        })['build_id'],
        isNull,
      );
      expect(
        convert({
          ...report('native_signal.json'),
          'images': <Object?>[],
        })['build_id'],
        isNull,
      );
    });
  });

  group('metadata', () {
    test('an ANR with empty metadata has no session, user nor app, and '
        "groups by the reader's app package", () {
      final item = convertNativeReport(
        fixture('native_anr_no_metadata.json'),
        appPackage: 'com.example.shop',
      ).item!;
      expect(item['session_id'], isNull);
      expect(item['user_id'], isNull);
      expect(item['app'], isNull);
      expect(item['keys'], isEmpty);
      expect(item['logs'], isEmpty);
      // So it groups with the same ANR reported with its metadata.
      expect(
        item['fingerprint'],
        convertNativeReport(fixture('native_anr.json')).item!['fingerprint'],
      );
    });

    test('an unknown app package marks like no package', () {
      final json = report('native_signal.json');
      final item = convert({
        ...json,
        'frames': [
          {
            'module':
                '/data/app/~~x==/com.google.android.webview-y==/lib/'
                'arm64/libwebviewchromium.so',
            'offset': '0x10',
          },
        ],
        'metadata': {
          ...json['metadata']! as Map<String, Object?>,
          'app': {'version': '1', 'build': '1', 'package': 'unknown'},
        },
      });
      // The broad rule: any module under /data/ is in-app.
      expect(((item['frames']! as List).single as Map)['in_app'], isTrue);
    });

    test("the report's app package wins over the reader's", () {
      final item = convertNativeReport(
        fixture('native_jvm.json'),
        appPackage: 'com.example.other',
      ).item!;
      expect(((item['frames']! as List).first as Map)['in_app'], true);
    });

    test('a report without metadata has no user, session, keys nor app', () {
      final item = convert({...report('native_jvm.json'), 'metadata': null});
      // Without app.package no JVM frame is in-app.
      expect(item['title'], startsWith('CartRepository.kt - '));
      expect([
        for (final frame in item['frames']! as List) (frame as Map)['in_app'],
      ], everyElement(false));
      expect(item['user_id'], isNull);
      expect(item['session_id'], isNull);
      expect(item['keys'], isEmpty);
      expect(item['logs'], isEmpty);
      expect(item['app'], isNull);
    });

    test('a session_id that is not a UUID is left out', () {
      final json = report('native_jvm.json');
      final item = convert({
        ...json,
        'metadata': {
          ...json['metadata']! as Map<String, Object?>,
          'session_id': 'not-a-uuid',
        },
      });
      expect(item['session_id'], isNull);
    });

    test('fields are cut to the limits of the contract', () {
      final json = report('native_jvm.json');
      final item = convert({
        ...json,
        'message': 'é' * 3000,
        'stack_trace': 'a' * (200 * 1024),
        'frames': [
          for (var i = 0; i < 300; i++) {'symbol': 'f$i', 'file': 'A.java'},
        ],
        'metadata': {
          'user_id': 'u' * 300,
          'keys': {
            'x' * 65: 'too long a key',
            'list': [1],
            for (var i = 0; i < 70; i++) 'k$i': i,
          },
          'logs': [
            for (var i = 0; i < 70; i++)
              {'at': '2025-12-11T13:19:58.001Z', 'message': 'm$i'},
          ],
          'app': {
            'version': 'v' * 300,
            'build': 37,
            'package': 'p',
            'revision': 'f' * 65,
          },
        },
      });
      expect(item['message'], 'é' * 2048);
      expect(utf8.encode(item['stack_trace']! as String), hasLength(131072));
      expect(item['frames'], hasLength(256));
      expect(item['user_id'], 'u' * 256);
      expect(item['keys'], {for (var i = 0; i < 64; i++) 'k$i': i});
      final logs = item['logs']! as List;
      expect(logs, hasLength(64));
      expect((logs.first as Map)['message'], 'm6');
      expect(item['app'], {
        'version': 'v' * 256,
        'build': null,
        'package': 'p',
      });
    });
  });

  test('the revision of the build that crashed is kept', () {
    final item = convert({
      ...report('native_signal.json'),
      'metadata': {
        'app': {'version': '1.4.0', 'revision': '0123abc'},
      },
    });
    expect(item['app'], {
      'version': '1.4.0',
      'build': null,
      'package': null,
      'revision': '0123abc',
    });
  });

  group('a malformed report gives an error and no item', () {
    final valid = report('native_signal.json');

    for (final (name, json, error) in [
      ('unknown v', {...valid, 'v': 2}, 'v'),
      ('no v', {...valid}..remove('v'), 'v'),
      ('unknown kind', {...valid, 'kind': 'dart'}, 'kind'),
      ('no fatal', {...valid}..remove('fatal'), 'fatal'),
      ('at_ms a string', {...valid, 'at_ms': '1765459200123'}, 'at_ms'),
      ('at_ms a fraction', {...valid, 'at_ms': 1.5}, 'at_ms'),
      ('at_ms out of range', {...valid, 'at_ms': 1e20}, 'at_ms'),
      (
        'no exception_type',
        {...valid}..remove('exception_type'),
        'exception_type',
      ),
      ('a message that is not text', {...valid, 'message': 3}, 'message'),
      ('stack_trace not text', {...valid, 'stack_trace': []}, 'stack_trace'),
      ('frames not a list', {...valid, 'frames': {}}, 'frames'),
      ('images not a list', {...valid, 'images': 'x'}, 'images'),
      ('metadata not an object', {...valid, 'metadata': []}, 'metadata'),
    ]) {
      test(name, () {
        final result = convertNativeReport(jsonEncode(json));
        expect(result.item, isNull);
        expect(result.error, error);
      });
    }

    test('an id that is not a UUID', () {
      final result = convertNativeReport(jsonEncode({...valid, 'id': '../x'}));
      expect(result.item, isNull);
      expect(result.error, 'id');
    });

    test('not JSON', () {
      final text = fixture('native_signal.json');
      final cut = convertNativeReport(text.substring(0, text.length ~/ 2));
      expect(cut.item, isNull);
      expect(cut.error, 'not JSON');
      expect(convertNativeReport('\u0000garbage').error, 'not JSON');
    });

    test('not an object', () {
      expect(convertNativeReport('[1]').error, 'not an object');
    });

    test('an infinite at_ms', () {
      final text = jsonEncode({
        ...valid,
        'at_ms': 0,
      }).replaceFirst('"at_ms":0', '"at_ms":1e400');
      expect(convertNativeReport(text).error, 'at_ms');
    });

    test('does not stop the next reports', () {
      final results = [
        fixture('native_jvm.json'),
        '{"v": 1, "id": "e1d2c3b4-a5f6-4789-8abc-def012345678"',
        fixture('native_anr.json'),
      ].map(convertNativeReport).toList();
      expect(
        [for (final result in results) result.item?['kind']],
        ['jvm', null, 'anr'],
      );
      expect(results[1].error, 'not JSON');
    });
  });

  test('never throws, even on mangled reports', () {
    final random = Random(7);
    for (final name in [
      'native_jvm.json',
      'native_anr.json',
      'native_signal.json',
      'native_nsexception.json',
    ]) {
      final source = fixture(name);
      for (var i = 0; i < 100; i++) {
        final chars = source.codeUnits.toList();
        for (var j = 0; j < 4; j++) {
          chars[random.nextInt(chars.length)] = random.nextInt(0x80);
        }
        final mangled = String.fromCharCodes(chars);
        expect(() => convertNativeReport(mangled), returnsNormally);
      }
    }
  });
}
