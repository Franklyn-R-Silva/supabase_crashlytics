import 'dart:io';

import 'package:supabase_crashlytics/src/symbolize/cli.dart';

/// `dart run supabase_crashlytics:symbolize`: see `--help`.
Future<void> main(List<String> args) async {
  // exitCode rather than exit(): lets stdout flush before the VM ends.
  exitCode = await SymbolizeCommand().run(args);
}
