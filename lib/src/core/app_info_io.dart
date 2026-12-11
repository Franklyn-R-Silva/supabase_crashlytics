import 'package:package_info_plus/package_info_plus.dart';

/// The app's version, build number and package, from package_info_plus.
Future<(String, String, String)> readAppInfo() async {
  final info = await PackageInfo.fromPlatform();
  return (info.version, info.buildNumber, info.packageName);
}
