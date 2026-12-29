/// Where a stack [frame] of [crash] is in the repository: [template] (the
/// setting `source_url_template`) with its placeholders filled in, or null
/// for a frame that gets no link: not the app's own, not of a Dart package,
/// without a line, or when a placeholder has no value (`unknown` is what the
/// app sends when it cannot read its own version).
///
/// Frames come from whoever has the anon key, so they only fill in the path:
/// the scheme and host are the template's, every value is percent-encoded,
/// and a `..` that would climb to another repository gives no link.
String? sourceUrl(
  String template,
  Map<String, dynamic> frame,
  Map<String, dynamic> crash,
) {
  final file = frame['file'];
  final package = frame['package'];
  final line = frame['line'];
  if (frame['in_app'] != true ||
      file is! String ||
      !file.startsWith('package:$package/') ||
      line is! int ||
      !_httpsHost.hasMatch(template)) {
    return null;
  }
  final values = {
    'version': crash['app_version'],
    'build': crash['app_build'],
    'revision': crash['app_revision'],
    'package': package,
    'path': file.substring('package:$package/'.length),
    'line': '$line',
  };
  var complete = true;
  final url = template.replaceAllMapped(_placeholder, (match) {
    final value = values[match[1]];
    if (value is! String || value.isEmpty || value == 'unknown') {
      complete = false;
      return '';
    }
    final encoded = Uri.encodeComponent(value);
    return match[1] == 'path' ? encoded.replaceAll('%2F', '/') : encoded;
  });
  return complete && !_dotSegment.hasMatch(url) ? url : null;
}

// As the check of crashlytics_settings.source_url_template.
final _httpsHost = RegExp(r'^https://[^/?#{}\s]+/');
final _placeholder = RegExp('{([^{}]*)}');
final _dotSegment = RegExp(r'/\.\.?([/?#]|$)');
