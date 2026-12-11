// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_crashlytics_dashboard/main.dart';
import 'package:supabase_crashlytics_dashboard/src/backend.dart';
import 'package:supabase_crashlytics_dashboard/src/filter.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthException, PostgrestException;

import 'fake_backend.dart';
import 'support.dart';

const _url = 'supabase_crashlytics_dashboard.url';
const _key = 'supabase_crashlytics_dashboard.anon_key';

void main() {
  late FakeBackend backend;
  late List<Connection> connected;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    backend = FakeBackend();
    connected = [];
  });

  Future<void> start(WidgetTester tester, {Object? fail}) async {
    useLargeWindow(tester);
    await tester.pumpWidget(
      DashboardApp(
        connect: (c) async {
          connected.add(c);
          if (fail != null) throw fail;
          return backend;
        },
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> signIn(WidgetTester tester, String password) async {
    await tester.enterText(
      find.widgetWithText(TextField, 'E-mail'),
      'alice@example.com',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      password,
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Sign in'));
    await tester.pumpAndSettle();
  }

  group('connection', () {
    testWidgets('checks the input, connects and keeps it in the browser', (
      tester,
    ) async {
      await start(tester);
      await tester.tap(find.text('Connect'));
      await tester.pump();
      expect(find.text('An http or https URL'), findsOneWidget);
      expect(find.text('The key is required'), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextFormField, 'Project URL'),
        ' https://abc.supabase.co/ ',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Anon or publishable key'),
        'anon-key',
      );
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();

      expect(connected.single.url, 'https://abc.supabase.co');
      expect(connected.single.anonKey, 'anon-key');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(_url), 'https://abc.supabase.co');
      expect(prefs.getString(_key), 'anon-key');
      expect(find.text('Sign in'), findsWidgets);
    });

    testWidgets('opens the kept connection at start', (tester) async {
      SharedPreferences.setMockInitialValues({
        _url: 'https://abc.supabase.co',
        _key: 'anon-key',
      });
      await start(tester);
      expect(connected.single.url, 'https://abc.supabase.co');
      expect(find.text('E-mail me a sign-in link'), findsOneWidget);
    });

    testWidgets('shows why a connection failed, and keeps nothing', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({
        _url: 'https://abc.supabase.co',
        _key: 'anon-key',
      });
      await start(tester, fail: Exception('no route to host'));
      expect(find.text('Exception: no route to host'), findsOneWidget);
      expect(
        find.widgetWithText(TextFormField, 'https://abc.supabase.co'),
        findsOneWidget,
      );
    });

    testWidgets('another project forgets this one', (tester) async {
      SharedPreferences.setMockInitialValues({
        _url: 'https://abc.supabase.co',
        _key: 'anon-key',
      });
      await start(tester);
      await tester.tap(find.text('Use another project'));
      await tester.pumpAndSettle();

      expect(backend.closed, isTrue);
      expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
      expect(find.text('Connect'), findsOneWidget);
    });
  });

  group('sign in', () {
    setUp(
      () => SharedPreferences.setMockInitialValues({
        _url: 'https://abc.supabase.co',
        _key: 'anon-key',
      }),
    );

    testWidgets('with a password: a wrong one says why, the right one opens '
        'the dashboard', (tester) async {
      await start(tester);
      await signIn(tester, 'wrong');
      expect(find.text('Exception: Invalid login credentials'), findsOneWidget);

      await signIn(tester, 'secret');
      expect(find.text('Overview'), findsWidgets);
      expect(find.text('alice@example.com'), findsOneWidget);
      expect(backend.calls.first.$1, 'overview');
    });

    testWidgets('with a magic link, back to this page', (tester) async {
      await start(tester);
      expect(
        find.textContaining('https://example.com/supabase_crashlytics/'),
        findsOneWidget,
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'E-mail'),
        'alice@example.com',
      );
      await tester.pump();
      await tester.tap(find.text('E-mail me a sign-in link'));
      await tester.pumpAndSettle();

      expect(backend.magicLinks, ['alice@example.com']);
      expect(
        find.text('Check alice@example.com for a sign-in link.'),
        findsOneWidget,
      );
    });

    testWidgets('a link that failed says why', (tester) async {
      await start(tester);
      backend.failAuth(Exception('Email link is invalid or has expired'));
      await tester.pumpAndSettle();
      expect(
        find.text('Exception: Email link is invalid or has expired'),
        findsOneWidget,
      );
    });

    testWidgets('signing out goes back to signing in', (tester) async {
      backend.userId = 'u-1';
      await start(tester);
      await tester.tap(find.byTooltip('Sign out'));
      await tester.pumpAndSettle();
      expect(find.text('E-mail me a sign-in link'), findsOneWidget);
    });
  });

  group('admins', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({
        _url: 'https://abc.supabase.co',
        _key: 'anon-key',
      });
      backend.userId = 'u-1';
    });

    testWidgets('a user who is not one sees the SQL that adds them', (
      tester,
    ) async {
      backend.admin = false;
      await start(tester);
      expect(find.text('You are not an admin yet'), findsOneWidget);
      expect(
        find.text("insert into crashlytics_admins (user_id) values ('u-1');"),
        findsOneWidget,
      );
      expect(backend.calls, isEmpty);

      backend.admin = true;
      await tester.tap(find.text('Check again'));
      await tester.pumpAndSettle();
      expect(find.byType(NavigationRail), findsOneWidget);
    });

    testWidgets('a project without the SQL says so', (tester) async {
      backend.adminError = Exception('function crashlytics_is_admin not found');
      await start(tester);
      expect(find.textContaining('crashlytics_is_admin not found'), findsOne);
      expect(find.textContaining('supabase/crashlytics.sql'), findsOne);

      backend.adminError = null;
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.byType(NavigationRail), findsOneWidget);
    });
  });

  group('the shell', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({
        _url: 'https://abc.supabase.co',
        _key: 'anon-key',
      });
      backend.userId = 'u-1';
    });

    testWidgets('every page reads with the same range and filters', (
      tester,
    ) async {
      await start(tester);
      final to = DashFilter.lastDays(7).to;
      expect(backend.last('overview'), {
        'p_from': to.subtract(const Duration(days: 7)).toIso8601String(),
        'p_to': to.toIso8601String(),
        'p_platform': null,
        'p_app_version': null,
      });

      await tester.tap(find.text('Last 7 days'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Last 30 days').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('All platforms'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('android').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'App version'),
        '1.4.0',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      final filtered = {
        'p_from': to.subtract(const Duration(days: 30)).toIso8601String(),
        'p_to': to.toIso8601String(),
        'p_platform': 'android',
        'p_app_version': '1.4.0',
      };
      expect(backend.last('overview'), filtered);
      for (final (page, name) in [
        ('Crashes', 'issues'),
        ('Analytics', 'events'),
        ('Performance', 'performance'),
      ]) {
        await tester.tap(find.text(page).first);
        await tester.pumpAndSettle();
        expect(backend.last(name), containsPair('p_platform', 'android'));
        expect(backend.last(name), containsPair('p_from', filtered['p_from']));
      }
      expect(backend.last('user_properties'), filtered);
    });
  });

  test('a range of the last days is whole UTC days, today included', () {
    final week = DashFilter.lastDays(7, now: DateTime.utc(2026, 3, 3, 15));
    expect(week.from, DateTime.utc(2026, 2, 25));
    expect(week.to, DateTime.utc(2026, 3, 4));
    expect(DashFilter.lastDays(1).label, 'Today');
  });

  test('database and auth errors show their message', () {
    expect(
      describeError(
        const PostgrestException(
          message: 'crashlytics: not an admin',
          code: '42501',
        ),
      ),
      'crashlytics: not an admin (42501)',
    );
    expect(describeError(const PostgrestException(message: 'down')), 'down');
    expect(
      describeError(const AuthException('Invalid login')),
      'Invalid login',
    );
    expect(describeError(Exception('x')), 'Exception: x');
  });
}
