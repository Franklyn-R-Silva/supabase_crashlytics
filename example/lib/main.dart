import 'package:flutter/foundation.dart';
// shortcut: material.dart is deprecated after Flutter 3.47 for material_ui,
// which Flutter 3.35 (the floor CI analyzes this file on) does not have; move
// to material_ui when the floor does.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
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

/// Records an `http` trace for each request it sends, Supabase's included.
final httpClient = CrashlyticsHttpClient(http.Client());

/// Crashes the app natively with [kind] (`jvm`, `signal`, `nsexception` or
/// `anr`) through the plugin's test helper (docs/contract.md section 5).
Future<void> crashNatively(String kind) => const MethodChannel(
  'supabase_crashlytics',
).invokeMethod<void>('crash', {'kind': kind});

Future<void> main(List<String> args) => SupabaseCrashlytics.runGuarded(
  () async {
    SupabaseCrashlytics.markAppStart();
    WidgetsFlutterBinding.ensureInitialized();
    await SupabaseCrashlytics.initialize(
      SupabaseClient(supabaseUrl, supabaseKey, httpClient: httpClient),
      options: const CrashlyticsOptions(debugPrintReports: true),
    );
    // tool/e2e_android.sh passes a crash kind through FlutterActivity's
    // dart_entrypoint_args extra. Debug only: any app may start this activity.
    if (kDebugMode && args.isNotEmpty) {
      debugPrint('supabase_crashlytics_example: crash ${args.first}');
      await crashNatively(args.first);
    }
    runApp(const ExampleApp());
  },
);

/// Two named routes, so screen views and screen traces have names.
class ExampleApp extends StatelessWidget {
  /// The app.
  const ExampleApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'supabase_crashlytics',
    navigatorObservers: [SupabaseCrashlyticsObserver()],
    routes: {
      '/': (_) => const HomeScreen(),
      '/second': (_) => const SecondScreen(),
    },
  );
}

/// A button for each crash kind the platform has, an event, a custom trace
/// and an HTTP request.
class HomeScreen extends StatelessWidget {
  /// The first screen.
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final crashlytics = SupabaseCrashlytics.instance;
    final android = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
    final ios = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
    return Scaffold(
      appBar: AppBar(title: const Text('supabase_crashlytics')),
      body: ListView(
        children: [
          const ListTile(dense: true, title: Text('Crashes')),
          ListTile(title: const Text('Dart error'), onTap: crashlytics.crash),
          ListTile(
            title: const Text('Flutter error'),
            onTap: () => FlutterError.reportError(
              FlutterErrorDetails(
                exception: FlutterError('A test Flutter error.'),
                stack: StackTrace.current,
                library: 'supabase_crashlytics example',
              ),
            ),
          ),
          ListTile(
            title: const Text('Non-fatal error'),
            onTap: () async {
              try {
                int.parse('not a number');
              } on FormatException catch (error, stack) {
                await crashlytics.recordError(
                  error,
                  stack,
                  reason: 'while parsing a test value',
                );
              }
            },
          ),
          if (android)
            ListTile(
              title: const Text('JVM exception'),
              onTap: () => crashNatively('jvm'),
            ),
          if (android || ios)
            ListTile(
              title: const Text('Native signal'),
              onTap: () => crashNatively('signal'),
            ),
          if (ios)
            ListTile(
              title: const Text('NSException'),
              onTap: () => crashNatively('nsexception'),
            ),
          if (android)
            ListTile(
              title: const Text('ANR'),
              subtitle: const Text(
                'Hangs for 10 s; touch the screen meanwhile and close the app '
                'when Android asks',
              ),
              onTap: () => crashNatively('anr'),
            ),
          const ListTile(dense: true, title: Text('Analytics')),
          ListTile(
            title: const Text('Log an event'),
            onTap: () => SupabaseAnalytics.instance.logEvent(
              name: 'example_tap',
              parameters: {'button': 'log_event'},
            ),
          ),
          const ListTile(dense: true, title: Text('Performance')),
          ListTile(
            title: const Text('Custom trace'),
            onTap: () async {
              final trace = SupabasePerformance.instance.newTrace(
                'example_work',
              );
              await trace.start();
              await Future<void>.delayed(const Duration(milliseconds: 300));
              trace.setMetric('items', 3);
              await trace.stop();
            },
          ),
          ListTile(
            title: const Text('HTTP request'),
            onTap: () async {
              try {
                await httpClient.get(
                  Uri.parse('$supabaseUrl/auth/v1/health'),
                  headers: {'apikey': supabaseKey},
                );
              } on Exception catch (error) {
                // Recorded all the same, as status 0 with the error's type.
                debugPrint('supabase_crashlytics_example: $error');
              }
            },
          ),
          const ListTile(dense: true, title: Text('Navigation')),
          ListTile(
            title: const Text('Open the second screen'),
            onTap: () => Navigator.pushNamed(context, '/second'),
          ),
        ],
      ),
    );
  }
}

/// The second named route.
class SecondScreen extends StatelessWidget {
  /// The second screen.
  const SecondScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Second screen')),
    body: const Center(child: Text('A second route, for screen views.')),
  );
}
