import 'package:flutter/foundation.dart';

import 'trace.dart';

bool _recorded = false;

/// Records the `app_start` trace `cold_start` (docs/contract.md section 2.2)
/// once per process: from [startedAt], when `main()` started, until
/// [firstFrameRasterized] completes.
///
/// Pass null for [firstFrameRasterized] when the first frame was rasterized
/// already: its time is unknown, so nothing is recorded.
Future<void> recordAppStart(
  TraceRecorder recorder,
  DateTime startedAt,
  Future<void>? firstFrameRasterized,
) async {
  if (_recorded) return;
  _recorded = true;
  if (firstFrameRasterized == null) {
    if (kDebugMode) {
      debugPrint(
        'supabase_crashlytics: no app start trace: the first frame was drawn '
        'before initialize. Initialize before runApp to measure it.',
      );
    }
    return;
  }
  await firstFrameRasterized;
  await recorder.record(
    kind: 'app_start',
    name: 'cold_start',
    start: startedAt,
  );
}
