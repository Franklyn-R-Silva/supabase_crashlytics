import 'dart:convert';
import 'dart:io';

import '../crash/crash_item.dart';
import '../crash/fingerprint.dart';
import '../crash/stack_trace_parser.dart';
import 'build_id.dart';
import 'tools.dart';

/// What symbolication did with one crash.
sealed class Outcome {
  const Outcome();
}

/// A readable crash: what `crashlytics_symbolicate` stores.
final class Symbolicated extends Outcome {
  /// The readable crash.
  const Symbolicated({
    required this.stackTrace,
    required this.frames,
    required this.fingerprint,
    required this.title,
    required this.subtitle,
    this.exceptionType,
  });

  /// The readable stack trace.
  final String stackTrace;

  /// The frames of [stackTrace], at most 256.
  final List<Map<String, Object?>> frames;

  /// The fingerprint recomputed from [frames].
  final String fingerprint;

  /// The issue title recomputed from [frames].
  final String title;

  /// The issue subtitle.
  final String subtitle;

  /// The exception type the tool made readable (an R8-renamed class), or
  /// null when it stays as stored.
  final String? exceptionType;
}

/// A crash left as it is because something it needs is not there: an option,
/// a file with its build ID, a tool.
final class Skipped extends Outcome {
  /// Skipped for [reason].
  const Skipped(this.reason);

  /// Why, in a sentence that says what to do.
  final String reason;
}

/// A crash whose tool or database call failed.
final class Failed extends Outcome {
  /// Failed for [reason].
  const Failed(this.reason);

  /// What failed.
  final String reason;
}

// The limits of the crash item (docs/contract.md section 2.2) and of the
// symbolicated trace, in bytes as the database counts them.
const _maxFrames = 256;
const _maxTrace = 128 * 1024;

// `e_machine` of arm64 ELF files.
const _aarch64 = 183;

// What a JVM frame has besides its location.
const _jvmFrame = <String, Object?>{
  'package': null,
  'module': null,
  'address': null,
  'offset': null,
  'in_app': false,
};

/// Symbolicates one crash at a time with the tool its kind needs
/// (docs/contract.md section 8).
class Symbolizer {
  /// A symbolizer for the files of one build.
  ///
  /// [debugInfo] is the `--split-debug-info` directory, [mapping] the R8
  /// `mapping.txt`, [nativeLibs] a directory of unstripped `.so` files and
  /// [dsym] a directory of `.dSYM` bundles; a crash that needs one that is
  /// `null` is skipped. [mapping] is only applied to crashes of [appVersion]
  /// and [appBuild]. [inAppPackages] is passed to the fingerprint. Tools
  /// write their files into [workDir]. [environment], [os] and [run] replace
  /// the real ones in tests.
  Symbolizer({
    this.debugInfo,
    this.mapping,
    this.appVersion,
    this.appBuild,
    this.nativeLibs,
    this.dsym,
    required this.workDir,
    this.inAppPackages = const {},
    Map<String, String>? environment,
    String? os,
    ProcessRunner? run,
  }) : _environment = environment ?? Platform.environment,
       _os = os ?? Platform.operatingSystem,
       _run = run ?? runProcess;

  /// The `--split-debug-info` directory (`*.symbols`).
  final String? debugInfo;

  /// The R8 `mapping.txt`.
  final String? mapping;

  /// The app version [mapping] was built for.
  final String? appVersion;

  /// The app build [mapping] was built for.
  final String? appBuild;

  /// A directory with the unstripped `.so` files.
  final String? nativeLibs;

  /// A directory with the `.dSYM` bundles.
  final String? dsym;

  /// Where the tools' input and output files go.
  final Directory workDir;

  /// The app's own packages, as the app's `inAppPackages` option.
  final Set<String> inAppPackages;

  final Map<String, String> _environment;
  final String _os;
  final ProcessRunner _run;
  final _tools = <String, String?>{};
  final _scans = <String, Map<String, Map<String, String?>>>{};
  final _layouts = <String, ({int machine, int firstLoad})?>{};
  var _files = 0;

  /// Symbolicates [crash], a row of `crashlytics_unsymbolicated`.
  ///
  /// Throws what the tools throw (a [ProcessException] when one cannot
  /// start, a [FormatException] on output it cannot read); the caller counts
  /// that crash as failed.
  Future<Outcome> symbolize(Map<String, Object?> crash) {
    final kind = crash['kind'];
    final platform = crash['platform'];
    return switch ((kind, platform)) {
      ('dart' || 'flutter', _) => _dart(crash),
      ('jvm' || 'anr', 'android') => _jvm(crash),
      ('signal', 'android') => _native(crash, atos: false),
      ('signal' || 'nsexception', 'ios') => _native(crash, atos: true),
      _ => Future.value(
        Skipped('nothing symbolicates $kind crashes on $platform'),
      ),
    };
  }

