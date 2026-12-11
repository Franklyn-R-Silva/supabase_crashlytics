import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/analytics.dart';

import 'fake_backend.dart';
import 'support.dart';

void main() {
  late FakeBackend backend;

  setUp(() => backend = FakeBackend(userId: 'u-1'));

  testWidgets('events per day and by name, and user properties', (
    tester,
  ) async {
    await pumpPage(tester, AnalyticsPage(backend: backend, filter: march));

    expect(backend.last('events'), {
      ...march.params,
      'p_limit': 50,
      'p_offset': 0,
    });
    expect(backend.last('user_properties'), march.params);
    expect(find.text('7'), findsOneWidget);
    expect(find.text('4 events · 3 users'), findsOneWidget);
    expect(find.text('3 events · 3 users'), findsOneWidget);
    expect(find.text('plan · 3 of 3 users'), findsOneWidget);
    expect(find.text('pro'), findsOneWidget);
    expect(find.text('level · 1 of 3 users'), findsOneWidget);
  });

  testWidgets('a page of event names emptied meanwhile goes back to the '
      'last page with names', (tester) async {
    await expectBackFromAnEmptyPage(
      tester,
      backend,
      AnalyticsPage(backend: backend, filter: march),
      name: 'events',
      rows: 'names',
      firstRow: 'purchase',
      empty:
          'No events in this range. Apps log them with '
          'SupabaseAnalytics.instance.logEvent.',
    );
  });

  testWidgets('nothing in the range', (tester) async {
    backend.answers['events'] = {
      'events': 0,
      'users': 0,
      'daily': <Object>[],
      'total': 0,
      'names': <Object>[],
    };
    backend.answers['user_properties'] = {'users': 0, 'properties': <Object>[]};
    await pumpPage(tester, AnalyticsPage(backend: backend, filter: march));
    expect(find.textContaining('No events in this range.'), findsOneWidget);
    expect(find.text('No user properties set.'), findsOneWidget);
  });

  testWidgets('an event: per day and its parameters', (tester) async {
    await pumpPage(tester, AnalyticsPage(backend: backend, filter: march));
    await tester.tap(find.text('purchase'));
    await tester.pumpAndSettle();

    expect(backend.last('event'), {'p_name': 'purchase', ...march.params});
    expect(find.text('currency · in 4 events'), findsOneWidget);
    expect(find.text('BRL'), findsOneWidget);
    expect(find.text('value · in 4 events'), findsOneWidget);
    expect(find.text('10'), findsOneWidget);
    expect(find.text('true'), findsOneWidget);
  });
}
