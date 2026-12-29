import 'dart:math';

/// A random (version 4) UUID in lowercase, the form of every id in
/// docs/contract.md section 1.
String uuidV4(Random random) {
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

/// [value] as `app.revision` (docs/contract.md section 2.1): null unless it
/// is a string of 1 to 64 characters. Empty is what `String.fromEnvironment`
/// gives a build without the define; a longer one names no commit, and
/// ingest would refuse the whole batch for it.
String? appRevision(Object? value) =>
    value is String && value.isNotEmpty && value.length <= 64 ? value : null;

/// [time] in ISO 8601 with its offset, `2026-12-11T09:30:00.123-03:00`, or
/// with `Z` in UTC: the `at` of every item.
///
/// `DateTime.toIso8601String` leaves the offset out of a local time, which
/// the database would then read in its own time zone.
String isoTimestamp(DateTime time) {
  if (time.isUtc) return time.toIso8601String();
  final offset = time.timeZoneOffset;
  final minutes = offset.inMinutes.abs();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${time.toIso8601String()}${offset.isNegative ? '-' : '+'}'
      '${two(minutes ~/ 60)}:${two(minutes % 60)}';
}
