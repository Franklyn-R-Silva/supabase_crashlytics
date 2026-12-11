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
/// navigator.
///
/// Observe the one navigator whose routes are your screens when you can.
/// With nested navigators, such as a go_router `ShellRoute` inside a
/// `GoRouter`, an observer on each records the screens of both, but each
/// sees only its own navigator: when a route of the outer one closes, the
/// screen recorded is the outer route that holds the inner navigator (the
/// shell), not the screen shown inside it. Log that screen with
/// `SupabaseAnalytics.logScreenView` where it matters.
class SupabaseCrashlyticsObserver extends NavigatorObserver {
  /// An observer that takes the routes [routeFilter] accepts as screens and
  /// names them with [nameExtractor].
  SupabaseCrashlyticsObserver({
    this.routeFilter = defaultRouteFilter,
    this.nameExtractor = defaultNameExtractor,
  });

  /// Whether a route is a screen.
  final bool Function(Route<dynamic>? route) routeFilter;

  /// The name of a screen, from its route's settings; null for a screen
  /// that is not recorded.
  final String? Function(RouteSettings settings) nameExtractor;

  Route<dynamic>? _shown;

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
    final core = CrashlyticsCore.current;
    core?.setCurrentRoute(name);
    if (name == null) return;
    final analytics = core?.modules.whereType<AnalyticsModule>().firstOrNull;
    unawaited(
      analytics?.observedScreenView(name, _cut(route.runtimeType.toString())),
    );
  }

  // The server's limit for event parameters and trace names.
  static String _cut(String text) => text.runes.length <= 100
      ? text
      : String.fromCharCodes(text.runes.take(100));
}
