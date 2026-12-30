import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/live.dart';

import 'fake_backend.dart';
import 'support.dart';

const _phone = '8f1c0000-0000-4000-8000-000000000001';
const _tablet = 'a2b30000-0000-4000-8000-000000000002';

Map<String, dynamic> _batch(
  String install,
  List<(String id, String type, String? name)> items, {
  Map<String, dynamic>? params,
}) => {
  'install_id': install,
  'platform': 'android',
  'items': [
    for (final (id, type, name) in items)
      {
        'id': id,
        'type': type,
        'name': name,
        'params': params,
        'app_version': '1.4.0',
        'at': '2026-03-01T10:30:05.5+00:00',
      },
  ],
};

void main() {
  late FakeBackend backend;
  setUp(() => backend = FakeBackend());

  Future<void> arrive(WidgetTester tester, Map<String, dynamic>? batch) async {
    backend.liveBatches.add(batch);
    await tester.pumpAndSettle();
  }

  List<String> titles(WidgetTester tester) => [
    for (final tile in tester.widgetList<ListTile>(find.byType(ListTile)))
      (tile.title! as Text).data!,
  ];

  testWidgets('shows the items as they arrive, newest first, a session once', (
    tester,
  ) async {
    await pumpPage(tester, LivePage(backend: backend));
    expect(find.text('Connecting…'), findsOneWidget);
    expect(find.textContaining('Nothing arrived yet'), findsNothing);
    await arrive(tester, null);
    expect(find.text('Listening'), findsOneWidget);
    expect(find.textContaining('Nothing arrived yet'), findsOneWidget);

    await arrive(
      tester,
      _batch(
        _phone,
        [('s', 'session', null), ('e1', 'event', 'purchase')],
        params: {'value': 9.9, 'currency': 'BRL'},
      ),
    );
    expect(titles(tester), ['purchase', 'session']);
    expect(
      find.text(
        'event · 10:30:05 UTC · android 1.4.0 · $_phone\n'
        'value: 9.9, currency: BRL',
      ),
      findsOneWidget,
    );

    await arrive(
      tester,
      _batch(_phone, [('c', 'crash', 'StateError'), ('s', 'session', null)]),
    );
    expect(titles(tester), ['session', 'StateError', 'purchase']);
  });

  testWidgets('filters by install id', (tester) async {
    await pumpPage(tester, LivePage(backend: backend));
    await arrive(tester, _batch(_phone, [('1', 'event', 'on_phone')]));
    await arrive(tester, _batch(_tablet, [('2', 'event', 'on_tablet')]));
    expect(titles(tester), ['on_tablet', 'on_phone']);

    await tester.enterText(find.byType(TextField), ' ${_phone.toUpperCase()} ');
    await tester.pumpAndSettle();
    expect(titles(tester), ['on_phone']);
    await arrive(tester, _batch(_tablet, [('3', 'event', 'on_tablet')]));
    expect(titles(tester), ['on_phone']);
  });

  testWidgets('other installs do not push out those of the filter', (
    tester,
  ) async {
    await pumpPage(tester, LivePage(backend: backend));
    await tester.enterText(find.byType(TextField), _phone);
    await arrive(tester, _batch(_phone, [('p', 'event', 'on_phone')]));
    await arrive(
      tester,
      _batch(_tablet, [
        for (var i = 0; i <= LiveFeed.maxItems; i++)
          ('t$i', 'event', 'on_tablet'),
      ]),
    );
    expect(titles(tester), ['on_phone']);

    // The filtered install has the same limit.
    await arrive(
      tester,
      _batch(_phone, [
        for (var i = 0; i < LiveFeed.maxItems; i++) ('$i', 'event', 'later'),
      ]),
    );
    expect(
      tester.widget<ListView>(find.byType(ListView)).semanticChildCount,
      LiveFeed.maxItems,
    );
  });

  testWidgets('pause freezes the list, resume shows what arrived meanwhile', (
    tester,
  ) async {
    await pumpPage(tester, LivePage(backend: backend));
    await arrive(tester, _batch(_phone, [('1', 'event', 'before')]));
    await tester.tap(find.text('Pause'));
    await arrive(tester, _batch(_phone, [('2', 'event', 'meanwhile')]));
    expect(titles(tester), ['before']);

    await tester.tap(find.text('Resume'));
    await tester.pumpAndSettle();
    expect(titles(tester), ['meanwhile', 'before']);
  });

  testWidgets('says why it is not connected, and listens again on Retry', (
    tester,
  ) async {
    await pumpPage(tester, LivePage(backend: backend));
    await arrive(tester, _batch(_phone, [('1', 'event', 'before')]));
    final first = backend.liveBatches..addError('no permission');
    await tester.pumpAndSettle();
    expect(find.text('Not connected'), findsOneWidget);
    expect(find.text('no permission'), findsOneWidget);
    expect(titles(tester), ['before']);
    await tester.tap(find.text('Pause'));
    await tester.pump();
    expect(find.text('Paused, and not connected'), findsOneWidget);
    expect(titles(tester), ['before']);
    await tester.tap(find.text('Resume'));

    backend.liveBatches = StreamController();
    await tester.tap(find.text('Retry'));
    await arrive(tester, null);
    expect(first.hasListener, isFalse);
    expect(titles(tester), ['before']);

    // Leaving the page stops listening: messages count against the quota.
    await tester.pumpWidget(const SizedBox());
    expect(backend.liveBatches.hasListener, isFalse);
  });

  testWidgets('off, it shows the SQL that turns it on and does not listen', (
    tester,
  ) async {
    backend.answers['settings'] = <String, dynamic>{'live_enabled': false};
    await pumpPage(tester, LivePage(backend: backend));
    expect(
      find.textContaining(
        'update crashlytics_settings set live_enabled = true;',
      ),
      findsOneWidget,
    );
    expect(backend.liveBatches.hasListener, isFalse);

    backend.answers['settings'] = <String, dynamic>{'live_enabled': true};
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Connecting…'), findsOneWidget);
  });

  testWidgets('the messages fit a phone with the text at 200%', (tester) async {
    await pumpPage(tester, LivePage(backend: backend));
    await arrive(tester, _batch(_phone, [('1', 'event', 'before')]));
    backend.liveBatches.addError('no permission');
    await tester.pumpAndSettle();
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    // With an app bar of 56, upright and on its side.
    for (final size in const [Size(390, 788), Size(844, 334)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(find.text('Retry').hitTestable(), findsOneWidget);
    }

    backend.answers['settings'] = <String, dynamic>{'live_enabled': false};
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: LivePage(backend: backend)),
      ),
    );
    for (final size in const [Size(390, 788), Size(844, 334)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.text('Retry').hitTestable(), findsOneWidget);
    }
  });

  testWidgets('a project with older SQL is told to run it', (tester) async {
    backend.answers['settings'] = <String, dynamic>{'retention_days': 90};
    await pumpPage(tester, LivePage(backend: backend));
    expect(find.textContaining('SQL is older than this page'), findsOneWidget);
  });
}
