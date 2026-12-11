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

  test('a launch that starts in the background records no app start', () {
    SharedPreferences.setMockInitialValues({});
    // iOS runs main() for a silent push or a background fetch.
    for (final state in [
      AppLifecycleState.resumed,
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      binding.handleAppLifecycleStateChanged(state);
    }
    fakeAsync((async) {
      final ingest = FakeIngest();
      final firstFrame = Completer<void>();
      final core = startedCore(
        async,
        ingest,
        modules: [PerformanceModule(firstFrameRasterized: firstFrame.future)],
      );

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
