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
      expect(result.id, '9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d');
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
        'message': 'SEGV_MAPERR at 0x0000000000000010',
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
        'subtitle': 'SIGSEGV: SEGV_MAPERR at 0x0000000000000010',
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
      // JVM frames have no Dart package: none is in-app, the first 5 count.
      expect(
        item['fingerprint'],
        sha(
          'jvm\njava.lang.IllegalStateException\n'
          'CartRepository.kt#com.example.shop.CartRepository.first\n'
          'MainActivity.kt#com.example.shop.MainActivity.onCreate\n'
          'Activity.java#android.app.Activity.performCreate\n'
          'Activity.java#android.app.Activity.performCreate\n'
          'Instrumentation.java#android.app.Instrumentation.callActivityOnCreate',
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
        'in_app': false,
      });
    });

    test('anr', () {
      final item = convertNativeReport(fixture('native_anr.json')).item!;
      expect(item.keys.toSet(), crashItemKeys);
      expect(item['kind'], 'anr');
      expect(item['exception_type'], 'ANR');
      expect(item['at'], '2025-12-11T13:30:00.456Z');
      expect(item['user_id'], isNull);
      expect(item['title'], 'java.lang.Thread.sleep');
      expect(
        item['fingerprint'],
        sha(
          'anr\nANR\n#java.lang.Thread.sleep\n'
          'Thread.java#java.lang.Thread.sleep\n'
          'CartRepository.kt#com.example.shop.CartRepository.loadBlocking\n'
          'MainActivity.kt#com.example.shop.MainActivity.onResume\n'
          'Instrumentation.java#'
          'android.app.Instrumentation.callActivityOnResume',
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
    test('as in the contract: module names, not paths', () {
      final item = convert({
        ...report('native_signal.json'),
        'frames': [
          {
            'module': 'libapp.so',
            'address': '0x7a3c1e26d7',
            'offset': '0x1e26d7',
            'symbol': null,
            'file': null,
            'line': null,
          },
        ],
        'images': [
          {'name': 'libc.so', 'base': '0x1', 'build_id': 'aa'},
          {'name': 'libapp.so', 'base': '0x7a3c000000', 'build_id': 'c0ffee'},
        ],
      });
      expect(item['obfuscated'], true);
      expect(item['build_id'], 'c0ffee');
      expect(item['title'], 'libapp.so - 0x1e26d7');
    });

    test('a native crash whose frames all have symbols is not obfuscated', () {
      final item = convert({
        ...report('native_signal.json'),
        'frames': [
          {'module': 'libshop.so', 'offset': '0x10', 'symbol': 'crash_now'},
        ],
        'images': [
          {'name': 'libshop.so', 'base': '0x0', 'build_id': 'beef'},
        ],
      });
      expect(item['obfuscated'], false);
      expect(item['build_id'], 'beef');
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
    test('a report without metadata has no user, session, keys nor app', () {
      final item = convert({...report('native_jvm.json'), 'metadata': null});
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
        'stack_trace': 'a' * 200000,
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
          'app': {'version': 'v' * 300, 'build': 37, 'package': 'p'},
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

  group('a malformed report gives an error and no item', () {
    final valid = report('native_signal.json');
    const id = '9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d';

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
        expect(result.id, id, reason: 'the file can still be deleted');
      });
    }

    test('an id that is not a UUID', () {
      final result = convertNativeReport(jsonEncode({...valid, 'id': '../x'}));
      expect(result.item, isNull);
      expect(result.error, 'id');
      expect(result.id, isNull);
    });

    test('not JSON: the id is still found when it is there', () {
      final text = fixture('native_signal.json');
      final cut = convertNativeReport(text.substring(0, text.length ~/ 2));
      expect(cut.error, 'not JSON');
      expect(cut.id, id);
      final garbage = convertNativeReport('\u0000garbage');
      expect(garbage.error, 'not JSON');
      expect(garbage.id, isNull);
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
      expect(results[1].id, 'e1d2c3b4-a5f6-4789-8abc-def012345678');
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
