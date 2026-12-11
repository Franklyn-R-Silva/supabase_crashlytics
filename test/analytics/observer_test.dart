import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:supabase_crashlytics/src/analytics/analytics_module.dart';
import 'package:supabase_crashlytics/src/core/core.dart';
import 'package:supabase_crashlytics/src/core/module.dart';
import 'package:supabase_crashlytics/src/core/native_bridge.dart';
import 'package:supabase_crashlytics/src/observer.dart';

import '../support/harness.dart';

late FakeIngest ingest;
late CrashlyticsCore core;

/// Every change of the core's current route, as the performance module
/// sees it.
late List<String?> routes;

/// The screen views sent or queued since the last [clearViews], each as
/// `<screen_name> <screen_class>`.
List<String> get views => _views().sublist(_viewsCleared);
var _viewsCleared = 0;
void clearViews() => _viewsCleared = _views().length;

List<String> _views() => [
  for (final item in [...ingest.items, ...core.queuedItems])
    if (item['name'] == 'screen_view')
      [
        for (final key in ['screen_name', 'screen_class'])
          (item['params']! as Map)[key],
      ].join(' '),
];

SupabaseCrashlyticsObserver observer({
  bool Function(Route<dynamic>? route) routeFilter = defaultRouteFilter,
  String? Function(RouteSettings settings) nameExtractor = defaultNameExtractor,
}) => SupabaseCrashlyticsObserver(
  routeFilter: routeFilter,
  nameExtractor: nameExtractor,
);

// Started and disposed in the test's fake time, which runs its timers.
Future<CrashlyticsCore> startCore(
  WidgetTester tester,
  List<CrashlyticsModule> modules,
) async {
  ingest = FakeIngest();
  final started = CrashlyticsCore(
    ingest: ingest.call,
    native: NativeBridge(supported: false),
    appInfo: testApp,
    deviceInfo: testDevice,
  );
  var done = false;
  unawaited(started.start(modules).then((_) => done = true));
  await tester.pump();
  expect(done, isTrue);
  return started;
}

Future<void> disposeCore(WidgetTester tester, CrashlyticsCore core) async {
  var disposed = false;
  unawaited(core.dispose().then((_) => disposed = true));
  await tester.pump(CrashlyticsCore.callTimeout);
  expect(disposed, isTrue);
}

/// A widget test of the observer with a started core and analytics module.
void testScreens(
  String description,
  Future<void> Function(WidgetTester tester) body,
) => testWidgets(description, (tester) async {
  core = await startCore(tester, [AnalyticsModule()]);
  routes = [];
  _viewsCleared = 0;
  // Closed by dispose.
  core.routeChanges.listen(routes.add);
  await body(tester);
  await disposeCore(tester, core);
});

const page = 'MaterialPageRoute<dynamic>';

Future<NavigatorState> pumpApp(
  WidgetTester tester, {
  String? initialRoute,
  NavigatorObserver? navigatorObserver,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      navigatorObservers: [navigatorObserver ?? observer()],
      initialRoute: initialRoute,
      routes: {
        for (final name in ['/', '/a', '/b', '/c']) name: (_) => Text(name),
      },
    ),
  );
  return tester.state<NavigatorState>(find.byType(Navigator));
}

Route<dynamic> unnamed() =>
    MaterialPageRoute<dynamic>(builder: (_) => const Text('unnamed'));

