import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/performance/app_start.dart';
import 'package:supabase_crashlytics/src/performance/trace.dart';

// One test per process: the trace is recorded once per process. The module
// passes the binding's first frame, which flutter_test never rasterizes.
void main() {
  test('records cold_start once, to the first rasterized frame', () async {
    final traces = <Map<String, Object?>>[];
    final startedAt = DateTime.utc(2026, 12, 11, 12);
    var clock = startedAt.add(const Duration(milliseconds: 300));
    final recorder = TraceRecorder(
      now: () => clock,
      sink: (trace) async => traces.add(trace),
    );
    final firstFrame = Completer<void>();

    final recording = recordAppStart(recorder, startedAt, firstFrame.future);
    await pumpEventQueue();
    expect(traces, isEmpty);
    clock = startedAt.add(const Duration(milliseconds: 850));
    firstFrame.complete();
    await recording;
    await recordAppStart(recorder, startedAt, Future.value());

    expect(traces, [
      {
        'kind': 'app_start',
        'name': 'cold_start',
        'at': '2026-12-11T12:00:00.000Z',
        'duration_ms': 850.0,
        'attributes': <String, String>{},
        'metrics': <String, num>{},
      },
    ]);
  });
}
