import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_crashlytics/src/core/core.dart';
import 'package:supabase_crashlytics/supabase_crashlytics.dart';
import 'package:supabase_crashlytics/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeCrashlyticsBackend backend;
  late SupabaseAnalytics analytics;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Shop',
      packageName: 'com.example.shop',
      version: '2.0.1',
      buildNumber: '41',
      buildSignature: '',
    );
    backend = FakeCrashlyticsBackend();
    await SupabaseCrashlytics.initialize(backend.client);
    analytics = SupabaseAnalytics.instance;
  });

  tearDown(() async {
    await SupabaseCrashlytics.dispose();
    await backend.dispose();
  });

  List<Map<String, Object?>> sent(String type) => backend.itemsOfType(type);

  Map<String, Object?> event(String name) =>
      sent('event').singleWhere((item) => item['name'] == name);

  test('initialize records the session and the first launch', () async {
    await backend.flush();

    expect(sent('session').single['id'], CrashlyticsCore.instance.session.id);
    expect(
      [for (final item in sent('event')) item['name']],
      ['first_open', 'session_start'],
    );
  });

  test('records events, screen views and user properties', () async {
    await analytics.setUserId(id: 'u-42');
    await analytics.setDefaultEventParameters({'store': 'br'});
    await analytics.logEvent(
      name: 'purchase',
      parameters: {'value': 9.9, 'currency': 'BRL'},
    );
    await analytics.logScreenView(screenName: '/cart', screenClass: 'Cart');
    await analytics.setUserProperty(name: 'plan', value: 'pro');
    await backend.flush();

    expect(event('purchase'), containsPair('user_id', 'u-42'));
    expect(event('purchase')['params'], {
      'store': 'br',
      'value': 9.9,
      'currency': 'BRL',
    });
    expect(event('screen_view')['params'], {
      'store': 'br',
      'screen_name': '/cart',
      'screen_class': 'Cart',
    });
    expect(sent('user_property').single, containsPair('value', 'pro'));
    expect(CrashlyticsCore.instance.userId, 'u-42');

    await analytics.setUserId();
    expect(CrashlyticsCore.instance.userId, isNull);
  });

  test('invalid input is an ArgumentError in debug builds', () async {
    await expectLater(
      analytics.logEvent(name: 'session_start'),
      throwsArgumentError,
    );
    await expectLater(
      analytics.logEvent(name: 'purchase', parameters: {'bad-key': 1}),
      throwsArgumentError,
    );
    await expectLater(
      analytics.setUserProperty(name: 'plan', value: 'v' * 37),
      throwsArgumentError,
    );
    await expectLater(
      analytics.setDefaultEventParameters({'list': <int>[]}),
      throwsArgumentError,
    );
    await expectLater(analytics.setUserId(id: 'u' * 257), throwsArgumentError);
  });

  test('collection off records nothing, and is kept', () async {
    await analytics.setAnalyticsCollectionEnabled(false);
    await analytics.logEvent(name: 'purchase');
    await analytics.logScreenView(screenName: '/cart');
    await analytics.setUserProperty(name: 'plan', value: 'pro');
    await backend.flush();

    expect(backend.items, isEmpty);
    expect(
      CrashlyticsCore.instance.isEnabled(CollectionKind.analytics),
      isFalse,
    );
    expect(
      CrashlyticsCore.instance.prefs.getBool(
        'supabase_crashlytics.consent.analytics',
      ),
      isFalse,
    );
  });

  test('resetAnalyticsData gives the install a new id', () async {
    final before = CrashlyticsCore.instance.installId;
    await analytics.logEvent(name: 'purchase');

    await analytics.resetAnalyticsData();
    await backend.flush();

    expect(CrashlyticsCore.instance.installId, isNot(before));
    expect(sent('event').where((item) => item['name'] == 'purchase'), isEmpty);
  });

  test('resetAnalyticsData keeps the user id until it is cleared', () async {
    await analytics.setUserId(id: 'u-42');

    await analytics.resetAnalyticsData();
    await analytics.logEvent(name: 'after_reset');
    await analytics.setUserId();
    await analytics.logEvent(name: 'after_clear');
    await backend.flush();

    expect(event('after_reset'), containsPair('user_id', 'u-42'));
    expect(event('after_clear'), containsPair('user_id', null));
    expect(
      backend.batches.last['install_id'],
      CrashlyticsCore.instance.installId,
    );
  });
}