  Future<Outcome> _dart(Map<String, Object?> crash) async {
    final dir = debugInfo;
    if (dir == null) return const Skipped('obfuscated Dart: pass --debug-info');
    final buildId = _buildId(crash);
    if (buildId == null) return const Skipped('the crash has no build ID');
    final symbols = _byId(_scan('--debug-info', dir, _isSymbols), buildId);
    if (symbols == null) {
      return Skipped('no .symbols file with build ID $buildId in $dir');
    }
    final flutter = _tool('flutter');
    if (flutter == null) return Skipped(missingToolHints['flutter']!);

    final trace = crash['stack_trace'] as String? ?? '';
    final input = _file()..writeAsStringSync(trace);
    final output = _file();
    // -o rather than stdout: the tool can print its own notices there.
    final result = await _run(flutter, [
      'symbolize',
      '-i',
      input.path,
      '-d',
      symbols.path,
      '-o',
      output.path,
    ]);
    if (result.exitCode != 0) return _failed('flutter symbolize', result);
    final text = output.existsSync() ? output.readAsStringSync() : '';
    if (text.trim() == trace.trim()) {
      return Failed('flutter symbolize found no frame in ${symbols.path}');
    }
    return _done(crash, text, [
      for (final frame in parseStackTrace(text).frames) frame.toJson(),
    ]);
  }

  Future<Outcome> _jvm(Map<String, Object?> crash) async {
    final file = mapping;
    if (file == null) return const Skipped('R8-shrunk JVM: pass --mapping');
    // mapping.txt carries no ID a crash has: the app version and build are
    // what ties a crash to it.
    if (crash['app_version'] != appVersion || crash['app_build'] != appBuild) {
      return const Skipped(
        'another app version or build than --app-version and --app-build',
      );
    }
    final retrace = _tool('retrace');
    if (retrace == null) return Skipped(missingToolHints['retrace']!);

    final input = _file()
      ..writeAsStringSync(crash['stack_trace'] as String? ?? '');
    final result = await _run(retrace, [file, input.path]);
    if (result.exitCode != 0) return _failed('retrace', result);
    final text = result.stdout as String;
    final anr = crash['kind'] == 'anr';
    final parsed = anr
        ? (exceptionType: null, frames: parseAnrTrace(text))
        : parseJavaTrace(text);
    if (parsed.frames.isEmpty) return const Failed('retrace printed no frame');
    return _done(crash, text, [
      for (final s in parsed.frames) _located(_jvmFrame, s),
    ], exceptionType: parsed.exceptionType);
  }

