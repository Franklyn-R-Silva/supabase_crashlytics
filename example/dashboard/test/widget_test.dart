import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/main.dart';

void main() {
  testWidgets('shows the dashboard', (tester) async {
    await tester.pumpWidget(const DashboardApp());

    expect(find.text('supabase_crashlytics dashboard'), findsOneWidget);
  });
}
