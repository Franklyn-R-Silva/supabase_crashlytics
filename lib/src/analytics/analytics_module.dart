import 'dart:async';

import 'package:flutter/foundation.dart';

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
/// seen, and the automatic events of [dueAutomaticEvents]. Both also run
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

  /// The parameters added to every event, automatic ones included.
  Map<String, Object> get defaultParameters => Map.unmodifiable(_defaults);

  @override
  Future<void> attach(CrashlyticsCore core) async => _core = core;

  @override
  void onSessionStart(CrashlyticsSession session) => _sessionSeen();

  @override
  void onConsentChange(CollectionKind kind, bool enabled) {
    if (kind == CollectionKind.analytics && enabled) _sessionSeen();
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
    final prefs = _core.prefs;
    final logged = [
      _recordSession(),
      for (final event in events)
        _logAutomatic(event.name, event.parameters).then((queued) async {
          // A version stored without its app_update would never report it.
          if (queued && event.name == 'app_update') {
            await prefs.setString(
              CrashlyticsCore.prefsKey('last_app_version'),
              version!,
            );
          }
        }),
      prefs.setBool(CrashlyticsCore.prefsKey('first_open_done'), true),
      if (version != null && !events.any((event) => event.name == 'app_update'))
        prefs.setString(CrashlyticsCore.prefsKey('last_app_version'), version),
    ];
    await Future.wait(logged);
  }

  // Replaces the session's queued item, if any: the queue keeps one per id.
  Future<void> _recordSession() {
    final session = _core.session;
    return _core.record('session', {
      'id': session.id,
      'at': isoTimestamp(session.startedAt),
      'last_seen_at': isoTimestamp(_core.now()),
    });
  }

  void _print(String message) =>
      debugPrint('supabase_crashlytics: analytics $message');

  void _printError(Object error) => _print('failed: $error');
}
