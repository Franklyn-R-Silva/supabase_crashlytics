import 'dart:convert';

import 'fingerprint.dart';

/// A stack trace read into frames by [parseStackTrace].
class ParsedStackTrace {
  /// A parsed trace.
  const ParsedStackTrace({
    required this.frames,
    this.buildId,
    this.obfuscated = false,
  });

  /// The frames, top first. Async gaps are not frames and are left out.
  final List<CrashFrame> frames;

  /// The build ID of the snapshot, from the header of a non-symbolic trace;
  /// null otherwise.
  final String? buildId;

  /// Whether the trace is the non-symbolic format of an app built with
  /// `--split-debug-info` (and usually `--obfuscate`): its frames are
  /// offsets in `libapp.so` (`App` on iOS and macOS) that only the symbolize
  /// command can turn into code.
  final bool obfuscated;
}

/// The longest line [parseStackTrace] reads as a frame; a longer one is
/// kept whole as a frame with only `symbol`, so that no pattern runs over
/// it.
const maxLineLength = 4096;

/// Reads the text of [stackTrace] (a [StackTrace], including the `Trace` and
/// `Chain` of package:stack_trace, or a string) into frames, top first.
///
/// Understands the Dart VM's symbolic format (`#0  Foo.bar (package:...)`),
/// package:stack_trace's (`package:app/foo.dart 12:3  Foo.bar`), the
/// non-symbolic format of `--split-debug-info` builds, and, as well as it
/// can, the JavaScript traces of web builds (Chrome and Firefox styles). A
/// line it does not recognize becomes a frame with only `symbol`. Never
/// throws.
ParsedStackTrace parseStackTrace(Object stackTrace) =>
    _parse(LineSplitter.split('$stackTrace').toList());

/// The text of [stackTrace] without its first [count] frames, as
/// [parseStackTrace] counts them. The lines that are not frames (the header
/// of the non-symbolic format, the message line of a JavaScript error, async
/// gaps) stay, so the rest parses as before. Never throws.
String withoutTopFrames(Object stackTrace, int count) {
  final lines = LineSplitter.split('$stackTrace').toList();
  final frameLines = <int>[];
  _parse(lines, frameLines);
  final dropped = frameLines.take(count).toSet();
  return [
    for (final (index, line) in lines.indexed)
      if (!dropped.contains(index)) line,
  ].join('\n');
}

// Parses [rawLines]; [frameLines], when given, gets the index of the line
// of each frame.
ParsedStackTrace _parse(List<String> rawLines, [List<int>? frameLines]) {
  final lines = [for (final line in rawLines) line.trim()];
  // A JavaScript error's trace starts with its message, which is not a frame.
  final javaScript = lines.any(
    (line) => line.length <= maxLineLength && _chromeFrame.hasMatch(line),
  );
  final frames = <CrashFrame>[];
  String? os;
  String? buildId;
  BigInt? dsoBase;
  var obfuscated = false;
  for (final (index, line) in lines.indexed) {
    if (line.isEmpty || _gap.hasMatch(line) || _headerLine.hasMatch(line)) {
      continue;
    }
    final before = frames.length;
    RegExpMatch? match;
    if (line.length > maxLineLength) {
      frames.add(CrashFrame(symbol: line));
    } else if ((match = _osLine.firstMatch(line)) != null) {
      os = match![1];
    } else if ((match = _buildIdLine.firstMatch(line)) != null) {
      buildId = match![1];
    } else if ((match = _dsoBaseLine.firstMatch(line)) != null) {
      dsoBase = BigInt.tryParse(match![1]!, radix: 16);
    } else if ((match = _nonSymbolicFrame.firstMatch(line)) != null) {
      obfuscated = true;
      frames.add(_nonSymbolic(match!, os, dsoBase));
    } else if ((match = _vmFrame.firstMatch(line)) != null) {
      frames.add(_dartFrame(match![1]!, match[2]!, match[3], match[4]));
    } else if ((match = _chromeFrame.firstMatch(line)) != null) {
      final location = match![2] ?? match[3]!;
      final parts = _jsLocation.firstMatch(location);
      frames.add(
        parts == null
            ? _dartFrame(match[1], location, null, null)
            : _dartFrame(match[1], parts[1]!, parts[2], parts[3]),
      );
    } else if ((match = _firefoxFrame.firstMatch(line)) != null) {
      final symbol = match![1]!;
      frames.add(
        _dartFrame(
          symbol.isEmpty ? null : symbol,
          match[2]!,
          match[3],
          match[4],
        ),
      );
    } else if ((match = _traceFrame.firstMatch(line)) != null &&
        _isLocation(match![1]!)) {
      // package:stack_trace writes closures as <fn>, the VM as <anonymous
      // closure>: the same frame keeps the same key either way.
      final symbol = match[4]!.replaceAll('<fn>', '<anonymous closure>');
      frames.add(_dartFrame(symbol, match[1]!, match[2], match[3]));
    } else if (!(javaScript && frames.isEmpty)) {
      frames.add(CrashFrame(symbol: line));
    }
    if (frames.length > before) frameLines?.add(index);
  }
  return ParsedStackTrace(
    frames: frames,
    buildId: buildId,
    obfuscated: obfuscated,
  );
}

