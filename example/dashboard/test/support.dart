// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/filter.dart';

import 'fake_backend.dart';

/// The range of the SQL fixture: 2026-03-01 to 2026-03-03.
final march = DashFilter(
  from: DateTime.utc(2026, 3, 1),
  to: DateTime.utc(2026, 3, 4),
  label: 'March',
);

/// A window large enough that every section of a page is built.
void useLargeWindow(WidgetTester tester) {
  tester.view.physicalSize = const Size(1600, 4000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// Shows [page] as the shell does, and waits for its data.
Future<void> pumpPage(WidgetTester tester, Widget page) async {
  useLargeWindow(tester);
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: page)));
  await tester.pumpAndSettle();
}

/// Opens page 2 of the list in [page], read by `crashlytics_dash_<name>`
/// with its rows under [rows], just as a row leaves it: page 2 comes back
/// empty. Expects the list to go back to page 1, where [firstRow] is,
/// instead of saying [empty].
Future<void> expectBackFromAnEmptyPage(
  WidgetTester tester,
  FakeBackend backend,
  Widget page, {
  required String name,
  required String rows,
  required String firstRow,
  required String empty,
}) async {
  final firstPage = backend.answers[name]! as Map<String, dynamic>;
  var total = 51;
  backend.answers[name] = (Map<String, Object?> p) => p['p_offset'] == 0
      ? {...firstPage, 'total': total}
      : {...firstPage, 'total': total, rows: <Object>[]};
  await pumpPage(tester, page);
  // A row leaves the list: page 2 now starts past its end.
  total = 50;
  await tester.tap(find.byTooltip('Next page'));
  await tester.pumpAndSettle();

  expect(
    [
      for (final (n, p) in backend.calls)
        if (n == name) p['p_offset'],
    ],
    [0, 50, 0],
  );
  expect(find.text(empty), findsNothing);
  expect(find.text(firstRow), findsOneWidget);
}
