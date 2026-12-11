import 'dart:ui' show FrameTiming;

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/performance/frame_metrics.dart';
import 'package:supabase_crashlytics/src/performance/trace.dart';

/// A frame that took [buildMicros] to build and [rasterMicros] to rasterize.
FrameTiming frame(int buildMicros, [int rasterMicros = 0]) => FrameTiming(
  vsyncStart: 0,
  buildStart: 0,
  buildFinish: buildMicros,
  rasterStart: buildMicros,
  rasterFinish: buildMicros + rasterMicros,
  rasterFinishWallTime: buildMicros + rasterMicros,
);

void main() {
  group('classifyFrame', () {
    // build, raster, refresh rate, slow, frozen.
    const table = [
      // 60 Hz: a budget of 16.7 ms.
      (8000, 8000, 60.0, false, false),
      (10000, 6666, 60.0, false, false),
      (10000, 6667, 60.0, true, false),
      (17000, 0, 60.0, true, false),
      (700000, 0, 60.0, true, false),
      (600000, 100001, 60.0, true, true),
      // 120 Hz: a budget of 8.3 ms.
      (4000, 4000, 120.0, false, false),
      (4000, 4333, 120.0, false, false),
      (4000, 4334, 120.0, true, false),
      (16000, 0, 120.0, true, false),
      (700001, 0, 120.0, true, true),
      // An unknown rate counts as 60 Hz.
      (16000, 0, 0.0, false, false),
      (17000, 0, 0.0, true, false),
    ];
    for (final (build, raster, rate, slow, frozen) in table) {
      test('$build + $raster µs at $rate Hz', () {
        expect(classifyFrame(frame(build, raster), rate), (
          slow: slow,
          frozen: frozen,
        ));
      });
    }
  });

  group('ScreenTracker', () {
    late List<Map<String, Object?>> traces;
    late DateTime clock;
    late ScreenTracker tracker;

    setUp(() {
      traces = [];
      clock = DateTime.utc(2026, 12, 11, 12);
      tracker = ScreenTracker(
        TraceRecorder(
          now: () => clock,
          sink: (trace) async => traces.add(trace),
        ),
      );
    });

    void advance(int seconds) => clock = clock.add(Duration(seconds: seconds));

    test('records one screen trace when the route is left', () {
      tracker.routeChanged('/cart');
      advance(2);
      tracker.addTimings([frame(5000), frame(20000)], 60);
      tracker.addTimings([frame(800000), frame(9000)], 120);
      advance(1);

      expect(traces, isEmpty);
      tracker.routeChanged('/checkout');

      expect(traces, [
        {
          'kind': 'screen',
          'name': '/cart',
          'at': '2026-12-11T12:00:00.000Z',
          'duration_ms': 3000.0,
          'attributes': <String, String>{},
          'metrics': {'frames_total': 4, 'frames_slow': 3, 'frames_frozen': 1},
        },
      ]);
    });

    test('counts frames afresh for each route', () {
      tracker
        ..routeChanged('/a')
        ..addTimings([frame(20000)], 60)
        ..routeChanged('/b')
        ..addTimings([frame(1000)], 60)
        ..routeChanged('/c');

      expect(traces.map((trace) => trace['name']), ['/a', '/b']);
      expect(traces.map((trace) => trace['metrics']), [
        {'frames_total': 1, 'frames_slow': 1, 'frames_frozen': 0},
        {'frames_total': 1, 'frames_slow': 0, 'frames_frozen': 0},
      ]);
    });

    test('records nothing for an unnamed route', () {
      tracker
        ..addTimings([frame(20000)], 60)
        ..routeChanged(null)
        ..addTimings([frame(20000)], 60)
        ..lifecycleChanged(AppLifecycleState.paused)
        ..lifecycleChanged(AppLifecycleState.resumed)
        ..routeChanged('/a')
        ..routeChanged(null)
        ..addTimings([frame(20000)], 60)
        ..routeChanged('/b');

      expect(traces.map((trace) => trace['name']), ['/a']);
      expect(traces.single['metrics'], containsPair('frames_total', 0));
    });

    test('going to the background ends the stay; coming back starts one', () {
      tracker.routeChanged('/home');
      advance(5);
      tracker
        ..lifecycleChanged(AppLifecycleState.inactive)
        ..lifecycleChanged(AppLifecycleState.hidden);
      expect(traces.single['duration_ms'], 5000.0);

      advance(60);
      tracker
        ..lifecycleChanged(AppLifecycleState.paused)
        // A route change in the background starts nothing.
        ..routeChanged('/settings')
        ..addTimings([frame(1000)], 60)
        ..lifecycleChanged(AppLifecycleState.hidden)
        ..lifecycleChanged(AppLifecycleState.inactive)
        ..lifecycleChanged(AppLifecycleState.resumed);
      advance(2);
      tracker
        ..lifecycleChanged(AppLifecycleState.inactive)
        ..lifecycleChanged(AppLifecycleState.resumed)
        ..lifecycleChanged(AppLifecycleState.detached);

      expect(traces.map((trace) => (trace['name'], trace['duration_ms'])), [
        ('/home', 5000.0),
        ('/settings', 2000.0),
      ]);
      expect(traces.last['metrics'], containsPair('frames_total', 0));
    });
  });
}
