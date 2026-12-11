// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/filter.dart';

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
