import 'dart:async';

import 'package:fl_chart/fl_chart.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/overview.dart';
import 'package:supabase_crashlytics_dashboard/src/widgets.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'fake_backend.dart';
import 'support.dart';

void main() {
  late FakeBackend backend;

  setUp(() => backend = FakeBackend(userId: 'u-1'));

  testWidgets('shows crash-free rates, active users, crashes, issues and '
      'charts per day', (tester) async {
    await pumpPage(tester, OverviewPage(backend: backend, filter: march));

    expect(backend.last('overview'), march.params);
    for (final text in [
      '33.33%',
      '1 of 3',
      '66.67%',
      '4 of 6',
      '8',
      '2 fatal',
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    final purchase = find.widgetWithText(StatTile, 'purchase');
    for (final text in ['100.00%', '4 events · 3 users']) {
      expect(
        find.descendant(of: purchase, matching: find.text(text)),
        findsOneWidget,
        reason: text,
      );
    }
    expect(find.text('Active users, 30 days'), findsOneWidget);
    expect(find.text('Regressed issues'), findsOneWidget);
    expect(find.byType(LineChart), findsNWidgets(2));
    expect(find.byType(BarChart), findsOneWidget);
    expect(
      find.bySemanticsLabel(
        RegExp('Crashes from 2026-03-01 to 2026-03-03: 2, 5, 1'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('Nothing was recorded'), findsNothing);
  });

  testWidgets('the average engagement per session and per user', (
    tester,
  ) async {
    await pumpPage(tester, OverviewPage(backend: backend, filter: march));
    for (final (label, value) in [
      ('Engagement per session', '40s'),
      ('Engagement per user', '1m 20s'),
    ]) {
      expect(
        find.descendant(
          of: find.widgetWithText(StatTile, label),
          matching: find.text(value),
        ),
        findsOneWidget,
        reason: label,
      );
    }
  });

  testWidgets('no engagement time while no app version sends it', (
    tester,
  ) async {
    (backend.answers['overview']! as Map<String, dynamic>)['engagement_ms'] = {
      'per_session': 0,
      'per_user': 0,
    };
    await pumpPage(tester, OverviewPage(backend: backend, filter: march));
    expect(find.text('—'), findsNWidgets(2));
    expect(find.textContaining('0 for older apps'), findsNWidgets(2));
  });

  testWidgets('no engagement where the project has an older script', (
    tester,
  ) async {
    (backend.answers['overview']! as Map<String, dynamic>).remove(
      'engagement_ms',
    );
    await pumpPage(tester, OverviewPage(backend: backend, filter: march));
    expect(find.text('Crashes per day'), findsOneWidget);
    expect(find.textContaining('Engagement'), findsNothing);
  });

  testWidgets('users, sessions and crash-free users per country', (
    tester,
  ) async {
    final overview = backend.answers['overview']! as Map<String, dynamic>;
    (overview['countries'] as List<dynamic>).add({
      'country': null,
      'users': 3,
      'crash_free_users': 2,
      'sessions': 7,
    });
    await pumpPage(tester, OverviewPage(backend: backend, filter: march));

    expect(
      [
        for (final row in tester.widget<Table>(find.byType(Table)).children)
          [
            for (final cell in row.children)
              ((cell as Padding).child! as Text).data,
          ],
      ],
      [
        ['Country', 'Users', 'Sessions', 'Crash-free users'],
        ['US', '2', '5', '0.00%'],
        ['BR', '1', '1', '100.00%'],
        ['(none)', '3', '7', '66.67%'],
      ],
    );
  });

  testWidgets('no number of Countries breaks on a phone with large text', (
    tester,
  ) async {
    await pumpPage(tester, OverviewPage(backend: backend, filter: march));
    tester.view.physicalSize = const Size(390, 4000);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    final table = find.byType(Table);
    await tester.scrollUntilVisible(
      table,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    double height(String text) => tester
        .getSize(find.descendant(of: table, matching: find.text(text)))
        .height;
    expect(height('100.00%'), height('BR'));
  });

  testWidgets('no Countries where the project has an older script', (
    tester,
  ) async {
    (backend.answers['overview']! as Map<String, dynamic>).remove('countries');
    await pumpPage(tester, OverviewPage(backend: backend, filter: march));
    expect(find.text('Crashes per day'), findsOneWidget);
    expect(find.text('Countries'), findsNothing);
  });

  testWidgets('a spinner while it loads', (tester) async {
    final answer = Completer<Map<String, dynamic>>();
    backend.answers['overview'] = answer.future;
    useLargeWindow(tester);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OverviewPage(backend: backend, filter: march),
        ),
      ),
    );
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    answer.complete(fixtures()['overview']! as Map<String, dynamic>);
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('33.33%'), findsOneWidget);
  });

  testWidgets('an error, and retry', (tester) async {
    backend.answers['overview'] = const PostgrestException(
      message: 'crashlytics: not an admin',
      code: '42501',
    );
    await pumpPage(tester, OverviewPage(backend: backend, filter: march));
    expect(find.text('crashlytics: not an admin (42501)'), findsOneWidget);

    backend.answers['overview'] = fixtures()['overview']!;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('33.33%'), findsOneWidget);
    expect(backend.calls, hasLength(2));
  });

  testWidgets('nothing in the range: says so, and no rates', (tester) async {
    backend.answers['overview'] = {
      'crash_free_users': {'total': 0, 'crash_free': 0, 'rate': null},
      'crash_free_sessions': {'total': 0, 'crash_free': 0, 'rate': null},
      'engagement_ms': {'per_session': null, 'per_user': null},
      'dau': 0,
      'wau': 0,
      'mau': 0,
      'crashes': 0,
      'fatal_crashes': 0,
      'new_issues': 0,
      'regressed_issues': 0,
      'daily': [
        {
          'day': '2026-03-01',
          'active_users': 0,
          'users': 0,
          'crash_free_users': 0,
          'sessions': 0,
          'crash_free_sessions': 0,
          'crashes': 0,
        },
      ],
    };
    await pumpPage(tester, OverviewPage(backend: backend, filter: march));
    expect(find.textContaining('Nothing was recorded'), findsOneWidget);
    expect(find.text('—'), findsNWidgets(4));
    expect(find.textContaining('Key events'), findsNothing);
  });
}
