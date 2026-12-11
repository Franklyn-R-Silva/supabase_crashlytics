import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/core/uploader.dart';
import 'package:supabase_crashlytics/src/crash/crash_item.dart';

void main() {
  group('cutUtf8', () {
    test('keeps a text that fits', () {
      expect(cutUtf8('abc', 3), 'abc');
      expect(cutUtf8('é' * 10, 20), 'é' * 10);
    });

    test('cuts on bytes, never inside a character', () {
      expect(cutUtf8('a' * 10, 4), 'aaaa');
      expect(cutUtf8('é' * 10, 5), 'éé');
      expect(cutUtf8('€' * 10, 7), '€€');
      expect(cutUtf8('😀' * 10, 7), '😀');
      final cut = cutUtf8('a${'😀' * 2000}', 4096);
      expect(utf8.encode(cut), hasLength(4093));
      expect(cut.runes.last, 0x1f600);
    });
  });

  group('U+0000 and lone surrogates, sent as U+FFFD', () {
    // An exception that quotes a binary response body.
    final binary = 'Unexpected response: ${'\u0000\u0001PNG' * 40000}';

    int sentBytes(Map<String, Object?> item, String field) {
      final sent = sanitizeJson(item)! as Map<String, Object?>;
      return utf8.encode(sent[field]! as String).length;
    }

    test('count as its 3 bytes, so a cut field fits once sent', () {
      final item = crashFields(
        kind: 'dart',
        fatal: false,
        exceptionType: 'Exception',
        message: binary,
        reason: binary,
        stackTrace: binary,
      );
      expect(sentBytes(item, 'message'), lessThanOrEqualTo(4096));
      expect(sentBytes(item, 'reason'), lessThanOrEqualTo(4096));
      expect(sentBytes(item, 'stack_trace'), lessThanOrEqualTo(131072));
    });

    test('a lone surrogate counts as 3 bytes too', () {
      final item = crashFields(
        kind: 'dart',
        fatal: false,
        exceptionType: 'E',
        message: '\ud800' * 3000,
      );
      expect(sentBytes(item, 'message'), 4095);
    });

    test('cutUtf8 counts them as 3 bytes', () {
      expect(cutUtf8('\u0000' * 10, 7), '\u0000\u0000');
      expect(cutUtf8('a\u0000b' * 10, 9), 'a\u0000ba\u0000');
    });
  });

  test('crashKeys keeps what the contract allows', () {
    expect(
      crashKeys({
        'text': 'x' * 2000,
        'int': 3,
        'double': 1.5,
        'bool': true,
        'null': null,
        'list': const [1],
        'map': const {'a': 1},
        'nan': double.nan,
        'infinite': double.infinity,
        'tiny': 1e-320,
        'zero': 0,
        'smallest': -1e-307,
        'largest': 1e308,
        'big int': 9007199254740993,
        'k' * 64: 'longest key',
        'k' * 65: 'too long',
      }),
      {
        'text': 'x' * 1024,
        'int': 3,
        'double': 1.5,
        'bool': true,
        // What the server cannot store as a double goes as text.
        'nan': 'NaN',
        'infinite': 'Infinity',
        'tiny': '1e-320',
        'zero': 0,
        'smallest': -1e-307,
        'largest': 1e308,
        'big int': 9007199254740993,
        'k' * 64: 'longest key',
      },
    );
  });

  test('crashLogs keeps the last valid entries, cut', () {
    expect(
      crashLogs([
        {'at': '2025-12-11T13:19:58Z', 'message': 'kept'},
        {'at': '2025-12-11T13:19:58', 'message': 'no offset'},
        {'at': 'yesterday', 'message': 'not a time'},
        {'message': 'no at'},
        {'at': '2025-12-11T13:19:58.123456-03:00', 'message': 3},
        'not a map',
        {'at': '2025-12-11T13:19:58.123456-03:00', 'message': 'y' * 2000},
      ]),
      [
        {'at': '2025-12-11T13:19:58Z', 'message': 'kept'},
        {'at': '2025-12-11T13:19:58.123456-03:00', 'message': 'y' * 1024},
      ],
    );
  });

  test('crashFields cuts the exception type to 1024 characters before the '
      'fingerprint', () {
    Map<String, Object?> fields(String type) =>
        crashFields(kind: 'dart', fatal: true, exceptionType: type);

    expect(fields('E' * 1024)['exception_type'], 'E' * 1024);
    expect(fields('E' * 1025)['exception_type'], 'E' * 1024);
    expect(fields('😀' * 1025)['exception_type'], '😀' * 1024);
    expect(
      fields('E' * 1025)['fingerprint'],
      fields('E' * 1024)['fingerprint'],
      reason: 'symbolize reads the cut type back and must get the same hash',
    );
  });

  test('crashFields drops a build_id over 128 characters', () {
    String? buildId(String id) =>
        crashFields(
              kind: 'signal',
              fatal: true,
              exceptionType: 'E',
              buildId: id,
            )['build_id']
            as String?;

    expect(buildId('a' * 128), 'a' * 128);
    expect(buildId('a' * 129), isNull);
  });

  test('crashFields marks the frames and computes the fingerprint', () {
    final fields = crashFields(
      kind: 'dart',
      fatal: false,
      exceptionType: 'StateError',
      message: 'Bad state: No element',
      reason: 'r' * 5000,
    );
    expect(fields['reason'], 'r' * 4096);
    expect(fields['frames'], isEmpty);
    expect(fields['title'], 'StateError');
    expect(fields['subtitle'], 'StateError: Bad state: No element');
    expect(fields['fingerprint'], matches(RegExp(r'^[0-9a-f]{64}$')));
    expect(fields['keys'], isEmpty);
    expect(fields['logs'], isEmpty);
    expect(fields['app'], isNull);
    expect(fields['obfuscated'], false);
  });
}
