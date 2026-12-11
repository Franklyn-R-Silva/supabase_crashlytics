import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/core/queue.dart';
import 'package:supabase_crashlytics/src/core/uploader.dart';

import '../support/harness.dart';

QueuedItem entry(int bytes) => QueuedItem(const {'type': 'event'}, '', bytes);

void main() {
  test('backoff doubles from 5 seconds up to 10 minutes', () {
    final random = FixedRandom(0.5);

    expect(
      [for (var n = 1; n <= 10; n++) backoffDelay(n, random).inSeconds],
      [5, 10, 20, 40, 80, 160, 320, 600, 600, 600],
    );
    expect(backoffDelay(1000, random), const Duration(minutes: 10));
  });

  test('backoff jitter stays within 20%', () {
    expect(backoffDelay(1, FixedRandom(0)), const Duration(seconds: 4));
    expect(
      backoffDelay(1, FixedRandom(0.999999)),
      allOf(
        greaterThan(const Duration(milliseconds: 5999)),
        lessThan(const Duration(seconds: 6)),
      ),
    );
    expect(backoffDelay(9, FixedRandom(0)), const Duration(minutes: 8));
    expect(
      backoffDelay(9, FixedRandom(0.999999)),
      lessThan(const Duration(minutes: 12)),
    );
  });

  test('calls hold at most 500 items, in order', () {
    final entries = [for (var i = 0; i < 1201; i++) entry(10)];

    final calls = splitIntoCalls(entries, 200);

    expect(calls.map((call) => call.length), [500, 500, 201]);
    expect(calls.expand((call) => call), orderedEquals(entries));
  });

  test('calls hold at most 900 KiB, the batch and commas included', () {
    const envelope = 1000;
    // Ten items fill a call to the byte: envelope + 10 items + 9 commas.
    const size = (maxBytesPerCall - envelope - 9) ~/ 10;
    final exact = [for (var i = 0; i < 10; i++) entry(size)];

    expect(splitIntoCalls(exact, envelope), hasLength(1));
    expect(
      splitIntoCalls([...exact, entry(1)], envelope).map((c) => c.length),
      [10, 1],
    );
    expect(
      splitIntoCalls([
        entry(size + 2),
        ...exact.skip(1),
      ], envelope).map((c) => c.length),
      [9, 1],
    );
  });

  test('an item larger than a call goes alone', () {
    expect(
      splitIntoCalls([
        entry(10),
        entry(maxBytesPerCall),
        entry(10),
      ], 100).map((c) => c.length),
      [1, 1, 1],
    );
    expect(splitIntoCalls(const [], 100), isEmpty);
  });

  group('sanitizeJson', () {
    const fffd = '\u{fffd}';
    final lead = String.fromCharCode(0xd83d);
    final trail = String.fromCharCode(0xde00);

    test('replaces U+0000 and unpaired surrogates in every string', () {
      expect(sanitizeJson('a\u0000b'), 'a${fffd}b');
      expect(sanitizeJson('${lead}x'), '${fffd}x');
      expect(sanitizeJson('x$trail'), 'x$fffd');
      expect(sanitizeJson('$trail$lead'), '$fffd$fffd');
      expect(sanitizeJson('😀\u0000😀'), '😀$fffd😀');
      expect(
        sanitizeJson({
          'k\u0000': [
            'x$lead',
            {
              'n': 1,
              'b': true,
              'z': null,
              'm': {trail: '\u0000'},
            },
          ],
        }),
        {
          'k$fffd': [
            'x$fffd',
            {
              'n': 1,
              'b': true,
              'z': null,
              'm': {fffd: fffd},
            },
          ],
        },
      );
    });

    test('leaves clean strings alone', () {
      const clean = 'stack 😀 trace ü';

      expect(sanitizeJson(clean), same(clean));
      expect(sanitizeJson(1.5), 1.5);
      expect(sanitizeJson(null), isNull);
    });
  });
}
