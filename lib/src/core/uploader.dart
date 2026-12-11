import 'dart:math';

import 'queue.dart';

/// The most items in one ingest call.
const maxItemsPerCall = 500;

/// The most bytes in one ingest call, the batch around the items included.
const maxBytesPerCall = 900 * 1024;

/// How long to wait before retry number [failures] (1 for the first): 5
/// seconds doubling up to 10 minutes, then ±20% so that devices that failed
/// together do not retry together.
Duration backoffDelay(int failures, Random random) {
  final seconds = min(5 * pow(2, min(failures - 1, 8)), 600);
  return const Duration(seconds: 1) *
      (seconds * (0.8 + 0.4 * random.nextDouble()));
}

/// [entries] split into ingest calls of at most [maxItemsPerCall] items and
/// [maxBytesPerCall] bytes, each batch's [envelopeBytes] included, in order.
List<List<QueuedItem>> splitIntoCalls(
  List<QueuedItem> entries,
  int envelopeBytes,
) {
  final calls = <List<QueuedItem>>[];
  var call = <QueuedItem>[];
  var bytes = envelopeBytes;
  for (final entry in entries) {
    // The comma before every item but the first.
    final added = entry.bytes + (call.isEmpty ? 0 : 1);
    if (call.isNotEmpty &&
        (call.length == maxItemsPerCall || bytes + added > maxBytesPerCall)) {
      calls.add(call);
      call = <QueuedItem>[];
      bytes = envelopeBytes;
    }
    bytes += entry.bytes + (call.isEmpty ? 0 : 1);
    call.add(entry);
  }
  if (call.isNotEmpty) calls.add(call);
  return calls;
}

/// [value] with every string in it, map keys included, made storable by
/// Postgres: U+0000 and unpaired surrogates become U+FFFD.
///
/// jsonb refuses both (`22P05`, `22P02`), and one such character would make
/// every retry of its call fail.
Object? sanitizeJson(Object? value) => switch (value) {
  final String text => _sanitize(text),
  final Map<Object?, Object?> map => <String, Object?>{
    for (final MapEntry(:key, :value) in map.entries)
      _sanitize(key! as String): sanitizeJson(value),
  },
  final List<Object?> list => [for (final item in list) sanitizeJson(item)],
  _ => value,
};

String _sanitize(String text) {
  StringBuffer? out;
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    final lead = unit & 0xfc00 == 0xd800;
    if (lead &&
        i + 1 < text.length &&
        text.codeUnitAt(i + 1) & 0xfc00 == 0xdc00) {
      out
        ?..writeCharCode(unit)
        ..writeCharCode(text.codeUnitAt(i + 1));
      i++;
    } else if (unit == 0 || lead || unit & 0xfc00 == 0xdc00) {
      (out ??= StringBuffer(text.substring(0, i))).writeCharCode(0xfffd);
    } else {
      out?.writeCharCode(unit);
    }
  }
  return out?.toString() ?? text;
}
