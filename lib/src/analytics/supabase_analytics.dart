import '../core/core.dart';
import 'analytics_module.dart';

export '../observer.dart';

/// Analytics on Supabase: events, user properties and screen views, with
/// the API of Firebase Analytics.
///
/// Besides what the app logs, each session records a `session` item and
/// the automatic events `first_open` (once per app install), `app_update`
/// (with `previous_app_version`, when the app's version changed since the
/// last launch) and `session_start`; `SupabaseCrashlyticsObserver` records
/// `screen_view`.
///
/// Names and values are checked as the server checks them
/// (docs/contract.md section 2.2): an invalid event or user property throws
/// an [ArgumentError] in debug builds, and in release builds is dropped
/// with a `debugPrint`. With analytics collection off, nothing is recorded.
class SupabaseAnalytics {
  SupabaseAnalytics._();

  static final _instance = SupabaseAnalytics._();

  /// The analytics API. Throws a [StateError] until
  /// `SupabaseCrashlytics.initialize` has completed.
  static SupabaseAnalytics get instance {
    CrashlyticsCore.instance; // Throws before initialize.
    return _instance;
  }

  AnalyticsModule get _module =>
      CrashlyticsCore.instance.module<AnalyticsModule>();

  /// Logs the event [name] with [parameters] and the default parameters
  /// ([setDefaultEventParameters]); a parameter of [parameters] wins over a
  /// default one of the same name.
  ///
  /// [name] matches `^[A-Za-z][A-Za-z0-9_]{0,39}$` and is not one of the
  /// automatic events (`first_open`, `session_start`, `screen_view`,
  /// `app_update`). At most 25 parameters, default ones included, with
  /// names like event names and values that are strings of at most 100
  /// characters, numbers or booleans.
  Future<void> logEvent({
    required String name,
    Map<String, Object>? parameters,
  }) => _module.logEvent(name, parameters);

  /// Logs a `screen_view` event with `screen_name` [screenName] and
  /// `screen_class` [screenClass], each at most 100 characters and left out
  /// when null. `SupabaseCrashlyticsObserver` logs these for named routes.
  Future<void> logScreenView({String? screenName, String? screenClass}) =>
      _module.logScreenView(screenName, screenClass);

  /// Sets the user id copied onto every item from now on, analytics and
  /// crashes alike (it is the same id as `setUserIdentifier`), and kept
  /// across launches; null clears it. At most 256 characters.
  Future<void> setUserId({String? id}) =>
      CrashlyticsCore.instance.setUserId(id);

  /// Sets the user property [name] of this install to [value], or removes
  /// it when [value] is null.
  ///
  /// [name] matches `^[A-Za-z][A-Za-z0-9_]{0,23}$`; [value] is at most 36
  /// characters. The server keeps at most 25 properties per install and
  /// skips a new one beyond that.
  Future<void> setUserProperty({
    required String name,
    required String? value,
  }) => _module.setUserProperty(name, value);

  /// Turns analytics collection on or off, and keeps the choice on the
  /// device, where it wins over `CrashlyticsOptions.analyticsCollectionEnabled`
  /// at the next launches.
  ///
  /// Off, nothing of analytics is recorded and what is queued is dropped.
  /// Turned on, the session and the automatic events that are due are
  /// recorded at once.
  Future<void> setAnalyticsCollectionEnabled(bool enabled) =>
      CrashlyticsCore.instance.setEnabled(CollectionKind.analytics, enabled);

  /// Drops the analytics items not sent yet and gives this install a new
  /// id, so what comes next is not linked to what came before through the
  /// install id. Crashes and traces stay queued, and are sent under the new
  /// id.
  ///
  /// A user id set with [setUserId] stays, on analytics and crashes alike,
  /// until `setUserId(id: null)`: call that too to unlink the user.
  Future<void> resetAnalyticsData() => _module.resetAnalyticsData();

  /// Adds [defaultParameters] to the parameters of every event from now on,
  /// automatic ones included, for this run: a key with a null value is
  /// removed, and a null map removes them all. At most 23, so that the
  /// automatic events, which add up to 2 parameters of their own, always
  /// fit. An event's own parameters win over these, and the two together
  /// must fit the limit of 25.
  Future<void> setDefaultEventParameters(
    Map<String, Object?>? defaultParameters,
  ) async => _module.setDefaultEventParameters(defaultParameters);
}
