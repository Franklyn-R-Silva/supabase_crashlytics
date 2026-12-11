import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../core/core.dart';
import '../core/module.dart';
import 'app_start.dart';
import 'crashlytics_http_client.dart';
import 'frame_metrics.dart';
import 'sampling.dart';
import 'trace.dart';

/// Performance: custom traces, HTTP metrics, screen rendering and app start
/// (docs/contract.md sections 2.2 and 7).
///
/// Whether a session's traces are recorded is drawn once per session from
/// `CrashlyticsOptions.performanceSampleRate`. While they are not, or while
/// performance collection is off, `CrashlyticsHttpClient` only forwards.
class PerformanceModule extends CrashlyticsModule {
  /// A module that times the app start to the binding's first rasterized
  /// frame. [firstFrameRasterized] replaces that frame, for tests: the test
  /// binding never rasterizes one.
  PerformanceModule({Future<void>? firstFrameRasterized})
    : _firstFrame = firstFrameRasterized;

  final Future<void>? _firstFrame;
  bool _leftForeground = false;
  late CrashlyticsCore _core;
  late final _screens = ScreenTracker(recorder);
  StreamSubscription<String?>? _routes;
  bool _sampled = false;

  /// What every trace of this module is made and recorded through.
  late final recorder = TraceRecorder(now: () => _core.now(), sink: _record);

  @override
  Future<void> attach(CrashlyticsCore core) async {
    _core = core;
    final binding = WidgetsBinding.instance;
    if (binding.lifecycleState case final state?) onLifecycleChange(state);
    _screens.routeChanged(core.currentRoute);
    _routes = core.routeChanges.listen(_screens.routeChanged);
    binding.addTimingsCallback(_onTimings);
    unawaited(
      recordAppStart(
        recorder,
        core.appStartedAt,
        _firstFrame ??
            (binding.firstFrameRasterized
                ? null
                : binding.waitUntilFirstFrameRasterized),
        leftForeground: () => _leftForeground,
      ),
    );
  }

  @override
  void onSessionStart(CrashlyticsSession session) {
    _sampled = sampleSession(_core.options.performanceSampleRate, _core.random);
    _updateHttpHook();
  }

  @override
  void onConsentChange(CollectionKind kind, bool enabled) {
    if (kind == CollectionKind.performance) _updateHttpHook();
  }

  @override
  void onLifecycleChange(AppLifecycleState state) {
    _screens.lifecycleChanged(state);
    // Read by the app start once the first frame is drawn, so only what
    // happens before it counts.
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _leftForeground = true;
    }
  }

  @override
  Future<void> dispose() async {
    SchedulerBinding.instance.removeTimingsCallback(_onTimings);
    if (identical(httpTraceRecorder, recorder)) httpTraceRecorder = null;
    // Nothing to wait for: a broadcast subscription stops at once.
    unawaited(_routes?.cancel());
  }

  void _updateHttpHook() => httpTraceRecorder =
      _sampled && _core.isEnabled(CollectionKind.performance) ? recorder : null;

  void _onTimings(List<FrameTiming> timings) {
    // The display of a phone; desktops and the web may report none, and 0
    // counts as 60 Hz.
    final displays = SchedulerBinding.instance.platformDispatcher.displays;
    _screens.addTimings(timings, displays.firstOrNull?.refreshRate ?? 0);
  }

  Future<void> _record(Map<String, Object?> trace) async {
    if (!_sampled) return;
    try {
      await _core.record('trace', trace);
    } catch (error) {
      debugPrint('supabase_crashlytics: trace not recorded: $error');
    }
  }
}