  Future<Outcome> _native(
    Map<String, Object?> crash, {
    required bool atos,
  }) async {
    final (option, dir, what) = atos
        ? ('--dsym', dsym, 'dSYM')
        : ('--native-libs', nativeLibs, '.so file');
    if (dir == null) return Skipped('native frames: pass $option');
    final files = _scan(option, dir, atos ? _isDwarf : _isSo);
    final buildId = _buildId(crash);
    // A build ID that no file has proves the files are of another build, so
    // there is no fallback to file names then.
    final match = buildId == null ? null : _byId(files, buildId);
    if (buildId != null && match == null) {
      return Skipped('no $what with build ID $buildId in $dir');
    }
    final name = atos ? 'atos' : 'llvm-symbolizer';
    final tool = _tool(name);
    if (tool == null) return Skipped(missingToolHints[name]!);

    final frames = [
      for (final f in crash['frames'] as List? ?? const [])
        Map<String, Object?>.from(f as Map),
    ];
    // Frame indexes by module file name: modules are full device paths.
    final byModule = <String, List<int>>{};
    for (final (i, f) in frames.indexed) {
      final module = _basename(f['module']);
      if (module != null && _offset(f) != null) {
        (byModule[module] ??= []).add(i);
      }
    }
    if (match != null && !byModule.containsKey(_moduleOf(match.path))) {
      return Skipped('no frame in ${_moduleOf(match.path)}');
    }

    // A signal's first frame is the faulting instruction; the others, and
    // every frame of an NSException, are return addresses, whose call is the
    // instruction before (as ndk-stack and atos users look them up).
    final firstReturn = crash['kind'] == 'nsexception' ? 0 : 1;
    final found = <int, List<SymbolInfo>>{};
    final arm64 = <String>{};
    for (final MapEntry(key: module, value: picked) in byModule.entries) {
      final file = match != null && module == _moduleOf(match.path)
          ? match
          : _byName(
              files,
              module,
              frames[picked.first]['module']! as String,
              near: match,
              atos: atos,
            );
      if (file == null) continue;
      final layout = atos ? null : _layout(file.path);
      if (atos
          ? file.arch?.startsWith('arm64') ?? false
          : layout?.machine == _aarch64) {
        arm64.add(module);
      }
      // Offsets count from the first loaded segment, the files' addresses
      // from 0.
      final load = layout?.firstLoad ?? 0;
      final addresses = [
        for (final i in picked)
          _offset(frames[i])! + load - (i >= firstReturn ? 1 : 0),
      ];
      // atos wants a load address; any one does, with addresses relative to
      // it.
      const base = 0x100000000;
      final result = await _run(tool, [
        if (atos) ...[
          '-o',
          file.path,
          if (file.arch != null) ...['-arch', file.arch!],
          '-l',
          _hex(base),
          for (final a in addresses) _hex(base + a),
        ] else ...[
          '--output-style=JSON',
          '--obj=${file.path}',
          for (final a in addresses) _hex(a),
        ],
      ]);
      if (result.exitCode != 0) return _failed(name, result);
      final stdout = result.stdout as String;
      final symbols = atos ? parseAtos(stdout) : parseLlvmSymbolizer(stdout);
      if (symbols.length != addresses.length) {
        return Failed(
          '$name printed ${symbols.length} results for ${addresses.length} '
          'addresses of ${file.path}',
        );
      }
      for (final (k, i) in picked.indexed) {
        found[i] = symbols[k];
      }
    }
    if (found.isEmpty) {
      return Skipped('no $what named as a module of its frames in $dir');
    }
    if (found.values.every((s) => s.isEmpty)) {
      return Failed('$name found no symbol in ${match?.path ?? dir}');
    }

    // On arm64 the unwinder reports the link register as frame 1, which after
    // any call of the crashing function still points into it: the same
    // function twice.
    final module0 = frames.isEmpty ? null : _basename(frames.first['module']);
    final repeated =
        crash['kind'] == 'signal' &&
        arm64.contains(module0) &&
        frames.length > 1 &&
        _basename(frames[1]['module']) == module0 &&
        _function(found[0]) != null &&
        _function(found[0]) == _function(found[1]);
    final symbolicated = [
      for (final (i, f) in frames.indexed)
        if (i == 1 && repeated)
          ...const <Map<String, Object?>>[]
        else if (found[i] case final symbols? when symbols.isNotEmpty)
          // Inlined functions become frames of their own, innermost first.
          for (final s in symbols) _located(f, s)
        else
          f,
    ];
    return _done(crash, _nativeTrace(symbolicated), symbolicated);
  }

  Outcome _done(
    Map<String, Object?> crash,
    String trace,
    List<Map<String, Object?>> frames, {
    String? exceptionType,
  }) {
    final kept = [
      for (final frame in frames.take(_maxFrames)) CrashFrame.fromJson(frame),
    ];
    final readable = exceptionType == null
        ? null
        : cutCharacters(exceptionType, CrashLimits.exceptionTypeLength);
    final appPackage = crash['app_package'] as String?;
    final fingerprint = computeFingerprint(
      kind: crash['kind']! as String,
      exceptionType: readable ?? crash['exception_type'] as String? ?? '',
      message: crash['message'] as String?,
      frames: kept,
      inAppPackages: inAppPackages,
      appPackage: appPackage,
    );
    return Symbolicated(
      // U+FFFD for U+0000 before the cut, so the cut counts its 3 bytes:
      // this goes to the database through the command's own client, not the
      // uploader, and Postgres text refuses U+0000.
      stackTrace: _cutBytes(trace.replaceAll('\u0000', '\ufffd'), _maxTrace),
      frames: [
        for (final frame in markInAppFrames(
          kept,
          inAppPackages: inAppPackages,
          appPackage: appPackage,
        ))
          frame.toJson(),
      ],
      fingerprint: fingerprint.hash,
      title: fingerprint.title,
      subtitle: fingerprint.subtitle,
      exceptionType: readable,
    );
  }

  ({int machine, int firstLoad})? _layout(String path) =>
      _layouts.putIfAbsent(path, () => readElfLayout(path));

  String? _tool(String name) =>
      _tools.putIfAbsent(name, () => findTool(name, _environment, _os));

  Map<String, Map<String, String?>> _scan(
    String option,
    String dir,
    bool Function(String path) include,
  ) => _scans[option] ??= scanDebugFiles(Directory(dir), include);

  File _file() => File('${workDir.path}/${_files++}.txt');
}

bool _isSymbols(String path) => path.endsWith('.symbols');

