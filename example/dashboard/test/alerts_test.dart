import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/alerts.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'fake_backend.dart';
import 'support.dart';

void main() {
  late FakeBackend backend;

  setUp(() {
    backend = FakeBackend(userId: 'u-1');
    backend.answers['set_alert_target'] = {'id': 3};
  });

  Future<void> open(WidgetTester tester) =>
      pumpPage(tester, ListView(children: [AlertsSection(backend: backend)]));

  Future<void> save(WidgetTester tester) async {
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
  }

  int reads() => backend.calls.where((c) => c.$1 == 'alert_targets').length;

  testWidgets('adds a target', (tester) async {
    await open(tester);
    await tester.tap(find.text('Add a target'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'e-mail');
    // Only an endpoint of one's own takes headers.
    expect(find.byType(TextField), findsNWidgets(2));
    await tester.tap(find.text('Slack'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Any HTTPS endpoint').last);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Webhook URL'),
      ' https://acme.dev/mail ',
    );
    final headers = find.widgetWithText(TextField, 'HTTP headers, as JSON');
    await tester.enterText(headers, '{"x-key"}');
    await save(tester);
    expect(find.text('The headers are not valid JSON.'), findsOneWidget);

    await tester.enterText(headers, '{"x-key": "k"}');
    await tester.ensureVisible(find.text('Fatal issues only'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Closed issues that come back'));
    await tester.tap(find.text('Traces slower than a rule set in SQL'));
    await tester.tap(find.text('Fatal issues only'));
    await save(tester);
    expect(backend.last('set_alert_target'), {
      'p_id': null,
      'p_name': 'e-mail',
      'p_kind': 'webhook',
      'p_url': 'https://acme.dev/mail',
      'p_headers': {'x-key': 'k'},
      'p_events': ['new', 'velocity'],
      'p_fatal_only': true,
      'p_enabled': true,
    });
    expect(find.byType(AlertDialog), findsNothing);
    expect(reads(), 2);
  });

  testWidgets('changes a target without its URL or headers; a refusal keeps '
      'the form open', (tester) async {
    await open(tester);
    expect(
      find.text('https://ci.acme.dev/…mail\nnew · fatal only · off'),
      findsOneWidget,
    );
    await tester.tap(find.text('mail'));
    await tester.pumpAndSettle();
    expect(
      find.text('Leave empty to keep https://ci.acme.dev/…mail'),
      findsOneWidget,
    );
    await tester.tap(find.text('On'));
    backend.answers['set_alert_target'] = const PostgrestException(
      message: 'crashlytics: invalid kind',
      code: '22023',
    );
    await save(tester);
    expect(find.text('crashlytics: invalid kind (22023)'), findsOneWidget);

    backend.answers['set_alert_target'] = {'id': 2};
    await save(tester);
    expect(backend.last('set_alert_target'), {
      'p_id': 2,
      'p_name': 'mail',
      'p_kind': 'webhook',
      'p_events': ['new'],
      'p_fatal_only': true,
      'p_enabled': true,
    });
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('the form stays open on a tap outside, and until a save is '
      'answered', (tester) async {
    await open(tester);
    await tester.tap(find.text('Add a target'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    final answer = Completer<Map<String, dynamic>>();
    backend.answers['set_alert_target'] = answer.future;
    await tester.tap(find.text('Save'));
    await tester.pump();
    await tester.tap(find.text('Cancel'));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    answer.complete({'id': 3});
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(reads(), 2);
  });

  testWidgets('why a save failed is seen on a small screen', (tester) async {
    await open(tester);
    await tester.tap(find.text('mail'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(360, 400);
    await tester.pumpAndSettle();
    backend.answers['set_alert_target'] = const PostgrestException(
      message: 'crashlytics: invalid kind',
      code: '22023',
    );
    await save(tester);
    expect(
      find.text('crashlytics: invalid kind (22023)').hitTestable(),
      findsOneWidget,
    );
  });

  testWidgets('sends a test, and says when nothing can be sent', (
    tester,
  ) async {
    backend.answers['test_alert_target'] = {'status': 'sent'};
    await open(tester);
    await tester.tap(find.byTooltip('Send a test to mail'));
    await tester.pumpAndSettle();
    expect(backend.last('test_alert_target'), {'p_id': 2});
    expect(find.textContaining('Test queued for mail.'), findsOneWidget);

    ScaffoldMessenger.of(
      tester.element(find.byType(AlertsSection)),
    ).clearSnackBars();
    backend.answers['test_alert_target'] = {'status': 'no_sender'};
    await tester.tap(find.byTooltip('Send a test to mail'));
    await tester.pumpAndSettle();
    expect(find.text('Not sent: pg_net is not enabled'), findsOneWidget);
  });

  testWidgets('deletes a target once confirmed', (tester) async {
    backend.answers['delete_alert_target'] = {'id': 1};
    await open(tester);
    await tester.tap(find.byTooltip('Delete mobile team'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(
      backend.calls.map((c) => c.$1),
      isNot(contains('delete_alert_target')),
    );

    await tester.tap(find.byTooltip('Delete mobile team'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(backend.last('delete_alert_target'), {'p_id': 1});
    expect(reads(), 2);
  });

  testWidgets('a deletion answered late: not sent twice, and no error once '
      'the page is gone', (tester) async {
    final answer = Completer<Map<String, dynamic>>();
    backend.answers['delete_alert_target'] = answer.future;
    await open(tester);
    await tester.tap(find.byTooltip('Delete mobile team'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Delete mobile team'));
    await tester.tap(find.byTooltip('Send a test to mobile team'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      backend.calls.map((c) => c.$1),
      isNot(contains('test_alert_target')),
    );

    await pumpPage(tester, const SizedBox());
    answer.complete({'id': 1});
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(reads(), 1);
  });

  testWidgets('says when no job looks for what a target gets', (tester) async {
    final d = backend.answers['alert_targets']! as Map<String, dynamic>;
    final target =
        (d['targets'] as List<dynamic>).first as Map<String, dynamic>;
    final note = find.textContaining('enable pg_cron');
    for (final (job, event, shown) in [
      (false, 'velocity', findsOneWidget),
      (false, 'trace', findsOneWidget),
      (false, 'new', findsNothing),
      (true, 'velocity', findsNothing),
      // SQL from before the field.
      (null, 'velocity', findsNothing),
    ]) {
      d['threshold_job'] = job;
      target['events'] = [event];
      await pumpPage(tester, const SizedBox());
      await open(tester);
      expect(note, shown, reason: '$job, $event');
    }
  });

  testWidgets('says what keeps alerts from arriving, and what became of each', (
    tester,
  ) async {
    final d = backend.answers['alert_targets']! as Map<String, dynamic>;
    final alert = (d['alerts'] as List<dynamic>).single as Map<String, dynamic>;
    d
      ..['pg_net'] = false
      ..['dashboard_url'] = null
      ..['capped'] = 4
      ..['alerts'] = [
        alert,
        {...alert, 'status_code': 404},
        {...alert, 'status_code': null, 'error_msg': 'Timeout'},
        {...alert, 'status_code': null},
        {...alert, 'status': 'capped', 'status_code': null},
      ];
    await open(tester);
    expect(find.textContaining('enable pg_net'), findsOneWidget);
    expect(
      find.text(
        'update crashlytics_settings set dashboard_url = '
        "'https://example.com/supabase_crashlytics/';",
      ),
      findsOneWidget,
    );
    expect(find.textContaining('4 alerts of the last 24 hours'), findsOne);
    for (final outcome in [
      'delivered',
      'refused with HTTP 404',
      'failed: Timeout',
      'sent',
      'not sent: over max_alerts_per_hour',
    ]) {
      expect(
        find.textContaining(
          RegExp('mobile team · ${RegExp.escape(outcome)}\$'),
        ),
        findsOneWidget,
      );
    }
  });
}
