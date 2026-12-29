// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/crashes.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:url_launcher/link.dart';

import 'fake_backend.dart';
import 'support.dart';

void main() {
  late FakeBackend backend;

  setUp(() => backend = FakeBackend(userId: 'u-1'));

  group('the list', () {
    testWidgets('issues with their crashes and users in the range', (
      tester,
    ) async {
      await pumpPage(tester, CrashesPage(backend: backend, filter: march));

      expect(backend.last('issues'), {
        ...march.params,
        'p_status': null,
        'p_sort': 'crashes',
        'p_limit': 50,
        'p_offset': 0,
      });
      expect(find.text('checkout.dart - Checkout.pay'), findsOneWidget);
      expect(find.text('4 crashes\n1 users'), findsOneWidget);
      expect(find.text('3 crashes\n2 users'), findsOneWidget);
      expect(
        find.textContaining('regressed · last seen 2026-03-01 11:30 UTC'),
        findsOneWidget,
      );
      expect(find.byTooltip('Fatal'), findsOneWidget);
      expect(find.byTooltip('Non-fatal'), findsNWidgets(2));
    });

    testWidgets('by status, sorted by users', (tester) async {
      await pumpPage(tester, CrashesPage(backend: backend, filter: march));
      await tester.tap(find.text('Regressed'));
      await tester.pumpAndSettle();
      expect(backend.last('issues')['p_status'], 'regressed');
      await tester.tap(find.text('Most users'));
      await tester.pumpAndSettle();
      expect(backend.last('issues')['p_sort'], 'users');
      await tester.tap(find.text('All'));
      await tester.pumpAndSettle();
      expect(backend.last('issues')['p_status'], isNull);
    });

    testWidgets('pages of 50', (tester) async {
      (backend.answers['issues']! as Map<String, dynamic>)['total'] = 120;
      await pumpPage(tester, CrashesPage(backend: backend, filter: march));
      expect(find.text('1–50 of 120'), findsOneWidget);
      await tester.tap(find.byTooltip('Next page'));
      await tester.pumpAndSettle();
      expect(backend.last('issues')['p_offset'], 50);
      expect(find.text('51–100 of 120'), findsOneWidget);
      await tester.tap(find.byTooltip('Previous page'));
      await tester.pumpAndSettle();
      expect(backend.last('issues')['p_offset'], 0);
    });

    testWidgets('the last page emptied by a status change goes back to the '
        'last page with issues', (tester) async {
      final firstPage = backend.answers['issues']! as Map<String, dynamic>;
      firstPage['total'] = 51;
      await pumpPage(tester, CrashesPage(backend: backend, filter: march));
      await tester.tap(find.byTooltip('Next page'));
      await tester.pumpAndSettle();

      // Open the only issue of page 2 and close it: under "Open" it leaves
      // the list, which now has 50 issues, all on page 1.
      await tester.tap(find.byType(ListTile).first);
      await tester.pumpAndSettle();
      backend.answers['issues'] = (Map<String, Object?> p) => p['p_offset'] == 0
          ? {...firstPage, 'total': 50}
          : {'total': 50, 'issues': <Object>[]};
      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(
        [
          for (final (name, p) in backend.calls)
            if (name == 'issues') p['p_offset'],
        ],
        [0, 50, 50, 0],
      );
      expect(find.text('No crashes in this range.'), findsNothing);
      expect(find.text('cart.dart - CartPage.build'), findsOneWidget);
    });

    testWidgets('none in the range', (tester) async {
      backend.answers['issues'] = {'total': 0, 'issues': <Object>[]};
      await pumpPage(tester, CrashesPage(backend: backend, filter: march));
      expect(find.text('No crashes in this range.'), findsOneWidget);
    });

    testWidgets('opens an issue', (tester) async {
      await pumpPage(tester, CrashesPage(backend: backend, filter: march));
      await tester.tap(find.text('cart.dart - CartPage.build'));
      await tester.pumpAndSettle();
      expect(backend.last('issue'), {
        'p_issue_id': 1,
        ...march.params,
        'p_crash_id': null,
      });
      expect(find.text('Status and notes'), findsOneWidget);
    });
  });

  group('an issue', () {
    Future<void> open(WidgetTester tester) => pumpPage(
      tester,
      IssuePage(backend: backend, filter: march, issueId: 1),
    );

    testWidgets('its numbers, where it happens, and its latest crash with '
        'the symbolicated trace', (tester) async {
      await open(tester);
      expect(find.text('cart.dart - CartPage.build'), findsOneWidget);
      expect(find.text('Crashes in range'), findsOneWidget);
      expect(find.text('Pixel 8'), findsOneWidget);
      expect(find.text('15 (API 35)'), findsOneWidget);
      expect(find.text('Stack trace, symbolicated'), findsOneWidget);
      expect(
        find.text('#0 CartPage.build (package:shop/cart.dart:42:7)'),
        findsOneWidget,
      );
      expect(find.text('Reason: while loading the cart'), findsOneWidget);
      expect(find.text('screen: cart'), findsOneWidget);
      expect(
        find.text('2026-03-03 08:09 UTC  tapped checkout'),
        findsOneWidget,
      );
      expect(find.textContaining('user u-42'), findsOneWidget);

      await tester.tap(find.text('Show as sent'));
      await tester.pumpAndSettle();
      expect(find.text('#0 obfuscated frame'), findsOneWidget);
      expect(find.text('Stack trace, as sent'), findsOneWidget);
    });

    testWidgets('an obfuscated crash not symbolicated yet says how', (
      tester,
    ) async {
      final crash =
          (backend.answers['issue']! as Map<String, dynamic>)['crash']
              as Map<String, dynamic>;
      crash['symbolicated_stack_trace'] = null;
      await open(tester);
      expect(find.text('Stack trace'), findsOneWidget);
      expect(find.text('#0 obfuscated frame'), findsOneWidget);
      expect(find.textContaining('supabase_crashlytics:symbolize'), findsOne);
    });

    testWidgets('its frames, the app\'s own linked to the source; the raw '
        'trace is one click away', (tester) async {
      final crash =
          (backend.answers['issue']! as Map<String, dynamic>)['crash']
              as Map<String, dynamic>;
      crash['frames'] = [
        {
          'symbol': 'CartPage.build',
          'file': 'package:shop/cart.dart',
          'line': 42,
          'column': 7,
          'package': 'shop',
          'in_app': true,
        },
        {
          'symbol': 'StatelessElement.build',
          'file': 'package:flutter/src/widgets/framework.dart',
          'line': 5781,
          'column': 49,
          'package': 'flutter',
          'in_app': false,
        },
        {'module': 'libapp.so', 'offset': '0x1e26d7', 'in_app': true},
      ];
      Future<void> openWith(Future<String?>? template) => pumpPage(
        tester,
        IssuePage(
          key: UniqueKey(),
          backend: backend,
          filter: march,
          issueId: 1,
          sourceUrlTemplate: template,
        ),
      );
      const raw = '#0 CartPage.build (package:shop/cart.dart:42:7)';
      const own = '#0  CartPage.build  package:shop/cart.dart:42:7';

      await openWith(
        Future.value('https://github.com/acme/shop/blob/{version}/lib/{path}'),
      );
      final link = tester.widget<Link>(find.byType(Link));
      expect(
        link.uri.toString(),
        'https://github.com/acme/shop/blob/1.4.0/lib/cart.dart',
      );
      expect(link.target, LinkTarget.blank);
      expect(
        find.descendant(of: find.byType(Link), matching: find.text(own)),
        findsOneWidget,
      );
      expect(
        find.text(
          '#1  StatelessElement.build  '
          'package:flutter/src/widgets/framework.dart:5781:49',
        ),
        findsOneWidget,
      );
      expect(find.text('#2  libapp.so  0x1e26d7'), findsOneWidget);
      expect(find.text('Stack trace, symbolicated'), findsOneWidget);
      expect(find.text(raw), findsNothing);
      expect(find.text('Show as sent'), findsNothing);

      await tester.tap(find.text('Raw'));
      await tester.pumpAndSettle();
      expect(find.text(raw), findsOneWidget);
      expect(find.byType(Link), findsNothing);
      await tester.tap(find.text('Show as sent'));
      await tester.pumpAndSettle();
      expect(find.text('#0 obfuscated frame'), findsOneWidget);
      await tester.tap(find.text('Frames'));
      await tester.pumpAndSettle();
      expect(find.text('Stack trace, symbolicated'), findsOneWidget);

      await openWith(null);
      expect(find.text(own), findsOneWidget);
      expect(find.byType(Link), findsNothing);
    });

    testWidgets('lists its crashes; one opens whole', (tester) async {
      await open(tester);
      expect(backend.last('issue_crashes'), {
        'p_issue_id': 1,
        ...march.params,
        'p_limit': 50,
        'p_offset': 0,
      });
      await tester.tap(find.text('2026-03-02 09:30 UTC · RangeError'));
      await tester.pumpAndSettle();
      expect(backend.last('issue')['p_crash_id'], 'k3');
    });

    testWidgets('Raw stays chosen from one crash to the next', (tester) async {
      ((backend.answers['issue']! as Map<String, dynamic>)['crash']
          as Map<String, dynamic>)['frames'] = [
        {'module': 'libapp.so', 'offset': '0x1e26d7', 'in_app': true},
      ];
      await open(tester);
      expect(find.text('#0  libapp.so  0x1e26d7'), findsOneWidget);
      await tester.tap(find.text('Raw'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('2026-03-02 09:30 UTC · RangeError'));
      await tester.pumpAndSettle();
      expect(backend.last('issue')['p_crash_id'], 'k3');
      expect(find.text('#0  libapp.so  0x1e26d7'), findsNothing);
    });

    testWidgets('a page of its crashes emptied meanwhile goes back to the '
        'last page with crashes', (tester) async {
      await expectBackFromAnEmptyPage(
        tester,
        backend,
        IssuePage(backend: backend, filter: march, issueId: 1),
        name: 'issue_crashes',
        rows: 'crashes',
        firstRow: '2026-03-02 09:30 UTC · RangeError',
        empty: 'None.',
      );
    });

    testWidgets('no crash in the range', (tester) async {
      (backend.answers['issue']! as Map<String, dynamic>)['crash'] = null;
      backend.answers['issue_crashes'] = {'total': 0, 'crashes': <Object>[]};
      await open(tester);
      expect(
        find.text('No crash of this issue in this range.'),
        findsOneWidget,
      );
      expect(find.text('None.'), findsOneWidget);
    });

    testWidgets('sets its status and notes, then reads it again', (
      tester,
    ) async {
      await open(tester);
      await tester.tap(find.text('Open').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Closed').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Notes'),
        'fixed in 1.4.1',
      );
      final reads = backend.calls.where((c) => c.$1 == 'issue').length;
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(backend.last('set_issue'), {
        'p_issue_id': 1,
        'p_status': 'closed',
        'p_notes': 'fixed in 1.4.1',
      });
      expect(find.text('Saved'), findsOneWidget);
      expect(backend.calls.where((c) => c.$1 == 'issue'), hasLength(reads + 1));
    });

    testWidgets('an unchanged status is not sent; a failed save says why', (
      tester,
    ) async {
      backend.answers['set_issue'] = const PostgrestException(
        message: 'crashlytics: notes longer than 10000 characters',
        code: '22023',
      );
      await open(tester);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(backend.last('set_issue'), {
        'p_issue_id': 1,
        'p_status': null,
        'p_notes': '',
      });
      expect(
        find.text('crashlytics: notes longer than 10000 characters (22023)'),
        findsOneWidget,
      );
    });
  });
}
