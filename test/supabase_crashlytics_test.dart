import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:supabase_crashlytics/src/analytics/analytics_module.dart';
import 'package:supabase_crashlytics/src/core/core.dart';
import 'package:supabase_crashlytics/src/crash/crash_module.dart';
import 'package:supabase_crashlytics/src/performance/performance_module.dart';
import 'package:supabase_crashlytics/supabase_crashlytics.dart';
import 'package:supabase_crashlytics/testing.dart';

class FailingStore extends SharedPreferencesStorePlatform {
  @override
  Future<Map<String, Object>> getAll() async => throw StateError('disk');

  @override
  Future<bool> clear() async => false;

  @override
  Future<bool> remove(String key) async => false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeCrashlyticsBackend backend;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Shop',
      packageName: 'com.example.shop',
      version: '2.0.1',
      buildNumber: '41',
      buildSignature: '',
    );
    backend = FakeCrashlyticsBackend();
  });

  tearDown(() async {
    await SupabaseCrashlytics.dispose();
    await backend.dispose();
  });

  test('instance is a StateError before initialize', () {
    expect(
      () => SupabaseCrashlytics.instance,
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('SupabaseCrashlytics.initialize(client)'),
        ),
      ),
    );
    expect(() => SupabaseAnalytics.instance, throwsStateError);
    expect(() => SupabasePerformance.instance, throwsStateError);
  });

  test(
    'initialize attaches crash, analytics and performance, in order',
    () async {
      await SupabaseCrashlytics.initialize(backend.client);
      final core = CrashlyticsCore.instance;

      expect(core.modules.map((module) => module.runtimeType), [
        CrashModule,
        AnalyticsModule,
        PerformanceModule,
      ]);
      expect(core.app.package, 'com.example.shop');
      expect(core.device.platform, 'android');
      expect(SupabaseCrashlytics.instance, same(SupabaseCrashlytics.instance));
      expect(SupabaseAnalytics.instance, same(SupabaseAnalytics.instance));
      expect(SupabasePerformance.instance, same(SupabasePerformance.instance));
    },
  );

  test('initialize twice is a no-op, whatever the options', () async {
    const off = CrashlyticsOptions(analyticsCollectionEnabled: false);
    final first = SupabaseCrashlytics.initialize(backend.client);
    final meanwhile = SupabaseCrashlytics.initialize(
      backend.client,
      options: off,
    );
    expect(meanwhile, same(first));
    await first;
    final core = CrashlyticsCore.current;

    await SupabaseCrashlytics.initialize(backend.client, options: off);

    expect(CrashlyticsCore.current, same(core));
    expect(core!.options.analyticsCollectionEnabled, isTrue);
    expect(core.modules, hasLength(3));
  });

  test('dispose stops everything, and initialize can run again', () async {
    await SupabaseCrashlytics.initialize(backend.client);
    final first = CrashlyticsCore.current;
    await SupabaseCrashlytics.dispose();

    expect(CrashlyticsCore.current, isNull);
    expect(() => SupabaseCrashlytics.instance, throwsStateError);

    await SupabaseCrashlytics.initialize(backend.client);
    expect(CrashlyticsCore.current, isNot(same(first)));
    expect(CrashlyticsCore.current!.installId, first!.installId);
  });

  test('dispose during initialize waits for it', () async {
    final starting = SupabaseCrashlytics.initialize(backend.client);
    await SupabaseCrashlytics.dispose();
    await starting;

    expect(CrashlyticsCore.current, isNull);
  });

  test('the app start is the first markAppStart, else initialize', () async {
    SupabaseCrashlytics.markAppStart();
    final marked = DateTime.now();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    SupabaseCrashlytics.markAppStart();
    await SupabaseCrashlytics.initialize(backend.client);

    expect(CrashlyticsCore.instance.appStartedAt.isAfter(marked), isFalse);

    await SupabaseCrashlytics.dispose();
    await SupabaseCrashlytics.initialize(backend.client);
    expect(CrashlyticsCore.instance.appStartedAt.isAfter(marked), isTrue);
  });

  test(
    'a failed initialize leaves nothing behind and can be retried',
    () async {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = FailingStore();

      await expectLater(
        SupabaseCrashlytics.initialize(backend.client),
        throwsStateError,
      );
      expect(CrashlyticsCore.current, isNull);

      SharedPreferences.setMockInitialValues({});
      await SupabaseCrashlytics.initialize(backend.client);
      expect(CrashlyticsCore.current, isNotNull);
    },
  );

  test('registerWith has nothing to register', () {
    SupabaseCrashlytics.registerWith();
  });
}
