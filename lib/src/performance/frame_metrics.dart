import 'dart:async';
import 'dart:ui' show FrameTiming;

import 'package:flutter/widgets.dart' show AppLifecycleState;

import 'trace.dart';

/// A frame that took longer than this to build and rasterize is frozen.
const frozenFrameTime = Duration(milliseconds: 700);

/// Whether [timing] was slow, its build and raster taking longer than the
/// frame budget at [refreshRate] Hz (16.7 ms at 60 Hz, 8.3 ms at 120 Hz),
/// and frozen, over [frozenFrameTime]. A frozen frame is also slow. A rate
/// that is not positive counts as 60 Hz.
({bool slow, bool frozen}) classifyFrame(
  FrameTiming timing,
  double refreshRate,
) {
  final micros = (timing.buildDuration + timing.rasterDuration).inMicroseconds;
  final rate = refreshRate > 0 ? refreshRate : 60;
  return (
    slow: micros > Duration.microsecondsPerSecond / rate,
    frozen: micros > frozenFrameTime.inMicroseconds,
  );
}

/// Turns route changes, frame timings and the app's lifecycle into `screen`
/// traces (docs/contract.md section 2.2): one per stay on a named route,
/// recorded when the route is left or the app goes to the background, with
/// the time on screen and the metrics `frames_total`, `frames_slow` and
/// `frames_frozen`. Nothing is recorded for an unnamed (null) route.
class ScreenTracker {
  /// A tracker that records through [recorder], with no route yet.
  ScreenTracker(this._recorder);

  final TraceRecorder _recorder;
  String? _route;
  bool _background = false;
  Trace? _trace;
  int _total = 0;
  int _slow = 0;
  int _frozen = 0;

  /// The route on screen is now [route]: ends the stay on the previous one.
  void routeChanged(String? route) {
    _end();
    _route = route;
    if (!_background) _begin();
  }

  /// Counts [timings] into the stay on the current route.
  // shortcut: a batch counts for the route on screen when it arrives, so up
  // to one batch (1 s in release) of frames after a route change goes to
  // the new route; split by rasterFinishWallTime if that proves too coarse.
  void addTimings(List<FrameTiming> timings, double refreshRate) {
    if (_trace == null) return;
    for (final timing in timings) {
      final frame = classifyFrame(timing, refreshRate);
      _total++;
      if (frame.slow) _slow++;
      if (frame.frozen) _frozen++;
    }
  }

  /// The app's lifecycle is now [state]: going to the background ends the
  /// stay on the route, and coming back starts a new one.
  void lifecycleChanged(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.hidden ||
          AppLifecycleState.paused ||
          AppLifecycleState.detached:
        _background = true;
        _end();
      case AppLifecycleState.resumed:
        _background = false;
        if (_trace == null) _begin();
      case AppLifecycleState.inactive:
        break;
    }
  }

  void _begin() {
    final route = _route;
    if (route == null) return;
    _total = _slow = _frozen = 0;
    final trace = _trace = _recorder.newTrace(route, kind: 'screen');
    unawaited(trace.start());
  }

  void _end() {
    final trace = _trace;
    if (trace == null) return;
    _trace = null;
    trace
      ..setMetric('frames_total', _total)
      ..setMetric('frames_slow', _slow)
      ..setMetric('frames_frozen', _frozen);
    unawaited(trace.stop());
  }
}