// AGP's native-debug-symbols.zip holds `libfoo.so.sym` (symbol table) or
// `libfoo.so.dbg` (full debug information).
final _so = RegExp(r'\.so(\.sym|\.dbg)?$');

bool _isSo(String path) => _so.hasMatch(path);

// The module a debug file is for: `libfoo.so` for `libfoo.so.sym`.
String _moduleOf(String path) =>
    _basename(path)!.replaceFirst(RegExp(r'\.so\.(sym|dbg)$'), '.so');

bool _isDwarf(String path) => path.contains('.dSYM/Contents/Resources/DWARF/');

String? _buildId(Map<String, Object?> crash) {
  final id = (crash['build_id'] as String?)?.trim().toLowerCase();
  return id == null || id.isEmpty ? null : id;
}

String? _basename(Object? path) =>
    path is String ? path.split(RegExp(r'[/\\]')).last : null;

BuildIdMatch? _byId(Map<String, Map<String, String?>> files, String buildId) {
  for (final MapEntry(key: path, value: ids) in files.entries) {
    if (ids.containsKey(buildId)) return (path: path, arch: ids[buildId]);
  }
  return null;
}

// The file of [module] (loaded from [devicePath]) found by name, when exactly
// one fits: of the build of [near], the build-ID match, when there is one
// (next to it on Android, the same architecture on iOS); else of the ABI the
// device loaded it from (Android) or arm64 (iOS).
BuildIdMatch? _byName(
  Map<String, Map<String, String?>> files,
  String module,
  String devicePath, {
  required BuildIdMatch? near,
  required bool atos,
}) {
  final candidates = <BuildIdMatch>[
    for (final MapEntry(key: path, value: ids) in files.entries)
      if (_moduleOf(path) == module)
        for (final arch
            in ids.isEmpty ? const <String?>[null] : ids.values.toSet())
          (path: path, arch: arch),
  ];
  if (near != null) {
    candidates.retainWhere(
      (c) => atos ? c.arch == near.arch : _parent(c.path) == _parent(near.path),
    );
  } else if (candidates.length > 1) {
    final abi = atos ? 'arm64' : _abiOf(devicePath);
    candidates.retainWhere(
      (c) => atos ? c.arch == abi : _basename(_parent(c.path)) == abi,
    );
  }
  return candidates.length == 1 ? candidates.single : null;
}

String _parent(String path) => File(path).parent.path;

// The ABI directory of the build for a library the device loaded from
// `…/lib/arm64/libfoo.so` (installed) or `…/base.apk!/lib/arm64-v8a/libfoo.so`.
String? _abiOf(String devicePath) {
  final dir = _basename(_parent(devicePath));
  return const {'arm64': 'arm64-v8a', 'arm': 'armeabi-v7a'}[dir] ?? dir;
}

int? _offset(Map<String, Object?> frame) {
  final offset = frame['offset'];
  if (offset is! String) return null;
  return int.tryParse(
    offset.startsWith('0x') ? offset.substring(2) : offset,
    radix: 16,
  );
}

String _hex(int value) => '0x${value.toRadixString(16)}';

// The function an address is in: the outermost of its inlined chain.
String? _function(List<SymbolInfo>? symbols) =>
    symbols == null || symbols.isEmpty ? null : symbols.last.symbol;

// [text] cut to at most [max] UTF-8 bytes, never inside a character.
String _cutBytes(String text, int max) {
  final bytes = utf8.encode(text);
  if (bytes.length <= max) return text;
  var end = max;
  while (end > 0 && bytes[end] & 0xc0 == 0x80) {
    end--;
  }
  return utf8.decode(bytes.sublist(0, end));
}

Map<String, Object?> _located(Map<String, Object?> frame, SymbolInfo s) => {
  ...frame,
  'symbol': s.symbol,
  'file': s.file,
  'line': s.line,
  'column': s.column,
};

// One line per frame, as `#00 0x43f0 libcrash.so write_target (crash.c:4:11)`.
String _nativeTrace(List<Map<String, Object?>> frames) => [
  for (final (i, f) in frames.indexed)
    [
      '#${i.toString().padLeft(2, '0')}',
      f['offset'] ?? f['address'] ?? '?',
      ?_basename(f['module']),
      ?f['symbol'],
      if (f['file'] != null)
        '(${[f['file'], ?f['line'], ?f['column']].join(':')})',
    ].join(' '),
].join('\n');

Outcome _failed(String tool, ProcessResult result) {
  final output = '${result.stderr}'.trim().isNotEmpty
      ? '${result.stderr}'
      : '${result.stdout}';
  final first = output
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty && !l.endsWith(':'))
      .firstOrNull;
  return Failed(
    '$tool exited with ${result.exitCode}: ${first ?? 'no output'}',
  );
}
