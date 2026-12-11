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
