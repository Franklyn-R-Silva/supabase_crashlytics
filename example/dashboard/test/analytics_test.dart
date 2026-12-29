import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/analytics.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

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

  testWidgets('the star of an event marks and unmarks it as a key event', (
    tester,
  ) async {
    await pumpPage(tester, AnalyticsPage(backend: backend, filter: march));
    expect(find.byTooltip('Unmark as a key event'), findsOneWidget);

    await tester.tap(find.byTooltip('Mark as a key event'));
    await tester.pumpAndSettle();
    expect(backend.last('set_key_event'), {
      'p_name': 'screen_view',
      'p_key': true,
    });
    expect(find.byTooltip('Unmark as a key event'), findsNWidgets(2));

    await tester.tap(find.byTooltip('Unmark as a key event').first);
    await tester.pumpAndSettle();
    expect(backend.last('set_key_event'), {
      'p_name': 'purchase',
      'p_key': false,
    });
    expect(find.byTooltip('Mark as a key event'), findsOneWidget);

    backend.answers['set_key_event'] = const PostgrestException(
      message: 'crashlytics: not an admin',
      code: '42501',
    );
    await tester.tap(find.byTooltip('Mark as a key event'));
    await tester.pumpAndSettle();
    expect(find.text('crashlytics: not an admin (42501)'), findsOneWidget);
    expect(find.byTooltip('Mark as a key event'), findsOneWidget);
  });

  testWidgets('no star can be tapped while one is being saved', (tester) async {
    final saved = Completer<Map<String, dynamic>>();
    backend.answers['set_key_event'] = saved.future;
    await pumpPage(tester, AnalyticsPage(backend: backend, filter: march));
    await tester.tap(find.byTooltip('Mark as a key event'));
    await tester.pump();
    for (final star in tester.widgetList<IconButton>(
      find.ancestor(
        of: find.byIcon(Icons.star_border),
        matching: find.byType(IconButton),
      ),
    )) {
      expect(star.onPressed, isNull);
    }

    saved.complete({});
    await tester.pumpAndSettle();
    expect(find.byTooltip('Unmark as a key event'), findsNWidgets(2));
  });

  testWidgets('only the key events, from their first page', (tester) async {
    final all = backend.answers['events']! as Map<String, dynamic>;
    backend.answers['events'] = (Map<String, Object?> p) =>
        p['p_key_only'] == true
        ? {...all, 'total': 0, 'names': <Object>[]}
        : {...all, 'total': 51};
    await pumpPage(tester, AnalyticsPage(backend: backend, filter: march));
    await tester.tap(find.byTooltip('Next page'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('List key events only'));
    await tester.pumpAndSettle();

    expect(backend.last('events'), {
      ...march.params,
      'p_limit': 50,
      'p_offset': 0,
      'p_key_only': true,
    });
    expect(find.textContaining('No key events yet.'), findsOneWidget);

    await tester.tap(find.text('List key events only'));
    await tester.pumpAndSettle();
    expect(find.text('purchase'), findsOneWidget);
  });

  testWidgets('a project with the old SQL: the key events filter fails, and '
      'can be turned off', (tester) async {
    final all = backend.answers['events']! as Map<String, dynamic>;
    backend.answers['events'] = (Map<String, Object?> p) =>
        p.containsKey('p_key_only')
        ? throw const PostgrestException(message: 'old', code: 'PGRST202')
        : all;
    await pumpPage(tester, AnalyticsPage(backend: backend, filter: march));
    await tester.tap(find.text('List key events only'));
    await tester.pumpAndSettle();
    expect(find.textContaining('PGRST202'), findsOneWidget);
    expect(find.text('purchase'), findsNothing);

    await tester.tap(find.text('List key events only'));
    await tester.pumpAndSettle();
    expect(find.textContaining('PGRST202'), findsNothing);
    expect(find.text('purchase'), findsOneWidget);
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
