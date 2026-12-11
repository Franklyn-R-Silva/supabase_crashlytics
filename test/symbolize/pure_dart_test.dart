import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  // `dart run supabase_crashlytics:symbolize` runs on the Dart VM, which has
  // no dart:ui: one Flutter import anywhere below it and the command no
  // longer compiles.
  test('the symbolize command imports nothing of Flutter', () {
    final directive = RegExp(
      r'''^(?:import|export)\s+['"]([^'"]+)['"]''',
      multiLine: true,
    );
    final seen = <String>{};
    final pending = ['bin/symbolize.dart'];
    final flutter = <String>[];
    while (pending.isNotEmpty) {
      final path = pending.removeLast();
      if (!seen.add(path)) continue;
      for (final match in directive.allMatches(File(path).readAsStringSync())) {
        final uri = match[1]!;
        if (uri == 'dart:ui' || uri.startsWith('package:flutter')) {
          flutter.add('$path imports $uri');
        } else if (uri.startsWith('package:supabase_crashlytics/')) {
          pending.add(
            'lib/${uri.substring('package:supabase_crashlytics/'.length)}',
          );
        } else if (!uri.contains(':')) {
          pending.add(Uri.file(path).resolve(uri).toFilePath());
        }
      }
    }
    expect(flutter, isEmpty);
    expect(seen, contains('lib/src/crash/fingerprint.dart'));
  });
}
