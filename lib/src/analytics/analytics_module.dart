import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../core/core.dart';
import '../core/ids.dart';
import '../core/module.dart';
import 'automatic_events.dart';
import 'event_validation.dart';

/// Analytics: events, user properties, sessions and screen views
/// (docs/contract.md section 2.2), behind `SupabaseAnalytics`.
///
/// Each session gets a `session` item when it starts, recorded again before
/// every flush so that each send carries the time the session was last
/// seen and its engagement (how long the app was resumed in it), and the
/// automatic events of [dueAutomaticEvents]. Both also run
/// when analytics collection is turned on, so an app that asks for consent
/// first still gets them.
class AnalyticsModule extends CrashlyticsModule {
  /// A module that throws an invalid event or user property as an
  /// [AnalyticsArgumentError] when [throwOnInvalid] (by default in debug
  /// builds), and otherwise drops it with a `debugPrint`.
  AnalyticsModule({this.throwOnInvalid = kDebugMode});

  /// Whether an invalid event or user property throws, rather than being
  /// dropped with a `debugPrint`.
  final bool throwOnInvalid;

  late CrashlyticsCore _core;
  var _defaults = <String, Object>{};
  // Decided this run, ahead of the stored flags, which follow the queue.
  AutomaticEventsState? _decided;
  // How long the app was resumed in this session with analytics on, counted
  // up to _resumedAt, which is null while either is not so.
  var _engagement = Duration.zero;
  DateTime? _resumedAt;

  @override
  Future<void> attach(CrashlyticsCore core) async => _core = core;

  @override
  void onSessionStart(CrashlyticsSession session) {
    _engagement = Duration.zero;
    _setResumed(WidgetsBinding.instance.lifecycleState);
    _sessionSeen();
  }

  @override
  void onLifecycleChange(AppLifecycleState state) {
    _countEngagement();
    _setResumed(state);
  }

  @override
  void onConsentChange(CollectionKind kind, bool enabled) {
    if (kind != CollectionKind.analytics) return;
    _countEngagement();
    _setResumed(WidgetsBinding.instance.lifecycleState);
    if (enabled) _sessionSeen();
  }

  // The session rides along with every send, which the core makes anyway
  // (a timer, a full queue, the app leaving), instead of a call of its own.
  // Recording here does not start another flush: this one sends it.
  @override
  Future<void> onFlush() => _recordSession();

  /// `logEvent`: records the event [name] with [parameters] over the
  /// default ones, or refuses it (see [throwOnInvalid]).
  Future<void> logEvent(String name, Map<String, Object?>? parameters) =>
      _logEvent(name, parameters, automatic: false);

  /// `logScreenView`: records a `screen_view` with [screenName] and
  /// [screenClass], each left out when null.
  Future<void> logScreenView(String? screenName, String? screenClass) =>
      _logEvent('screen_view', {
        'screen_name': ?screenName,
        'screen_class': ?screenClass,
      }, automatic: true);

  /// The navigator observer's screen view: like [logScreenView], but it
  /// never fails. An invalid event or a queue that cannot be stored is
  /// printed: the observer cannot await it, and an uncaught error there
  /// would be recorded as a crash on every navigation.
  Future<void> observedScreenView(String screenName, String screenClass) =>
      _logAutomatic('screen_view', {
        'screen_name': screenName,
        'screen_class': screenClass,
      }).then<void>((_) {}, onError: _printError);

  /// `setUserProperty`: records the property [name] with [value], or its
  /// removal when [value] is null.
  Future<void> setUserProperty(String name, String? value) async {
    final error = checkUserProperty(name, value);
    if (error != null) return _refuse(error);
    await _core.record('user_property', {'name': name, 'value': value});
  }

  /// `setDefaultEventParameters`: merges [update] into the default
  /// parameters (see [updateDefaultParameters]), kept for this run.
  void setDefaultEventParameters(Map<String, Object?>? update) {
    final updated = updateDefaultParameters(_defaults, update);
    final error = checkDefaultEventParameters(updated);
    if (error != null) return _refuse(error);
    _defaults = updated;
  }

