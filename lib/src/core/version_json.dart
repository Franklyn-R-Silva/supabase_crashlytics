import 'dart:convert';

/// The app's version, build number and package from [body], the
/// `version.json` that `flutter build web` writes next to `index.html`.
///
/// Flutter writes `version` and `build_number` only when the pubspec or the
/// build flags have them, so each missing or non-string field is `unknown`
/// on its own. A body that is not a JSON object throws.
(String, String, String) parseVersionJson(String body) {
  final json = jsonDecode(body) as Map<String, Object?>;
  String field(String key) => switch (json[key]) {
    final String value => value,
    _ => 'unknown',
  };
  return (field('version'), field('build_number'), field('package_name'));
}