Route<dynamic> named(String name) => MaterialPageRoute<dynamic>(
  settings: RouteSettings(name: name),
  builder: (_) => Text(name),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testScreens('the first screen, with its name and route type', (tester) async {
    await pumpApp(tester);

    expect(views, ['/ $page']);
    expect(routes, ['/']);
  });

  testScreens('a deep link records only the screen on top', (tester) async {
    await pumpApp(tester, initialRoute: '/a');

    expect(find.text('/a'), findsOneWidget);
    expect(views, ['/a $page']);
    expect(routes, ['/a']);
  });

  testScreens('push and pop record the screen that comes on top', (
    tester,
  ) async {
    final navigator = await pumpApp(tester);

    navigator.pushNamed('/a');
    await tester.pumpAndSettle();
    navigator.pushNamed('/b');
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();

    expect(views, ['/ $page', '/a $page', '/b $page', '/a $page', '/ $page']);
    expect(routes, ['/', '/a', '/b', '/a', '/']);
  });

  testScreens('replace records the new screen', (tester) async {
    final navigator = await pumpApp(tester);

    navigator.pushNamed('/a');
    await tester.pumpAndSettle();
    navigator.pushReplacementNamed('/b');
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();

    expect(views, ['/ $page', '/a $page', '/b $page', '/ $page']);
  });

  testScreens('replacing a screen under the top one records nothing', (
    tester,
  ) async {
    final navigator = await pumpApp(tester);
    final below = named('below');
    navigator.push(below);
    await tester.pumpAndSettle();
    navigator.pushNamed('/a');
    await tester.pumpAndSettle();
    clearViews();
    routes.clear();

    navigator.replace(oldRoute: below, newRoute: named('replaced'));
    await tester.pumpAndSettle();
    expect(views, isEmpty);
    expect(routes, isEmpty);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(views, ['replaced $page']);
  });

  testScreens('removing the top screen records the one under it', (
    tester,
  ) async {
    final navigator = await pumpApp(tester);
    final top = named('top');
    navigator.pushNamed('/a');
    await tester.pumpAndSettle();
    navigator.push(top);
    await tester.pumpAndSettle();

    navigator.removeRoute(top);
    await tester.pumpAndSettle();

    expect(views, ['/ $page', '/a $page', 'top $page', '/a $page']);
    expect(routes.last, '/a');
  });

  testScreens('removing a screen under the top one records nothing', (
    tester,
  ) async {
    final navigator = await pumpApp(tester);
    final below = named('below');
    navigator.push(below);
    await tester.pumpAndSettle();
    navigator.pushNamed('/a');
    await tester.pumpAndSettle();
    clearViews();

    navigator.removeRoute(below);
    await tester.pumpAndSettle();

    expect(views, isEmpty);
  });

  testScreens('push and remove until records the new screen once', (
    tester,
  ) async {
    final navigator = await pumpApp(tester);
    navigator.pushNamed('/a');
    await tester.pumpAndSettle();
    clearViews();

    navigator.pushNamedAndRemoveUntil('/b', (_) => false);
    await tester.pumpAndSettle();

    expect(views, ['/b $page']);
  });

  testScreens('an unnamed screen is skipped and leaves no screen on top', (
    tester,
  ) async {
    final navigator = await pumpApp(tester);

    navigator.push(unnamed());
    await tester.pumpAndSettle();
    expect(views, ['/ $page']);
    expect(routes, ['/', null]);

    navigator.pushNamed('/a');
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();
    expect(views, ['/ $page', '/a $page']);
    expect(routes, ['/', null, '/a', null]);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(views, ['/ $page', '/a $page', '/ $page']);
    expect(routes, ['/', null, '/a', null, '/']);
  });

  testScreens('dialogs and sheets are not screens', (tester) async {
    final navigator = await pumpApp(tester);
    final context = tester.element(find.text('/'));

    showDialog<void>(
      context: context,
      routeSettings: const RouteSettings(name: 'confirm'),
      builder: (_) => const Text('dialog'),
    );
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();
    showModalBottomSheet<void>(
      context: context,
      builder: (_) => const Text('sheet'),
    );
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();

    expect(views, ['/ $page']);
    expect(routes, ['/']);
  });

  testScreens('a screen opened from a dialog comes back to the dialog', (
    tester,
  ) async {
    final navigator = await pumpApp(tester);

    showDialog<void>(
      context: tester.element(find.text('/')),
      builder: (_) => const Text('dialog'),
    );
    await tester.pumpAndSettle();
    navigator.pushNamed('/a');
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();

    // The dialog is not a screen, so /a stays the last one recorded.
    expect(views, ['/ $page', '/a $page']);

    navigator.pop();
    await tester.pumpAndSettle();

    // Closing the dialog uncovers /.
    expect(views, ['/ $page', '/a $page', '/ $page']);
    expect(routes, ['/', '/a', '/']);
  });

  testScreens('routeFilter decides what a screen is', (tester) async {
    final navigator = await pumpApp(
      tester,
      navigatorObserver: observer(routeFilter: (_) => true),
    );

    showDialog<void>(
      context: tester.element(find.text('/')),
      routeSettings: const RouteSettings(name: 'confirm'),
      builder: (_) => const Text('dialog'),
    );
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();

    expect(views, ['/ $page', 'confirm DialogRoute<void>', '/ $page']);
  });

  testScreens('routeFilter can leave out page routes', (tester) async {
    final navigator = await pumpApp(
      tester,
      navigatorObserver: observer(
        routeFilter: (route) => route?.settings.name != '/a',
      ),
    );

    navigator.pushNamed('/a');
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();

    expect(views, ['/ $page']);
  });

  testScreens('pages, as go_router uses them', (tester) async {
    var pages = <Page<void>>[];
    late StateSetter setPages;
    Page<void> materialPage(String name) =>
        MaterialPage<void>(key: ValueKey(name), name: name, child: Text(name));

    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            setPages = setState;
            return Navigator(
              observers: [observer()],
              pages: pages.isEmpty ? [materialPage('a')] : pages,
              onDidRemovePage: (page) => pages.remove(page),
            );
          },
        ),
      ),
    );
    setPages(() => pages = [materialPage('a'), materialPage('b')]);
    await tester.pumpAndSettle();
    setPages(
      () => pages = [materialPage('a'), materialPage('b'), materialPage('c')],
    );
    await tester.pumpAndSettle();
    // c is popped and b removed in one update: a comes back once.
    setPages(() => pages = [materialPage('a')]);
    await tester.pumpAndSettle();

    expect(
      [for (final view in views) view.split(' ').first],
      ['a', 'b', 'c', 'a'],
    );
    expect(routes, ['a', 'b', 'c', 'a']);
  });

  testScreens('nameExtractor names the screens', (tester) async {
    final navigator = await pumpApp(
      tester,
      navigatorObserver: observer(
        nameExtractor: (settings) =>
            settings.name == '/a' ? null : 'screen${settings.name}',
      ),
    );

    navigator.pushNamed('/a');
    await tester.pumpAndSettle();
    navigator.pushNamed('/b');
    await tester.pumpAndSettle();

    expect(views, ['screen/ $page', 'screen/b $page']);
    expect(routes, ['screen/', null, 'screen/b']);
  });

  testScreens('names over 100 characters are cut, not dropped', (tester) async {
    final navigator = await pumpApp(tester);

    navigator.push(named('/${'😀' * 120}'));
    await tester.pumpAndSettle();
    navigator.push(named('/${'x' * 99}'));
    await tester.pumpAndSettle();

    final cut = '/${'😀' * 99}';
    expect(views.skip(1), ['$cut $page', '/${'x' * 99} $page']);
    expect(routes.skip(1), [cut, '/${'x' * 99}']);
  });

  test('the defaults: page routes, and the route name', () {
    expect(defaultRouteFilter(named('a')), isTrue);
    expect(
      defaultRouteFilter(
        RawDialogRoute<void>(pageBuilder: (_, _, _) => const SizedBox()),
      ),
      isFalse,
    );
    expect(defaultRouteFilter(null), isFalse);
    expect(defaultNameExtractor(const RouteSettings(name: '/a')), '/a');
    expect(defaultNameExtractor(const RouteSettings()), isNull);
  });

  group('SupabaseCrashlyticsObserver()', () {
    late FailingStore store;

    setUp(() {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = store = FailingStore();
    });

    testWidgets('records nothing before initialize', (tester) async {
      await pumpApp(tester, navigatorObserver: SupabaseCrashlyticsObserver());

      expect(find.text('/'), findsOneWidget);
      expect(CrashlyticsCore.current, isNull);
    });

    testWidgets('a screen view that cannot be stored is only printed', (
      tester,
    ) async {
      final core = await startCore(tester, [AnalyticsModule()]);
      final printed = <String>[];
      final print = debugPrint;
      debugPrint = (message, {wrapWidth}) => printed.add(message ?? '');
      try {
        store.failing = true;
        await pumpApp(tester, navigatorObserver: SupabaseCrashlyticsObserver());
      } finally {
        debugPrint = print;
        store.failing = false;
      }

      expect(tester.takeException(), isNull);
      expect(printed.single, contains('storage is full'));
      await disposeCore(tester, core);
    });

    testWidgets('only sets the route without the analytics module', (
      tester,
    ) async {
      final core = await startCore(tester, const []);

      await pumpApp(tester, navigatorObserver: SupabaseCrashlyticsObserver());

      expect(core.currentRoute, '/');
      expect(core.queuedItems, isEmpty);
      await disposeCore(tester, core);
    });
  });
}

/// Storage that throws on writes while [failing], as a full `localStorage`
/// does on the web.
class FailingStore extends InMemorySharedPreferencesStore {
  FailingStore() : super.empty();

  bool failing = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) => failing
      ? Future.error(StateError('storage is full'))
      : super.setValue(valueType, key, value);
}
