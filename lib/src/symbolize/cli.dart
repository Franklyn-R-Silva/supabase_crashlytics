import 'dart:io';
import 'dart:math';

import 'package:args/args.dart';

import 'crash_store.dart';
import 'symbolizer.dart';
import 'tools.dart';

/// Opens the [CrashStore] of the project at [url] with [serviceRoleKey].
typedef StoreOpener = CrashStore Function(String url, String serviceRoleKey);

// Crashes per database call.
const _pageSize = 100;

/// The environment variable the service role key is read from. It is never a
/// flag, so it stays out of shell history and CI logs.
const String serviceRoleKeyVariable = 'SUPABASE_SERVICE_ROLE_KEY';

final _parser = ArgParser(usageLineLength: 80)
  ..addOption(
    'url',
    valueHelp: 'https://<ref>.supabase.co',
    help: 'The Supabase project URL.',
  )
  ..addOption(
    'debug-info',
    valueHelp: 'dir',
    help: 'The --split-debug-info directory of the build (*.symbols).',
  )
  ..addOption(
    'mapping',
    valueHelp: 'mapping.txt',
    help:
        'The R8 mapping of the build; it needs --app-version and '
        '--app-build.',
  )
  ..addOption(
    'app-version',
    valueHelp: 'version',
    help: 'The version name the mapping was built for (as 1.4.0).',
  )
  ..addOption(
    'app-build',
    valueHelp: 'build',
    help: 'The build number the mapping was built for (as 37).',
  )
  ..addOption(
    'native-libs',
    valueHelp: 'dir',
    help: 'A directory with the unstripped .so files of the build.',
  )
  ..addOption(
    'dsym',
    valueHelp: 'dir',
    help: 'A directory with the .dSYM bundles of the build.',
  )
  ..addMultiOption(
    'in-app-package',
    valueHelp: 'package',
    help:
        "The app's own packages besides the name in ./pubspec.yaml, as the "
        "app's inAppPackages (repeat it for several), so crashes group as "
        'the app groups them.',
  )
  ..addOption('build-id', help: 'Only the crashes of this build ID.')
  ..addOption('limit', help: 'At most this many crashes (default: all).')
  ..addFlag(
    'dry-run',
    negatable: false,
    help: 'Symbolicate and print the result, but write nothing.',
  )
  ..addFlag('help', abbr: 'h', negatable: false, help: 'This help.');

/// The usage printed by `--help`.
String get usage =>
    '''
Symbolicates the obfuscated crashes of a Supabase project with the debug files
of the build: obfuscated Dart (--debug-info), R8-shrunk Java and Kotlin
(--mapping), Android native (--native-libs) and iOS native (--dsym).

Usage:
  $serviceRoleKeyVariable=<key> dart run supabase_crashlytics:symbolize --url <url> [options]

${_parser.usage}

The service role key is read from $serviceRoleKeyVariable only.
Docs: https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/docs/symbolication.md''';

/// `dart run supabase_crashlytics:symbolize`: reads the crashes waiting for
/// symbolication, symbolicates each with the tool its kind needs and stores
/// the result (docs/contract.md section 8).
class SymbolizeCommand {
  /// A command run from the app at [root] (default: the current directory),
  /// whose `pubspec.yaml` names the app's root package.
  ///
  /// The other parameters replace the real environment, output, database
  /// ([openStore]), processes ([run]) and operating system ([os]) in tests.
  SymbolizeCommand({
    String? root,
    Map<String, String>? environment,
    StringSink? out,
    StringSink? err,
    StoreOpener? openStore,
    ProcessRunner? run,
    String? os,
  }) : _root = root ?? Directory.current.path,
       _environment = environment ?? Platform.environment,
       _out = out ?? stdout,
       _err = err ?? stderr,
       _openStore = openStore ?? SupabaseCrashStore.new,
       _run = run,
       _os = os;

  final String _root;
  final Map<String, String> _environment;
  final StringSink _out;
  final StringSink _err;
  final StoreOpener _openStore;
  final ProcessRunner? _run;
  final String? _os;

