import 'dart:io';

import 'package:supabase_crashlytics/src/symbolize/cli.dart';

/// `dart run supabase_crashlytics:symbolize`: see `--help`.
Future<void> main(List<String> args) async {
  // exitCode rather than exit(): lets stdout flush before the VM ends.
  exitCode = await SymbolizeCommand(
    // TODO(#5): computeFingerprint and the stack trace parser of
    // lib/src/crash/ once they are merged.
    fingerprint:
        ({
          required kind,
          required exceptionType,
          message,
          required frames,
          required inAppPackages,
        }) => throw UnimplementedError('lib/src/crash/fingerprint.dart'),
    parseDartTrace: (_) =>
        throw UnimplementedError('lib/src/crash/stack_trace_parser.dart'),
  ).run(args);
}
