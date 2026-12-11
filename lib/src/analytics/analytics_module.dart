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
/// Each session gets a `session` item when it starts, refreshed at most once
/// a minute while the app is in the foreground, and the automatic events of
/// [dueAutomaticEvents]. Both also run when analytics collection is turned
/// on, so an app that asks for consent first still gets them.
class AnalyticsModule extends CrashlyticsModule {
  /// A module that throws an invalid event or user property as an
  /// [AnalyticsArgumentError] when [throwOnInvalid] (by default in debug
  /// builds), and otherwise drops it with a `debugPrint`.
  AnalyticsModule({this.throwOnInvalid = kDebugMode});

  /// The shortest time between two `session` items of a session.
  static const sessionRefreshInterval = Duration(minutes: 1);

  /// Whether an invalid event or user property throws, rather than being
  /// dropped with a `debugPrint`.
  final bool throwOnInvalid;

  late CrashlyticsCore _core;
  var _defaults = <String, Object>{};
  String? _sessionStartFor;
  DateTime? _lastSessionItem;
  Timer? _refresh;
  bool _foreground = true;
  bool _disposed = false;

  /// The parameters added to every event, automatic ones included.
  Map<String, Object> get defaultParameters => Map.unmodifiable(_defaults);

  @override
  Future<void> attach(CrashlyticsCore core) async {
    _core = core;
    _foreground = switch (WidgetsBinding.instance.lifecycleState) {
      AppLifecycleState.hidden ||
      AppLifecycleState.paused ||
      AppLifecycleState.detached => false,
      _ => true,
    };
  }

  @override
  void onSessionStart(CrashlyticsSession session) => _sessionSeen();

  @override
  void onLifecycleChange(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _foreground = true;
        _scheduleRefresh();
      case AppLifecycleState.hidden ||
          AppLifecycleState.paused ||
          AppLifecycleState.detached:
        _foreground = false;
        _refresh?.cancel();
      case AppLifecycleState.inactive:
        break;
    }
  }

  @override
  void onConsentChange(CollectionKind kind, bool enabled) {
    if (kind == CollectionKind.analytics && enabled) _sessionSeen();
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _refresh?.cancel();
  }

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
      }).catchError(_printError);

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
    final error = checkEventParameters(updated);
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

  Future<void> _logAutomatic(String name, Map<String, Object> parameters) {
    final params = mergeEventParameters(_defaults, parameters);
    final error = checkEvent(name, params, automatic: true);
    if (error != null) {
      _print('dropped $name: $error');
      return Future.value();
    }
    return _core.record('event', {'name': name, 'params': params});
  }

  void _refuse(AnalyticsArgumentError error) {
    if (throwOnInvalid) throw error;
    _print('dropped (${error.reason}): $error');
  }

  // A new session, or analytics turned on: the session item and the
  // automatic events now due. Everything is decided and stored before the
  // first await, so two calls in a row cannot log an event twice; record
  // checks consent synchronously, so either every item is queued or none.
  void _sessionSeen() {
    if (_disposed || !_core.isEnabled(CollectionKind.analytics)) return;
    final prefs = _core.prefs;
    final version = _core.app.version;
    final due = dueAutomaticEvents(
      (
        firstOpenDone:
            prefs.getBool(CrashlyticsCore.prefsKey('first_open_done')) ?? false,
        lastAppVersion: prefs.getString(
          CrashlyticsCore.prefsKey('last_app_version'),
        ),
        sessionStartFor: _sessionStartFor,
      ),
      appVersion: version == 'unknown' ? null : version,
      sessionId: _core.session.id,
    );
    _sessionStartFor = due.next.sessionStartFor;
    final work = <Future<void>>[
      _recordSession(),
      for (final event in due.events)
        _logAutomatic(event.name, event.parameters),
      prefs.setBool(CrashlyticsCore.prefsKey('first_open_done'), true),
      if (due.next.lastAppVersion case final version?)
        prefs.setString(CrashlyticsCore.prefsKey('last_app_version'), version),
    ];
    unawaited(Future.wait(work).then<void>((_) {}, onError: _printError));
  }

  Future<void> _recordSession() {
    final now = _core.now();
    _lastSessionItem = now;
    _scheduleRefresh();
    final session = _core.session;
    return _core.record('session', {
      'id': session.id,
      'at': isoTimestamp(session.startedAt),
      'last_seen_at': isoTimestamp(now),
    });
  }

  // Due a minute after the last session item, at once when the app comes
  // back later than that.
  void _scheduleRefresh() {
    _refresh?.cancel();
    final last = _lastSessionItem;
    if (_disposed ||
        !_foreground ||
        last == null ||
        !_core.isEnabled(CollectionKind.analytics)) {
      return;
    }
    final wait = last.add(sessionRefreshInterval).difference(_core.now());
    _refresh = Timer(wait.isNegative ? Duration.zero : wait, () {
      unawaited(_recordSession().catchError(_printError));
    });
  }

  void _print(String message) =>
      debugPrint('supabase_crashlytics: analytics $message');

  void _printError(Object error) => _print('failed: $error');
}
