import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'app_info_io.dart'
    if (dart.library.js_interop) 'app_info_web.dart'
    as app;
import 'os_version_io.dart'
    if (dart.library.js_interop) 'os_version_web.dart'
    as os;

/// The `app` object of a batch (docs/contract.md section 2.1).
@immutable
class AppInfo {
  /// An app [version] (`1.4.0`), [build] (`37`) and [package]
  /// (`com.example.app`).
  const AppInfo({
    required this.version,
    required this.build,
    required this.package,
  });

  /// What `package_info_plus` reports (on the web, the `version.json` it
  /// reads), or `unknown` for each field when it cannot be read.
  static Future<AppInfo> load() async {
    try {
      final (version, build, package) = await app.readAppInfo();
      return AppInfo(version: version, build: build, package: package);
    } catch (error) {
      debugPrint('supabase_crashlytics: no package info: $error');
      return const AppInfo(
        version: 'unknown',
        build: 'unknown',
        package: 'unknown',
      );
    }
  }

  /// The version name, such as `1.4.0`.
  final String version;

  /// The build number, such as `37`.
  final String build;

  /// The application id or bundle id, such as `com.example.app`.
  final String package;

  /// The JSON object of the contract, each string cut to [maxLength].
  Map<String, Object?> toJson() => {
    'version': cut(version),
    'build': cut(build),
    'package': cut(package),
  };
}

/// The most characters of any `app` or `device` string: ingest refuses the
/// whole batch when one is longer.
const maxLength = 256;

/// [value] cut to [maxLength] characters, counted as Postgres does, by code
/// point, so a surrogate pair is never split.
String cut(String value) => value.length <= maxLength
    ? value
    : String.fromCharCodes(value.runes.take(maxLength));

/// The `device` object of a batch (docs/contract.md section 2.1).
@immutable
class DeviceInfo {
  /// A device on [platform] (`android`, `ios`, `web`, `macos`, `windows` or
  /// `linux`).
  const DeviceInfo({
    required this.platform,
    required this.osVersion,
    required this.locale,
    this.model,
    this.manufacturer,
  });

  /// What Dart knows without the native side: the platform, the OS version
  /// from `dart:io` or the browser's user agent, and the locale; no model or
  /// manufacturer. Needs the widgets binding.
  factory DeviceInfo.fromDart() => DeviceInfo(
    platform: currentPlatform(),
    osVersion: os.osVersion(),
    locale: WidgetsBinding.instance.platformDispatcher.locale.toString(),
  );

  /// `android`, `ios`, `web`, `macos`, `windows` or `linux`.
  final String platform;

  /// Such as `15 (API 35)` on Android or `17.2` on iOS.
  final String osVersion;

  /// Such as `Pixel 8`; null where the platform does not give it.
  final String? model;

  /// Such as `Google`; null where the platform does not give it.
  final String? manufacturer;

  /// Such as `pt_BR`.
  final String locale;

  /// This device with the `os_version`, `model` and `manufacturer` that the
  /// native `initialize` returned; fields it did not return as strings stay
  /// as they are.
  DeviceInfo withNative(Map<Object?, Object?>? native) {
    String? read(String key) => switch (native?[key]) {
      final String value => value,
      _ => null,
    };
    return DeviceInfo(
      platform: platform,
      osVersion: read('os_version') ?? osVersion,
      locale: locale,
      model: read('model') ?? model,
      manufacturer: read('manufacturer') ?? manufacturer,
    );
  }

  /// The JSON object of the contract, each string cut to [maxLength]: a
  /// browser's user agent can be longer.
  Map<String, Object?> toJson() => {
    'platform': cut(platform),
    'os_version': cut(osVersion),
    'model': model == null ? null : cut(model!),
    'manufacturer': manufacturer == null ? null : cut(manufacturer!),
    'locale': cut(locale),
  };
}

/// The contract's name of the platform the app runs on.
///
/// Fuchsia reports as `linux`: the contract has no value for it.
String currentPlatform() {
  if (kIsWeb) return 'web';
  return switch (defaultTargetPlatform) {
    TargetPlatform.android => 'android',
    TargetPlatform.iOS => 'ios',
    TargetPlatform.macOS => 'macos',
    TargetPlatform.windows => 'windows',
    TargetPlatform.linux || TargetPlatform.fuchsia => 'linux',
  };
}
