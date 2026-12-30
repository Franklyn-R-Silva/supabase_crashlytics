// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_crashlytics_dashboard/main.dart';
import 'package:supabase_crashlytics_dashboard/src/backend.dart';
import 'package:supabase_crashlytics_dashboard/src/filter.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show
        AuthException,
        AuthRetryableFetchException,
        OAuthProvider,
        PostgrestException;
import 'package:url_launcher/link.dart';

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

  Future<void> start(WidgetTester tester, {Object? fail, Uri? page}) async {
    useLargeWindow(tester);
    await tester.pumpWidget(
      DashboardApp(
        connect: (c) async {
          connected.add(c);
          if (fail != null) throw fail;
          return backend;
        },
        page: page,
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
      expect(find.textContaining('Continue with'), findsNothing);
    });

    testWidgets('a link to the Supabase dashboard is not a project URL', (
      tester,
    ) async {
      await start(tester);
      final url = find.widgetWithText(TextFormField, 'Project URL');
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Anon or publishable key'),
        'anon-key',
      );
      await tester.enterText(
        url,
        'https://supabase.com/dashboard/org/yqsryvwytbsuuarccohc',
      );
      await tester.tap(find.text('Connect'));
      await tester.pump();
      expect(
        find.textContaining('That is the Supabase dashboard'),
        findsOneWidget,
      );
      expect(connected, isEmpty);

      // A link to a project names it: that is enough for its URL.
      await tester.enterText(
        url,
        'https://supabase.com/dashboard/project/abcdefghij/settings/api',
      );
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();
      expect(connected.single.url, 'https://abcdefghij.supabase.co');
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

    testWidgets('offers to save the password only once it worked, and shows '
        'it on request', (tester) async {
      await start(tester);
      bool saved() => tester.testTextInput.log.any(
        (c) => c.method == 'TextInput.finishAutofillContext' && c.arguments,
      );
      final password = find.widgetWithText(TextField, 'Password');
      expect(tester.widget<TextField>(password).obscureText, isTrue);
      await tester.tap(find.byTooltip('Show password'));
      await tester.pump();
      expect(tester.widget<TextField>(password).obscureText, isFalse);

      await signIn(tester, 'wrong');
      expect(saved(), isFalse);
      await signIn(tester, 'secret');
      expect(saved(), isTrue);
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

    testWidgets('without an e-mail, says so', (tester) async {
      await start(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'Sign in'));
      await tester.pump();
      expect(find.text('Enter your e-mail first.'), findsOneWidget);
      expect(backend.magicLinks, isEmpty);
    });

    testWidgets('offers only the providers the project has on', (tester) async {
      backend.oauthProviders = [OAuthProvider.github];
      await start(tester);
      expect(find.text('Continue with Google'), findsNothing);
      await tester.tap(find.text('Continue with GitHub'));
      await tester.pumpAndSettle();
      expect(backend.oauthSignIns, [OAuthProvider.github]);
    });

    testWidgets('a link that failed says why, once: a reload does not repeat '
        'it', (tester) async {
      await start(tester);
      expect(backend.returnUrlCleared, isFalse);
      backend.failAuth(Exception('Email link is invalid or has expired'));
      await tester.pumpAndSettle();
      expect(
        find.text('Exception: Email link is invalid or has expired'),
        findsOneWidget,
      );
      expect(backend.returnUrlCleared, isTrue);
    });

    testWidgets(
      'a link the network failed is kept, for a reload to try again',
      (tester) async {
        await start(tester);
        backend.failAuth(
          AuthRetryableFetchException(message: 'Failed to fetch'),
        );
        await tester.pumpAndSettle();
        expect(find.text('Failed to fetch'), findsOneWidget);
        expect(backend.returnUrlCleared, isFalse);
      },
    );

    testWidgets('the link of an alert opens its issue after sign-in, once', (
      tester,
    ) async {
      await start(tester, page: Uri.parse('https://example.com/?issue=42'));
      expect(backend.calls, isEmpty);
      // A sign-in link comes back to a new page, without the query.
      await tester.pumpWidget(const SizedBox());
      await start(tester, page: Uri.parse('https://example.com/?code=c0de'));
      await signIn(tester, 'secret');
      expect(backend.last('issue')['p_issue_id'], 42);
      expect(backend.returnUrlCleared, isTrue);
      expect(find.text('cart.dart - CartPage.build'), findsOneWidget);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Overview'), findsWidgets);
      await tester.pumpWidget(const SizedBox());
      await start(tester);
      expect(backend.calls.where((c) => c.$1 == 'issue'), hasLength(1));
    });

    testWidgets('the link of a trace alert opens the Performance page after '
        'sign-in, once', (tester) async {
      await start(
        tester,
        page: Uri.parse('https://example.com/?page=performance'),
      );
      await signIn(tester, 'secret');
      expect(backend.last('performance'), isNotEmpty);
      expect(backend.returnUrlCleared, isTrue);
      await tester.pumpWidget(const SizedBox());
      await start(tester);
      expect(backend.calls.where((c) => c.$1 == 'performance'), hasLength(1));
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

    testWidgets('on a phone, every page fits, with the pages at the bottom', (
      tester,
    ) async {
      await start(tester);
      // A layout overflow fails the test: the pages must fit 390 px.
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(find.byType(NavigationRail), findsNothing);
      for (final page in [
        'Crashes',
        'Analytics',
        'Performance',
        'Live',
        'Settings',
        'Overview',
      ]) {
        await tester.tap(find.text(page).last);
        await tester.pumpAndSettle();
        if (page == 'Analytics') {
          // The event rows used to be left out on a phone.
          expect(find.text('4 events · 3 users'), findsOneWidget);
        }
      }
    });

    testWidgets('on a phone on its side, every page can be reached', (
      tester,
    ) async {
      await start(tester);
      tester.view.physicalSize = const Size(844, 340);
      await tester.pumpAndSettle();
      final settings = find.text('Settings');
      await tester.ensureVisible(settings);
      await tester.pumpAndSettle();
      await tester.tap(settings);
      await tester.pumpAndSettle();
      expect(find.text('Source links'), findsOneWidget);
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

    testWidgets('reads the source link template once, and uses the one saved '
        'on the Settings page', (tester) async {
      final crash =
          (backend.answers['issue']! as Map<String, dynamic>)['crash']
              as Map<String, dynamic>;
      crash['frames'] = [
        {
          'file': 'package:shop/cart.dart',
          'line': 42,
          'package': 'shop',
          'in_app': true,
        },
      ];
      Future<String> linkOfAnIssue() async {
        await tester.tap(find.text('Crashes').first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('cart.dart - CartPage.build'));
        await tester.pumpAndSettle();
        final uri = tester.widget<Link>(find.byType(Link)).uri;
        await tester.pageBack();
        await tester.pumpAndSettle();
        return uri.toString();
      }

      await start(tester);
      const lib = 'https://github.com/acme/shop/blob/v1.4.0/lib';
      expect(await linkOfAnIssue(), '$lib/cart.dart#L42');
      expect(await linkOfAnIssue(), '$lib/cart.dart#L42');
      expect(backend.calls.where((c) => c.$1 == 'settings'), hasLength(1));

      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('All platforms'), findsNothing);
      backend.answers['set_settings'] = {
        'source_url_template': 'https://git.acme.dev/{path}?l={line}',
      };
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(await linkOfAnIssue(), 'https://git.acme.dev/cart.dart?l=42');
    });

    testWidgets('a source link typed but not saved outlives a visit to another '
        'page', (tester) async {
      await start(tester);
      Future<void> go(String page) async {
        await tester.tap(find.text(page).first);
        await tester.pumpAndSettle();
      }

      const draft = 'https://git.acme.dev/{path}?l={line}';
      await go('Settings');
      await tester.enterText(find.byType(TextField), draft);
      await go('Crashes');
      await go('Settings');
      expect(find.widgetWithText(TextField, draft), findsOneWidget);

      // Saved: the page shows what the database has again.
      backend.answers['set_settings'] = {'source_url_template': draft};
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      await go('Crashes');
      await go('Settings');
      expect(find.widgetWithText(TextField, draft), findsNothing);
    });

    testWidgets('a project with older SQL shows frames without links', (
      tester,
    ) async {
      backend.answers['settings'] = const PostgrestException(
        message: 'Could not find the function',
        code: 'PGRST202',
      );
      final crash =
          (backend.answers['issue']! as Map<String, dynamic>)['crash']
              as Map<String, dynamic>;
      crash['frames'] = [
        {
          'file': 'package:shop/cart.dart',
          'line': 42,
          'package': 'shop',
          'in_app': true,
        },
      ];
      await start(tester);
      await tester.tap(find.text('Crashes').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('cart.dart - CartPage.build'));
      await tester.pumpAndSettle();
      expect(find.text('#0  package:shop/cart.dart:42'), findsOneWidget);
      expect(find.byType(Link), findsNothing);

      // Whatever failed, the next issue opened tries again.
      backend.answers['settings'] = fixtures()['settings']!;
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('cart.dart - CartPage.build'));
      await tester.pumpAndSettle();
      expect(find.byType(Link), findsOneWidget);
    });
  });

  test('a range of the last days is whole UTC days, today included', () {
    final week = DashFilter.lastDays(7, now: DateTime.utc(2026, 3, 3, 15));
    expect(week.from, DateTime.utc(2026, 2, 25));
    expect(week.to, DateTime.utc(2026, 3, 4));
    expect(DashFilter.lastDays(1).label, 'Today');
  });

  group('reading the auth settings', () {
    const connection = Connection('https://abc.supabase.co', 'anon-key');

    test('lists Google and GitHub when they are on, sending the key', () async {
      late http.Request sent;
      final providers = await readOAuthProviders(
        connection,
        client: MockClient((r) async {
          sent = r;
          return http.Response(
            '{"external": {"google": false, "github": true, "apple": true}}',
            200,
          );
        }),
      );
      expect(providers, [OAuthProvider.github]);
      expect(sent.url.toString(), 'https://abc.supabase.co/auth/v1/settings');
      expect(sent.headers['apikey'], 'anon-key');
    });

    test(
      'says what to fix when no project answers or the key is refused',
      () async {
        Future<String> failure(MockClientHandler answer) async {
          try {
            await readOAuthProviders(connection, client: MockClient(answer));
          } on ConnectionFailed catch (e) {
            return e.message;
          }
          fail('connected');
        }

        const noProject = 'Could not reach a Supabase project';
        expect(
          await failure((_) async => throw http.ClientException('fetch')),
          startsWith(noProject),
        );
        expect(
          await failure((_) async => http.Response('<html></html>', 200)),
          startsWith(noProject),
        );
        expect(
          await failure((_) async => http.Response('{}', 404)),
          startsWith(noProject),
        );
        expect(
          await failure((_) async => http.Response('{}', 401)),
          startsWith('The project refused the key'),
        );
      },
    );
  });

  test('a sign-in comes back to the same address however the page was '
      'opened', () {
    const url = 'https://example.com/supabase_crashlytics/';
    for (final page in [
      url,
      '${url}index.html',
      '$url?code=x',
      '${url}index.html?error=access_denied#error=access_denied',
    ]) {
      expect('${dashboardUrl(Uri.parse(page))}', url, reason: page);
    }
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
    expect(
      describeError(
        const AuthException(
          'Code verifier could not be found in local storage.',
        ),
      ),
      startsWith("This sign-in link can't be used here."),
    );
    expect(describeError(Exception('x')), 'Exception: x');
  });
}
