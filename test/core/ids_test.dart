import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/core/ids.dart';

void main() {
  test('uuidV4 makes distinct version 4 UUIDs', () {
    final random = Random(1);
    final ids = {for (var i = 0; i < 1000; i++) uuidV4(random)};

    expect(ids, hasLength(1000));
    for (final id in ids) {
      expect(
        id,
        matches(
          RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ),
        ),
      );
    }
  });

  test('isoTimestamp keeps UTC as Z', () {
    expect(
      isoTimestamp(DateTime.utc(2026, 12, 11, 9, 30, 0, 123)),
      '2026-12-11T09:30:00.123Z',
    );
  });

  test('isoTimestamp gives a local time its offset', () {
    final local = DateTime(2026, 12, 11, 9, 30, 0, 123);
    final text = isoTimestamp(local);

    expect(text, startsWith('2026-12-11T09:30:00.123'));
    expect(text, matches(RegExp(r'([+-]\d\d:\d\d|Z)$')));
    expect(DateTime.parse(text).isAtSameMomentAs(local), isTrue);
  });
}