  /// Runs the command; returns the exit code: 64 for a usage error, 1 when
  /// the database could not be read, else 0, whatever happened to each
  /// crash.
  Future<int> run(List<String> args) async {
    final ArgResults options;
    try {
      options = _parser.parse(args);
    } on FormatException catch (e) {
      return _usage(e.message);
    }
    if (options.flag('help')) {
      _out.writeln(usage);
      return 0;
    }
    if (options.rest.isNotEmpty) {
      return _usage('Unexpected argument "${options.rest.first}".');
    }
    final url = Uri.tryParse(options.option('url') ?? '');
    if (url == null || !url.isScheme('https') && !url.isScheme('http')) {
      return _usage(
        '--url must be the project URL, as https://<ref>.supabase.co.',
      );
    }
    final key = _environment[serviceRoleKeyVariable] ?? '';
    if (key.trim().isEmpty) {
      return _usage(
        'Set $serviceRoleKeyVariable to the service role key of the project '
        '(Project Settings > API keys). It is not taken as a flag, so it '
        'stays out of shell history and CI logs.',
      );
    }
    final limitText = options.option('limit');
    final limit = limitText == null ? null : int.tryParse(limitText);
    if (limitText != null && (limit == null || limit < 1)) {
      return _usage('--limit must be a positive number.');
    }
    final debugInfo = options.option('debug-info');
    final mapping = options.option('mapping');
    final nativeLibs = options.option('native-libs');
    final dsym = options.option('dsym');
    if ([debugInfo, mapping, nativeLibs, dsym].every((o) => o == null)) {
      return _usage(
        'Pass at least one of --debug-info, --mapping, --native-libs, --dsym.',
      );
    }
    // A typo would otherwise skip every crash as "file missing".
    for (final (name, path, isFile) in [
      ('--debug-info', debugInfo, false),
      ('--mapping', mapping, true),
      ('--native-libs', nativeLibs, false),
      ('--dsym', dsym, false),
    ]) {
      if (path != null &&
          !(isFile ? File(path).existsSync() : Directory(path).existsSync())) {
        return _usage('$name $path: no such ${isFile ? 'file' : 'directory'}.');
      }
    }
    final appVersion = options.option('app-version');
    final appBuild = options.option('app-build');
    if (mapping != null && (appVersion == null || appBuild == null)) {
      return _usage(
        '--mapping needs --app-version and --app-build: a mapping.txt belongs '
        'to one build, and nothing in a crash says which mapping it needs.',
      );
    }
    final dryRun = options.flag('dry-run');
    final buildId = options.option('build-id');

    final store = _openStore(url.toString(), key);
    final workDir = Directory.systemTemp.createTempSync('symbolize');
    final symbolizer = Symbolizer(
      debugInfo: debugInfo,
      mapping: mapping,
      appVersion: appVersion,
      appBuild: appBuild,
      nativeLibs: nativeLibs,
      dsym: dsym,
      workDir: workDir,
      inAppPackages: {
        ?_rootPackage(),
        ...options.multiOption('in-app-package'),
      },
      environment: _environment,
      os: _os,
      run: _run,
    );
    var symbolicated = 0;
    final skipped = <String, int>{};
    var failed = 0;

    Future<void> process(Map<String, Object?> crash) async {
      final label =
          '${crash['id']} (${crash['kind']}, ${crash['platform']}, '
          '${crash['app_version']}+${crash['app_build']})';
      Outcome outcome;
      // One odd row or tool failure must not stop the others.
      try {
        outcome = await symbolizer.symbolize(crash);
        if (outcome is Symbolicated && !dryRun) {
          await store.symbolicate(
            crashId: crash['id']! as String,
            stackTrace: outcome.stackTrace,
            frames: outcome.frames,
            fingerprint: outcome.fingerprint,
            title: outcome.title,
            subtitle: outcome.subtitle,
            exceptionType: outcome.exceptionType,
          );
        }
      } on CrashMovedException {
        outcome = const Skipped(
          'another run moved it meanwhile; the next run picks it up',
        );
      } on Object catch (e) {
        outcome = Failed('$e');
      }
      switch (outcome) {
        case Symbolicated():
          symbolicated++;
          _out
            ..writeln(
              '$label: ${dryRun ? 'would be symbolicated' : 'symbolicated'}',
            )
            ..writeln('  fingerprint ${outcome.fingerprint}')
            ..writeln('  title       ${outcome.title}')
            ..writeln('  subtitle    ${outcome.subtitle}');
          if (dryRun) {
            for (final line in outcome.stackTrace.trim().split('\n').take(8)) {
              _out.writeln('  | $line');
            }
          }
        case Skipped(:final reason):
          skipped.update(reason, (n) => n + 1, ifAbsent: () => 1);
          _out.writeln('$label: skipped: $reason');
        case Failed(:final reason):
          failed++;
          _out.writeln('$label: failed: $reason');
      }
    }

    var seen = 0;
    var readFailed = false;
    try {
      // Keyset pages: crashes that stay unsymbolicated (a file is missing)
      // would otherwise come first on every page and hide the others.
      String? afterOccurredAt;
      String? afterId;
      while (limit == null || seen < limit) {
        final size = min(_pageSize, limit == null ? _pageSize : limit - seen);
        final List<Map<String, Object?>> page;
        try {
          page = await store.unsymbolicated(
            buildId: buildId,
            limit: size,
            afterOccurredAt: afterOccurredAt,
            afterId: afterId,
          );
        } on Object catch (e) {
          _err.writeln('Could not read crashlytics_unsymbolicated at $url: $e');
          readFailed = true;
          break;
        }
        for (final crash in page) {
          await process(crash);
        }
        seen += page.length;
        if (page.length < size) break;
        afterOccurredAt = page.last['occurred_at'] as String?;
        afterId = page.last['id'] as String?;
        if (afterOccurredAt == null || afterId == null) break;
      }
    } finally {
      await store.close();
      workDir.deleteSync(recursive: true);
    }

    if (seen == 0) {
      if (!readFailed) _out.writeln('No crash waits for symbolication.');
    } else {
      final skippedCount = skipped.values.fold(0, (a, b) => a + b);
      _out.writeln(
        '\n${dryRun ? 'Dry run, nothing written: $symbolicated would be '
                  'symbolicated' : '$symbolicated symbolicated'}, '
        '$skippedCount skipped, $failed failed.',
      );
      skipped.forEach((reason, n) => _out.writeln('  skipped $n: $reason'));
    }
    return readFailed ? 1 : 0;
  }

  // The `name` of the app's pubspec.yaml: the root package the client marks
  // in-app by default.
  String? _rootPackage() {
    try {
      final pubspec = File('$_root/pubspec.yaml').readAsStringSync();
      return RegExp(
        r'''^name:\s*["']?(\w+)["']?\s*(?:#.*)?$''',
        multiLine: true,
      ).firstMatch(pubspec)?[1];
    } on FileSystemException {
      return null;
    }
  }

  int _usage(String message) {
    _err
      ..writeln(message)
      ..writeln('Run with --help for the options.');
    return 64;
  }
}
