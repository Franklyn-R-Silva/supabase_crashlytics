import 'dart:async';

import 'package:flutter/widgets.dart';

import 'core.dart';

/// A part of supabase_crashlytics that records one kind of data (crashes,
/// analytics or performance) through the [CrashlyticsCore].
///
/// `SupabaseCrashlytics.initialize` creates the crash, analytics and
/// performance modules, in that order, and the core calls the hooks below
/// on each of them in that order (dispose in reverse). Every hook does
/// nothing unless overridden. An exception thrown by a hook is printed with
/// `debugPrint` and does not stop the other modules.
abstract class CrashlyticsModule {
  /// Called once, while the core starts: after the stored state, the app and
  /// device info and the first session are ready, before [onSessionStart].
  /// [core] is the core to keep and record through. Initialization waits
  /// for the returned future.
  Future<void> attach(CrashlyticsCore core) async {}

  /// A session started: at launch, right after every module was attached,
  /// and when the app comes back after `CrashlyticsOptions.sessionTimeout`
  /// in the background (then before [onLifecycleChange] with `resumed`).
  void onSessionStart(CrashlyticsSession session) {}

  /// The app's lifecycle changed. On `hidden` and `paused` the core flushes
  /// the queue right after every module was told.
  void onLifecycleChange(AppLifecycleState state) {}

  /// The app turned collection of [kind] on or off. Called only when the
  /// value changes, after the core stored it and, for analytics and
  /// performance turned off, dropped the queued items of that kind.
  void onConsentChange(CollectionKind kind, bool enabled) {}

  /// A flush is about to read the queue: record now what is held in memory
  /// and should go with it. The flush waits for the returned future.
  Future<void> onFlush() async {}

  /// The core is being disposed: cancel timers and remove handlers. Nothing
  /// can be recorded any more.
  Future<void> dispose() async {}
}
