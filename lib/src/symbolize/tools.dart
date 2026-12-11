import 'dart:convert';
import 'dart:io';

/// Runs [executable] with [arguments]; tests pass recorded results.
typedef ProcessRunner =
    Future<ProcessResult> Function(String executable, List<String> arguments);

/// Runs a real process. On Windows through the shell: `flutter` and
/// `retrace` are batch files there.
Future<ProcessResult> runProcess(String executable, List<String> arguments) =>
    Process.run(executable, arguments, runInShell: Platform.isWindows);

/// A source location a symbolizer found; `null` where it does not know.
typedef SymbolInfo = ({String? symbol, String? file, int? line, int? column});

/// What to do when a tool is not found, by tool.
const Map<String, String> missingToolHints = {
  'flutter':
      'flutter was not found: install Flutter and put its bin directory on '
      'PATH.',
  'retrace':
      'retrace was not found: install the Android SDK Command-line Tools '
      '(sdkmanager "cmdline-tools;latest") and set ANDROID_HOME (or '
      'ANDROID_SDK_ROOT) to the SDK.',
  'llvm-symbolizer':
      'llvm-symbolizer was not found: install the NDK (sdkmanager "ndk;<version>") '
      'under ANDROID_HOME, or set ANDROID_NDK_HOME to an NDK.',
  'atos':
      'atos was not found: it ships with Xcode and runs on macOS only, so '
      'symbolicate iOS native crashes on a Mac.',
};

/// The path of [tool] (a key of [missingToolHints]), or `null` when it is not
/// installed where it is looked for.
///
/// `flutter` and `atos` (macOS only) come from `PATH`; `retrace` from the
/// newest `cmdline-tools` of `ANDROID_HOME` or `ANDROID_SDK_ROOT`;
/// `llvm-symbolizer` from `ANDROID_NDK_HOME`, else the newest NDK under the
/// SDK.
String? findTool(String tool, Map<String, String> environment, String os) {
  final windows = os == 'windows';
  final sdks = [
    for (final key in ['ANDROID_HOME', 'ANDROID_SDK_ROOT'])
      if ((environment[key] ?? '').isNotEmpty) environment[key]!,
  ];
  switch (tool) {
    case 'flutter':
      return _onPath(windows ? 'flutter.bat' : 'flutter', environment, windows);
    case 'atos':
      return os == 'macos' ? _onPath('atos', environment, false) : null;
    case 'retrace':
      for (final sdk in sdks) {
        for (final tools in _newestFirst('$sdk/cmdline-tools')) {
          final file = File('$tools/bin/retrace${windows ? '.bat' : ''}');
          if (file.existsSync()) return file.path;
        }
      }
    case 'llvm-symbolizer':
      final ndks = [
        if ((environment['ANDROID_NDK_HOME'] ?? '').isNotEmpty)
          environment['ANDROID_NDK_HOME']!,
        for (final sdk in sdks) ..._newestFirst('$sdk/ndk'),
      ];
      for (final ndk in ndks) {
        // One prebuilt host per NDK download (linux-x86_64, darwin-x86_64,
        // windows-x86_64).
        for (final host in _subdirectories('$ndk/toolchains/llvm/prebuilt')) {
          final file = File(
            '$host/bin/llvm-symbolizer${windows ? '.exe' : ''}',
          );
          if (file.existsSync()) return file.path;
        }
      }
  }
  return null;
}

String? _onPath(String name, Map<String, String> environment, bool windows) {
  for (final dir in (environment['PATH'] ?? '').split(windows ? ';' : ':')) {
    if (dir.isEmpty) continue;
    final file = File('$dir/$name');
    if (file.existsSync()) return file.path;
  }
  return null;
}

List<String> _subdirectories(String path) {
  final dir = Directory(path);
  if (!dir.existsSync()) return const [];
  return [
    for (final entity in dir.listSync())
      if (entity is Directory) entity.path,
  ];
}

// `latest` first, then by version, numerically: as text, 9.0 would beat 28.2.
List<String> _newestFirst(String path) {
  List<int> version(String dir) {
    final name = dir.split(RegExp(r'[/\\]')).last;
    if (name == 'latest') return [1 << 30];
    return [for (final part in name.split('.')) int.tryParse(part) ?? -1];
  }

  int compare(List<int> a, List<int> b) {
    for (var i = 0; i < a.length && i < b.length; i++) {
      if (a[i] != b[i]) return b[i].compareTo(a[i]);
    }
    return b.length.compareTo(a.length);
  }

  return _subdirectories(path)..sort((a, b) => compare(version(a), version(b)));
}

