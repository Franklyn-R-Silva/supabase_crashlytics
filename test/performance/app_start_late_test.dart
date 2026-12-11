import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/performance/app_start.dart';
import 'package:supabase_crashlytics/src/performance/trace.dart';

// A process of its own: the trace is recorded once per process.
void main() {
  test('a first frame drawn before initialize records nothing', () async {
    final prints = <String>[];
    debugPrint = (message, {wrapWidth}) => prints.add(message!);
    addTearDown(() => debugPrint = debugPrintThrottled);
    final traces = <Map<String, Object?>>[];
    final recorder = TraceRecorder(
      now: DateTime.now,
      sink: (trace) async => traces.add(trace),
    );

    await recordAppStart(
      recorder,
      DateTime.now(),
      null,
      leftForeground: () => false,
    );
    // Not even a later initialize: the cold start is gone.
    await recordAppStart(
      recorder,
      DateTime.now(),
      Future.value(),
      leftForeground: () => false,
    );

    expect(traces, isEmpty);
    expect(prints, [
      'supabase_crashlytics: no app start trace: the first frame was drawn '
          'before initialize. Initialize before runApp to measure it.',
    ]);
  });
}
