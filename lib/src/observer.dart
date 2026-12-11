import 'dart:async';

import 'package:flutter/widgets.dart';

import 'analytics/analytics_module.dart';
import 'core/core.dart';

/// The default `routeFilter` of [SupabaseCrashlyticsObserver]: page routes
/// are screens; dialogs, bottom sheets and popup menus are not.
bool defaultRouteFilter(Route<dynamic>? route) => route is PageRoute;

/// The default `nameExtractor` of [SupabaseCrashlyticsObserver]: the
/// route's [RouteSettings.name].
String? defaultNameExtractor(RouteSettings settings) => settings.name;

/// Records a `screen_view` event each time a named screen comes on top of
/// its [Navigator], and tells the performance monitoring which screen is
/// on top, for its screen traces.
///
/// ```dart
/// MaterialApp(navigatorObservers: [SupabaseCrashlyticsObserver()]);
/// GoRouter(observers: [SupabaseCrashlyticsObserver()], routes: [...]);
/// ```
///
/// A screen is a route that passes [routeFilter], by default a [PageRoute],
/// so opening or closing a dialog changes nothing. Its `screen_name` is
/// what [nameExtractor] gives, by default the route's name, and its
/// `screen_class` the route's runtime type (in an obfuscated or minified
/// build, the obfuscated name); each is cut to 100 characters. A screen
/// without a name is not recorded, and no screen is on top while it shows.
///
/// Before `SupabaseCrashlytics.initialize` has completed it records
/// nothing. Like every [NavigatorObserver], one instance observes one
/// navigator: give each navigator (and each go_router `ShellRoute`) its own.
class SupabaseCrashlyticsObserver extends NavigatorObserver {
  /// An observer that takes the routes [routeFilter] accepts as screens and
  /// names them with [nameExtractor].
  SupabaseCrashlyticsObserver({
    bool Function(Route<dynamic>? route) routeFilter = defaultRouteFilter,
    String? Function(RouteSettings settings) nameExtractor =
        defaultNameExtractor,
  }) : this.withCallbacks(
         onScreenView: _logScreenView,
         onRouteChange: _setCurrentRoute,
         routeFilter: routeFilter,
         nameExtractor: nameExtractor,
       );

  /// An observer that reports to [onScreenView] and [onRouteChange] instead
  /// of to the package.
  @visibleForTesting
  SupabaseCrashlyticsObserver.withCallbacks({
    required void Function(String screenName, String screenClass) onScreenView,
    required void Function(String? name) onRouteChange,
    this.routeFilter = defaultRouteFilter,
    this.nameExtractor = defaultNameExtractor,
  }) : _onScreenView = onScreenView,
       _onRouteChange = onRouteChange;

  /// Whether a route is a screen.
  final bool Function(Route<dynamic>? route) routeFilter;

  /// The name of a screen, from its route's settings; null for a screen
  /// that is not recorded.
  final String? Function(RouteSettings settings) nameExtractor;

  final void Function(String screenName, String screenClass) _onScreenView;
  final void Function(String? name) _onRouteChange;
  Route<dynamic>? _shown;

  static void _logScreenView(String screenName, String screenClass) {
    final module = CrashlyticsCore.current?.modules
        .whereType<AnalyticsModule>()
        .firstOrNull;
    if (module != null) {
      unawaited(module.observedScreenView(screenName, screenClass));
    }
  }

  static void _setCurrentRoute(String? name) =>
      CrashlyticsCore.current?.setCurrentRoute(name);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _show(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (newRoute != null) _show(newRoute);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _uncover(route, previousRoute);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _uncover(route, previousRoute);

  // Any route leaving can uncover a screen: a dialog closed after a page
  // opened from it went away. _show skips the screen already on top.
  void _uncover(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute != null) _show(previousRoute);
  }

  // isCurrent skips routes added or replaced under the top one; _shown skips
  // the second of the notifications one change can send (a pop and removes).
  void _show(Route<dynamic> route) {
    if (!routeFilter(route) || !route.isCurrent || identical(route, _shown)) {
      return;
    }
    _shown = route;
    final extracted = nameExtractor(route.settings);
    final name = extracted == null ? null : _cut(extracted);
    _onRouteChange(name);
    if (name != null) _onScreenView(name, _cut(route.runtimeType.toString()));
  }

  // The server's limit for event parameters and trace names.
  static String _cut(String text) => text.runes.length <= 100
      ? text
      : String.fromCharCodes(text.runes.take(100));
}
