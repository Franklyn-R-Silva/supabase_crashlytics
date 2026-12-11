// shortcut: material.dart is deprecated after Flutter 3.47 for material_ui,
// which Flutter 3.35 (the floor CI analyzes this file on) does not have; move
// to material_ui when the floor does.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_crashlytics/supabase_crashlytics.dart';

// From --dart-define; see README.md. The placeholders let the app build and
// start without a project: items then stay queued on the device.
const supabaseUrl = String.fromEnvironment(
  'SUPABASE_URL',
  defaultValue: 'https://your-project.supabase.co',
);
const supabaseKey = String.fromEnvironment(
  'SUPABASE_ANON_KEY',
  defaultValue: 'your-anon-key',
);

Future<void> main() async {
  SupabaseCrashlytics.markAppStart();
  WidgetsFlutterBinding.ensureInitialized();
  await SupabaseCrashlytics.initialize(
    SupabaseClient(supabaseUrl, supabaseKey),
    options: const CrashlyticsOptions(debugPrintReports: true),
  );
  runApp(
    const MaterialApp(
      home: Scaffold(body: Center(child: Text('supabase_crashlytics'))),
    ),
  );
}
