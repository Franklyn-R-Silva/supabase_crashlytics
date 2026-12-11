// shortcut: material.dart is deprecated after Flutter 3.47 for material_ui;
// kept like the example's until the dashboard's own work moves it there.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

void main() => runApp(const DashboardApp());

/// The supabase_crashlytics dashboard (docs/contract.md section 9).
class DashboardApp extends StatelessWidget {
  /// The app.
  const DashboardApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      title: 'supabase_crashlytics',
      home: Scaffold(
        body: Center(child: Text('supabase_crashlytics dashboard')),
      ),
    );
  }
}
