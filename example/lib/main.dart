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