/// The locations in the output of `llvm-symbolizer --output-style=JSON`, one
/// list per address in the order given: the function at the address and the
/// functions inlined into it, innermost first. An address it could not
/// resolve gives an empty list.
///
/// Throws a [FormatException] when [output] is not that JSON.
List<List<SymbolInfo>> parseLlvmSymbolizer(String output) {
  final decoded = jsonDecode(output);
  // Several addresses give an array; a module it cannot open, one object.
  final entries = decoded is List ? decoded : [decoded];
  return [
    for (final entry in entries.cast<Map<String, Object?>>())
      [
        for (final s
            in (entry['Symbol'] as List? ?? const [])
                .cast<Map<String, Object?>>())
          if (_text(s['FunctionName']) != null || _text(s['FileName']) != null)
            (
              symbol: _text(s['FunctionName']),
              file: _text(s['FileName']),
              line: _positive(s['Line']),
              column: _positive(s['Column']),
            ),
      ],
  ];
}

// `-[Cart load] (in Runner) (Cart.m:42)`, `main (in Runner) + 12` or a bare
// address when atos knows nothing.
final _atosLine = RegExp(r'^(.+?) \(in .+?\)(?: \((.+):(\d+)\)| \+ \d+)?$');

/// The locations in the output of `atos`, one list per address in the order
/// given (atos prints one line per address): empty when atos printed only an
/// address, else the symbol and, with debug information, file and line.
/// atos prints no column.
List<List<SymbolInfo>> parseAtos(String output) => [
  for (final line in const LineSplitter().convert(output))
    if (line.trim().isNotEmpty)
      switch (_atosLine.firstMatch(line.trim())) {
        final m? when !m[1]!.startsWith('0x') => [
          (
            symbol: m[1],
            file: m[2],
            line: m[3] == null ? null : int.parse(m[3]!),
            column: null,
          ),
        ],
        _ => const <SymbolInfo>[],
      },
];

final _javaFrame = RegExp(r'^at (\S+)\((.*)\)$');
final _more = RegExp(r'^\.\.\. (\d+) more$');

/// The exception type and the frames of the root cause (the innermost
/// `Caused by:`) of a Java stack trace, as `retrace` prints it: what the
/// Android handler reports for a JVM crash (docs/contract.md section 5.1).
///
/// The `... 3 more` of a cause stands for the last 3 frames of the throwable
/// it caused, which are filled in. `Suppressed:` blocks are left out, as are
/// the alternatives retrace could not tell apart (`<OR> at …`): its first
/// candidate stays.
({String? exceptionType, List<SymbolInfo> frames}) parseJavaTrace(
  String trace,
) {
  String? exceptionType;
  var frames = <SymbolInfo>[];
  var enclosing = <SymbolInfo>[];
  var suppressed = false;
  for (final raw in const LineSplitter().convert(trace)) {
    final line = raw.trim();
    // A suppressed block is indented below its throwable; the next line that
    // is not ends it.
    if (suppressed && raw.startsWith(RegExp(r'\s'))) continue;
    suppressed = line.startsWith('Suppressed:');
    if (suppressed || line.isEmpty || line.startsWith('<OR>')) continue;
    if (line.startsWith('Caused by:')) {
      exceptionType = _exceptionType(line.substring('Caused by:'.length));
      enclosing = frames;
      frames = [];
      continue;
    }
    final more = _more.firstMatch(line);
    if (more != null) {
      final n = int.parse(more[1]!).clamp(0, enclosing.length);
      frames.addAll(enclosing.sublist(enclosing.length - n));
      continue;
    }
    final frame = _javaFrameOf(line);
    if (frame != null) {
      frames.add(frame);
    } else if (frames.isEmpty && enclosing.isEmpty) {
      exceptionType ??= _exceptionType(line);
    }
  }
  return (exceptionType: exceptionType, frames: frames);
}

/// The frames of the main thread of an ANR trace: the `"main"` block of an
/// ART thread dump, or every `at` line when there is no thread header (as the
/// Android handler reports an ANR, docs/contract.md section 5.1).
List<SymbolInfo> parseAnrTrace(String trace) {
  final lines = const LineSplitter().convert(trace);
  final main = lines.indexWhere((line) => line.startsWith('"main"'));
  final frames = <SymbolInfo>[];
  for (final line in main < 0 ? lines : lines.skip(main + 1)) {
    // A blank line or the next thread's header ends the main thread.
    if (main >= 0 && (line.trim().isEmpty || line.startsWith('"'))) break;
    if (_javaFrameOf(line.trim()) case final frame?) frames.add(frame);
  }
  return frames;
}

String _exceptionType(String header) => header.split(': ').first.trim();

SymbolInfo? _javaFrameOf(String line) {
  final m = _javaFrame.firstMatch(line);
  if (m == null) return null;
  // `File.kt:12`, `File.kt`, `Unknown Source`, `Native Method` (ART dumps
  // write `Native method`).
  final location = m[2]!;
  final colon = location.lastIndexOf(':');
  final number = colon < 0 ? null : int.tryParse(location.substring(colon + 1));
  final file = number == null ? location : location.substring(0, colon);
  return (
    symbol: m[1],
    file:
        const {
          '',
          'Unknown Source',
          'Native Method',
          'Native method',
        }.contains(file)
        ? null
        : file,
    line: number,
    column: null,
  );
}

String? _text(Object? value) =>
    value is String && value.isNotEmpty && value != '??' ? value : null;

int? _positive(Object? value) => value is int && value > 0 ? value : null;
