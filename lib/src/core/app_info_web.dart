import 'dart:convert';
import 'dart:js_interop';

import 'package:http/http.dart' as http;

@JS('document.baseURI')
external String get _baseUri;

/// The app's version, build number and package, from the `version.json`
/// that `flutter build web` writes next to `index.html`.
///
/// It is the file package_info_plus reads on the web, read here because
/// package_info_plus imports `dart:io`, which would keep the package from
/// running as WebAssembly.
Future<(String, String, String)> readAppInfo() async {
  final url = Uri.parse(_baseUri).resolve(
    'version.json?cachebuster=${DateTime.now().millisecondsSinceEpoch}',
  );
  final response = await http.get(url);
  if (response.statusCode != 200) {
    throw http.ClientException('HTTP ${response.statusCode}', url);
  }
  final json = jsonDecode(response.body) as Map<String, Object?>;
  return (
    json['version']! as String,
    json['build_number']! as String,
    json['package_name']! as String,
  );
}
