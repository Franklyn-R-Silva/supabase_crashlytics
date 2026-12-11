// Shared by the tests of the core and of every module: a CrashlyticsCore on
// a fake ingest, with fixed app and device info, no native side, and a
// clock that follows fake_async.

import 'dart:async';
import 'dart:math';

import 'package:fake_async/fake_async.dart';
import 'package:supabase_crashlytics/src/core/core.dart';
import 'package:supabase_crashlytics/src/core/device.dart';
import 'package:supabase_crashlytics/src/core/module.dart';
import 'package:supabase_crashlytics/src/core/native_bridge.dart';
import 'package:supabase_crashlytics/src/core/options.dart';

/// A scripted `crashlytics_ingest`: it keeps every batch and answers with
/// [answer], which accepts everything until a test replaces it. Throw from
/// [answer] to fail the call; return a future to hold it open.
class FakeIngest {
  final batches = <Map<String, Object?>>[];

  FutureOr<Object?> Function(Map<String, Object?> batch) answer = accept;

  static Map<String, Object?> accept(Map<String, Object?> batch) => {
    'accepted': (batch['items']! as List).length,
    'duplicates': 0,
    'rejected': <Object?>[],
    'retry_after_s': null,
  };

  Future<Object?> call(Map<String, Object?> batch) async {
    batches.add(batch);
    return answer(batch);
  }

  /// Every item of every batch, in the order sent.
  List<Map<String, Object?>> get items => [
    for (final batch in batches)
      ...(batch['items']! as List).cast<Map<String, Object?>>(),
  ];
}

/// A [Random] whose [nextDouble] is [value], for exact backoff delays.
class FixedRandom implements Random {
  FixedRandom([this.value = 0.5]);

  double value;
  final _ints = Random(7);

  @override
  double nextDouble() => value;

  @override
  int nextInt(int max) => _ints.nextInt(max);

  @override
  bool nextBool() => _ints.nextBool();
}

const testApp = AppInfo(
  version: '1.4.0',
  build: '37',
  package: 'com.example.app',
);

const testDevice = DeviceInfo(
  platform: 'android',
  osVersion: '15 (API 35)',
  locale: 'pt_BR',
  model: 'Pixel 8',
  manufacturer: 'Google',
);

/// The start of fake time.
final epoch = DateTime.utc(2026, 12, 11, 12);

/// A core on [ingest] whose clock is [async]'s, started on 2026-12-11 12:00
/// UTC. Start it with `core.start(modules)` and `async.flushMicrotasks()`.
CrashlyticsCore testCore(
  FakeAsync async,
  FakeIngest ingest, {
  CrashlyticsOptions options = const CrashlyticsOptions(),
  Random? random,
  NativeBridge? native,
}) => CrashlyticsCore(
  ingest: ingest.call,
  options: options,
  native: native ?? NativeBridge(supported: false),
  appInfo: testApp,
  deviceInfo: testDevice,
  now: () => epoch.add(async.elapsed),
  random: random ?? FixedRandom(),
);

/// What [future] completed with, after the microtasks of [async] ran.
/// Fails when it did not complete; rethrows its error.
T settle<T>(FakeAsync async, Future<T> future) {
  late T value;
  Object? error;
  var done = false;
  future.then(
    (result) {
      value = result;
      done = true;
    },
    onError: (Object e) {
      error = e;
      done = true;
    },
  );
  async.flushMicrotasks();
  if (!done) throw StateError('The future did not complete.');
  if (error case final error?) throw error;
  return value;
}

/// [testCore], started with [modules].
CrashlyticsCore startedCore(
  FakeAsync async,
  FakeIngest ingest, {
  CrashlyticsOptions options = const CrashlyticsOptions(),
  List<CrashlyticsModule> modules = const [],
  Random? random,
  NativeBridge? native,
}) {
  final core = testCore(
    async,
    ingest,
    options: options,
    random: random,
    native: native,
  );
  settle(async, core.start(modules));
  return core;
}
