import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_crashlytics/src/performance/performance_module.dart';

import '../support/harness.dart';

// A process of its own: the app start is decided once per process.
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test('a launch left before its first frame records no app start', () {
    SharedPreferences.setMockInitialValues({});
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    fakeAsync((async) {
      final ingest = FakeIngest();
      final firstFrame = Completer<void>();
      final core = startedCore(
        async,
        ingest,
        modules: [PerformanceModule(firstFrameRasterized: firstFrame.future)],
      );

      // The user leaves during the splash screen, and comes back six hours
      // later, when the first frame is drawn.
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
      }
      async.elapse(const Duration(hours: 6));
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
      }
      firstFrame.complete();
      async.flushMicrotasks();
      settle(async, core.flush());
      settle(async, core.dispose());

      expect(ingest.items.where((item) => item['type'] == 'trace'), isEmpty);
    });
  });
}