// `<asynchronous suspension>` (VM) and `===== asynchronous gap ===` (Chain).
final _gap = RegExp(r'^(?:<asynchronous suspension>|===== asynchronous gap )');

// Lines of the non-symbolic header that hold nothing a crash item keeps.
final _headerLine = RegExp(
  r'^(?:\*\*\* \*\*\*|pid: \d|isolate_instructions(?:=|: )|'
  r'loading_unit(?:=|: )|Warning: This VM has been configured)',
);
final _osLine = RegExp(r'^os(?:=|: )(\S+?),? arch(?:=|: )');
final _buildIdLine = RegExp(r"^build_id(?:=|: )'([\da-fA-F]+)'");
final _dsoBaseLine = RegExp(r'^isolate_dso_base(?:=|: )([\da-fA-F]+)');

// `#00 abs 0000007a3c26d7f3 virt 00000000001e26d7 _kDartSnapshotText+0x1a07`,
// the format of package:native_stack_traces, which `flutter symbolize` reads.
final _nonSymbolicFrame = RegExp(
  r'^#\d+ abs ([\da-fA-F]+)(?: unit \d+)?(?: virt ([\da-fA-F]+))?(?: (.*))?$',
);

// `#12     Foo.bar.<anonymous closure> (package:app/foo.dart:12:3)`.
final _vmFrame = RegExp(r'^#\d+\s+(.*) \(([^()]*?)(?::(\d+))?(?::(\d+))?\)$');

// `at Foo.bar (https://host/main.dart.js:12:3)` or `at https://host/x.js:1:2`.
final _chromeFrame = RegExp(r'^at (?:(.+?) \((\S+)\)|(\S+))$');
final _jsLocation = RegExp(r'^(.+?):(\d+)(?::(\d+))?$');

// `Foo.bar@https://host/main.dart.js:12:3` (Firefox, Safari).
final _firefoxFrame = RegExp(r'^([^@]*)@(\S+):(\d+):(\d+)$');

// `package:app/foo.dart 12:3   Foo.bar`, `dart:core   List.first`.
final _traceFrame = RegExp(r'^(\S+)(?: (\d+)(?::(\d+))?)?\s+(\S.*)$');
final _traceLocation = RegExp(
  r'^(?:(?:dart|package|file|https?|org-dartlang-sdk):|/|packages/|dart-sdk/)'
  r'|\.(?:dart|m?js|wasm)$',
);

bool _isLocation(String text) => _traceLocation.hasMatch(text);

final _packageUri = RegExp(r'^package:([^/]+)(?:/|$)');
// A web build's `packages/app/foo.dart`, alone or inside a URL.
final _webPackage = RegExp(r'(?:^|/)packages/([^/]+)/(.+\.dart)$');

CrashFrame _dartFrame(
  String? symbol,
  String file,
  String? line,
  String? column,
) {
  String? package = _packageUri.firstMatch(file)?[1];
  final web = package == null ? _webPackage.firstMatch(file) : null;
  if (web != null) {
    package = web[1];
    file = 'package:${web[1]}/${web[2]}';
  }
  return CrashFrame(
    symbol: symbol,
    file: file,
    line: line == null ? null : int.tryParse(line),
    column: column == null ? null : int.tryParse(column),
    package: package,
  );
}

// shortcut: frames of deferred loading units (`unit 2`) are reported in the
// main module, and symbolize would look them up there; upgrade when an app
// with deferred components needs its crashes grouped.
CrashFrame _nonSymbolic(RegExpMatch match, String? os, BigInt? dsoBase) {
  final absolute = match[1]!;
  final virtual = match[2];
  String? offset;
  if (virtual != null) {
    offset = _hex(virtual);
  } else if (dsoBase != null) {
    final address = BigInt.tryParse(absolute, radix: 16);
    if (address != null && address >= dsoBase) {
      offset = '0x${(address - dsoBase).toRadixString(16)}';
    }
  }
  final rest = match[3];
  return CrashFrame(
    // Without an offset the `_kDartSnapshotText+0x…` symbol is all there is.
    symbol: offset == null && rest != null && rest.isNotEmpty ? rest : null,
    module: os == 'ios' || os == 'macos' ? 'App' : 'libapp.so',
    address: _hex(absolute),
    offset: offset,
  );
}

// Lowercase, without leading zeros: parsing into an int would overflow on
// the web, where the same parser runs.
String _hex(String digits) {
  final trimmed = digits.toLowerCase().replaceFirst(RegExp('^0+(?=.)'), '');
  return '0x$trimmed';
}
