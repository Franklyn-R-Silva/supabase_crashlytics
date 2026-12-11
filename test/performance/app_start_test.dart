import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_crashlytics/src/performance/performance_module.dart';

import '../support/harness.dart';

// A process of its own: the trace is recorded once per process.
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test('a launch in the foreground records cold_start once', () {
    SharedPreferences.setMockInitialValues({});
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    fakeAsync((async) {
      final ingest = FakeIngest();
      final firstFrame = Completer<void>();
      // The core counts from its creation, at epoch: markAppStart was not
      // called.
      final core = startedCore(
        async,
        ingest,
        modules: [PerformanceModule(firstFrameRasterized: firstFrame.future)],
      );
      async.elapse(const Duration(milliseconds: 850));
      firstFrame.complete();
      async.flushMicrotasks();
      settle(async, core.flush());
      settle(async, core.dispose());

      // A second initialize in the same process records no second one.
      final again = startedCore(
        async,
        ingest,
        modules: [PerformanceModule(firstFrameRasterized: Future.value())],
      );
      settle(async, again.flush());
      settle(async, again.dispose());

      expect(ingest.items, [
        {
          'type': 'trace',
          'id': isA<String>(),
          'session_id': core.session.id,
          'at': '2026-12-11T12:00:00.000Z',
          'user_id': null,
          'kind': 'app_start',
          'name': 'cold_start',
          'duration_ms': 850.0,
          'attributes': <String, String>{},
          'metrics': <String, int>{},
        },
      ]);
    });
  });
}
