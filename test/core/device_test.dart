import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:supabase_crashlytics/src/core/device.dart';
import 'package:supabase_crashlytics/src/core/version_json.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  // First: package_info_plus caches what it read.
  test('AppInfo is unknown when package_info_plus fails', () async {
    expect((await AppInfo.load()).toJson(), {
      'version': 'unknown',
      'build': 'unknown',
      'package': 'unknown',
    });
  });

  test('AppInfo reads package_info_plus', () async {
    PackageInfo.setMockInitialValues(
      appName: 'Shop',
      packageName: 'com.example.shop',
      version: '2.0.1',
      buildNumber: '41',
      buildSignature: '',
    );

    expect((await AppInfo.load()).toJson(), {
      'version': '2.0.1',
      'build': '41',
      'package': 'com.example.shop',
    });
  });

  test('version.json without build_number keeps the version and package', () {
    expect(
      parseVersionJson(
        '{"app_name":"shop","version":"1.2.0","package_name":"shop"}',
      ),
      ('1.2.0', 'unknown', 'shop'),
    );
    expect(parseVersionJson('{"app_name":"shop","package_name":"shop"}'), (
      'unknown',
      'unknown',
      'shop',
    ));
    expect(parseVersionJson('{"version":2,"build_number":null}'), (
      'unknown',
      'unknown',
      'unknown',
    ));
  });

  test('version.json with every key gives the three values', () {
    expect(
      parseVersionJson(
        '{"app_name":"shop","version":"1.2.0","build_number":"7",'
        '"package_name":"shop"}',
      ),
      ('1.2.0', '7', 'shop'),
    );
  });

  test('an unreadable version.json throws, for AppInfo.load to catch', () {
    expect(() => parseVersionJson('<html>'), throwsFormatException);
    expect(() => parseVersionJson('["1.2.0"]'), throwsA(isA<TypeError>()));
  });

  test('DeviceInfo.fromDart has the platform, OS version and locale', () {
    binding.platformDispatcher.localeTestValue = const Locale('pt', 'BR');
    addTearDown(binding.platformDispatcher.clearLocaleTestValue);

    final device = DeviceInfo.fromDart();

    expect(device.toJson(), {
      'platform': 'android',
      'os_version': Platform.operatingSystemVersion,
      'model': null,
      'manufacturer': null,
      'locale': 'pt_BR',
    });
  });

  test('withNative takes the strings the native side returned', () {
    const dart = DeviceInfo(
      platform: 'android',
      osVersion: 'Linux 6',
      locale: 'en_US',
    );

    expect(dart.withNative(null).toJson(), dart.toJson());
    expect(
      dart.withNative({
        'os_version': '15 (API 35)',
        'model': 'Pixel 8',
        'manufacturer': 42,
      }).toJson(),
      {
        'platform': 'android',
        'os_version': '15 (API 35)',
        'model': 'Pixel 8',
        'manufacturer': null,
        'locale': 'en_US',
      },
    );
  });

  test('every app and device string is cut to 256 characters', () {
    // U+1F600 is two UTF-16 code units: the cut counts it as one.
    final long = '😀' * 300;
    final device = DeviceInfo(
      platform: 'web',
      osVersion: long,
      locale: long,
      model: long,
      manufacturer: 'a' * 257,
    );
    const short = AppInfo(version: '1.0.0', build: '1', package: 'p');
    final app = AppInfo(version: long, build: 'b' * 256, package: long);

    expect(device.toJson(), {
      'platform': 'web',
      'os_version': '😀' * 256,
      'model': '😀' * 256,
      'manufacturer': 'a' * 256,
      'locale': '😀' * 256,
    });
    expect(app.toJson(), {
      'version': '😀' * 256,
      'build': 'b' * 256,
      'package': '😀' * 256,
    });
    expect(short.toJson()['version'], '1.0.0');
    expect(cut('a😀' * 200).runes, hasLength(256));
    expect(cut('a😀' * 200), endsWith('😀'));
  });

  test('currentPlatform names every platform as the contract does', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final names = <String>[];
    for (final platform in TargetPlatform.values) {
      debugDefaultTargetPlatformOverride = platform;
      names.add(currentPlatform());
    }

    expect(names.toSet(), {'android', 'ios', 'macos', 'windows', 'linux'});
    debugDefaultTargetPlatformOverride = TargetPlatform.fuchsia;
    expect(currentPlatform(), 'linux');
  });
}