  /// `resetAnalyticsData`: drops the queued analytics items, then gives the
  /// install a new id. `first_open` is not logged again: it counts app
  /// installs, not install ids.
  Future<void> resetAnalyticsData() async {
    await _core.removeQueued(
      (item) => CollectionKind.ofType[item['type']] == CollectionKind.analytics,
    );
    await _core.resetInstallId();
  }

  Future<void> _logEvent(
    String name,
    Map<String, Object?>? parameters, {
    required bool automatic,
  }) async {
    final params = mergeEventParameters(_defaults, parameters);
    final error = checkEvent(name, params, automatic: automatic);
    if (error != null) return _refuse(error);
    await _core.record('event', {'name': name, 'params': params});
  }

  // Whether the event was queued.
  Future<bool> _logAutomatic(
    String name,
    Map<String, Object> parameters,
  ) async {
    final params = mergeEventParameters(_defaults, parameters);
    final error = checkEvent(name, params, automatic: true);
    if (error != null) {
      _print('dropped $name: $error');
      return false;
    }
    return await _core.record('event', {'name': name, 'params': params}) !=
        null;
  }

  void _refuse(AnalyticsArgumentError error) {
    if (throwOnInvalid) throw error;
    _print('dropped (${error.reason}): $error');
  }

  // A new session, or analytics turned on: the session item and the
  // automatic events now due. They are decided before the first await, so
  // two calls in a row cannot log an event twice; record checks consent
  // synchronously, so either every item is queued or none.
  void _sessionSeen() {
    if (!_core.isEnabled(CollectionKind.analytics)) return;
    final prefs = _core.prefs;
    final version = _core.app.version;
    final due = dueAutomaticEvents(
      _decided ??
          (
            firstOpenDone:
                prefs.getBool(CrashlyticsCore.prefsKey('first_open_done')) ??
                false,
            lastAppVersion: prefs.getString(
              CrashlyticsCore.prefsKey('last_app_version'),
            ),
            sessionStartFor: null,
          ),
      appVersion: version == 'unknown' ? null : version,
      sessionId: _core.session.id,
    );
    _decided = due.next;
    unawaited(
      _logDue(due.events, due.next.lastAppVersion).catchError(_printError),
    );
  }

  Future<void> _logDue(List<AutomaticEvent> events, String? version) async {
    // Started together, before any await: see _sessionSeen.
    final session = _recordSession();
    final queued = {
      for (final event in events)
        event.name: _logAutomatic(event.name, event.parameters),
    };
    await session;
    // Each flag once the queue holding its event is stored: a crash in
    // between leaves the event due at the next launch rather than lost.
    final prefs = _core.prefs;
    if (await (queued['first_open'] ?? Future.value(false))) {
      await prefs.setBool(CrashlyticsCore.prefsKey('first_open_done'), true);
    }
    final update = queued['app_update'];
    if (version != null && (update == null || await update)) {
      await prefs.setString(
        CrashlyticsCore.prefsKey('last_app_version'),
        version,
      );
    }
    await queued['session_start'];
  }

  void _setResumed(AppLifecycleState? state) => _resumedAt =
      state == AppLifecycleState.resumed &&
          _core.isEnabled(CollectionKind.analytics)
      ? _core.now()
      : null;

  void _countEngagement() {
    final since = _resumedAt;
    if (since == null) return;
    final now = _core.now();
    // The wall clock can go back; the database refuses a negative time.
    if (now.isAfter(since)) _engagement += now.difference(since);
    _resumedAt = now;
  }

  // Replaces the session's queued item, if any: the queue keeps one per id.
  Future<void> _recordSession() {
    _countEngagement();
    final session = _core.session;
    return _core.record('session', {
      'id': session.id,
      'at': isoTimestamp(session.startedAt),
      'last_seen_at': isoTimestamp(_core.now()),
      'engagement_ms': _engagement.inMilliseconds,
    });
  }

  void _print(String message) =>
      debugPrint('supabase_crashlytics: analytics $message');

  void _printError(Object error) => _print('failed: $error');
}
