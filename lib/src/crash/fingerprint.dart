import 'dart:convert';

import 'package:crypto/crypto.dart';

/// One frame of a crash's stack trace, as the `frames` of a `crash` item
/// (docs/contract.md section 2.2).
///
/// A Dart frame has [file], [line], [column] and [package]; a native frame
/// (and an obfuscated Dart frame) has [module], [address] and [offset]. Every
/// field may be null: a line of a stack trace that could not be parsed is
/// kept as a frame with only [symbol].
class CrashFrame {
  /// A frame with the given fields; [inApp] is usually set later by
  /// [markInAppFrames].
  const CrashFrame({
    this.symbol,
    this.file,
    this.line,
    this.column,
    this.package,
    this.module,
    this.address,
    this.offset,
    this.inApp = false,
  });

  /// Reads a frame of the contract's JSON. A field of the wrong type is read
  /// as null, so a frame written by another part never throws here.
  factory CrashFrame.fromJson(Map<String, Object?> json) {
    String? text(String key) => switch (json[key]) {
      final String value => value,
      _ => null,
    };
    int? number(String key) => switch (json[key]) {
      final num value when value.isFinite => value.toInt(),
      _ => null,
    };
    return CrashFrame(
      symbol: text('symbol'),
      file: text('file'),
      line: number('line'),
      column: number('column'),
      package: text('package'),
      module: text('module'),
      address: text('address'),
      offset: text('offset'),
      inApp: json['in_app'] == true,
    );
  }

  /// The function or method: `CartPage.build`, `-[NSObject foo]`; null when
  /// unknown.
  final String? symbol;

  /// The source file as the trace names it: `package:shop/cart.dart`,
  /// `dart:core-patch/growable_array.dart`, `MainActivity.java`.
  final String? file;

  /// The 1-based line in [file].
  final int? line;

  /// The 1-based column in [file].
  final int? column;

  /// The Dart package of [file]: `shop` for `package:shop/cart.dart`.
  final String? package;

  /// The binary of a native frame, as the full path the loader reports
  /// (`/data/app/~~x==/com.example-y==/lib/arm64/libapp.so`); `libapp.so` or
  /// `App` alone in the frames of an obfuscated Dart trace.
  final String? module;

  /// The absolute address of a native frame, in hex with `0x`.
  final String? address;

  /// The address relative to the start of [module], in hex with `0x`: what a
  /// symbolizer needs.
  final String? offset;

  /// Whether the frame is the app's own code (docs/contract.md section 6.1).
  final bool inApp;

  /// Whether this is a native frame (it has a [module], [address] or
  /// [offset]), which section 6 keys by module instead of by file.
  bool get isNative => module != null || address != null || offset != null;

  /// This frame with [inApp] set to [value].
  CrashFrame withInApp(bool value) => CrashFrame(
    symbol: symbol,
    file: file,
    line: line,
    column: column,
    package: package,
    module: module,
    address: address,
    offset: offset,
    inApp: value,
  );

  /// The frame as the contract's JSON, every key present.
  Map<String, Object?> toJson() => {
    'symbol': symbol,
    'file': file,
    'line': line,
    'column': column,
    'package': package,
    'module': module,
    'address': address,
    'offset': offset,
    'in_app': inApp,
  };

  @override
  String toString() => 'CrashFrame(${toJson()})';
}

/// How a crash is grouped into an issue (docs/contract.md section 6).
class Fingerprint {
  /// A fingerprint with its parts.
  const Fingerprint({
    required this.hash,
    required this.title,
    required this.subtitle,
  });

  /// The lowercase hex SHA-256 that names the issue.
  final String hash;

  /// The top significant frame: `cart.dart - CartPage.build`, or
  /// `libapp.so - 0x1e26d7` for a native frame without a symbol.
  final String title;

  /// `<exception type>: <message>`, at most [maxSubtitleLength] characters.
  final String subtitle;

  /// The longest [subtitle], in Unicode characters (code points), as the
  /// database counts them.
  static const maxSubtitleLength = 200;

  /// How many frames are significant.
  static const significantFrames = 5;
}

/// The root package of a crash when the app did not name its packages: the
/// package of the first Dart frame that has one and is not Flutter's.
/// `dart:` frames have no package; null when no frame has one.
String? rootPackage(List<CrashFrame> frames) {
  for (final frame in frames) {
    final package = frame.package;
    if (!frame.isNative && package != null && package != 'flutter') {
      return package;
    }
  }
  return null;
}

/// [frames] with `inApp` set by section 6.1:
///
/// - a Dart frame (one with a `package`) when its package is in
///   [inAppPackages], or, when that is empty, is the [rootPackage] of
///   [frames];
/// - a native frame when its module path is inside the app (Android: under
///   `/data/` or `/mnt/expand/`; Apple: inside a `.app/` bundle) and is not
///   the Flutter engine (`libflutter.so`, `Flutter`), or when its module is
///   exactly `libapp.so` or `App`, as in an obfuscated Dart trace;
/// - any other frame, which is how JVM and ANR frames come, when its symbol
///   (`com.example.app.Foo.bar`) starts with [appPackage] or an
///   [inAppPackages] entry followed by a dot.
List<CrashFrame> markInAppFrames(
  List<CrashFrame> frames, {
  Set<String> inAppPackages = const {},
  String? appPackage,
}) {
  final packages = inAppPackages.isNotEmpty
      ? inAppPackages
      : {?rootPackage(frames)};
  final classPrefixes = [
    for (final package in {?appPackage, ...inAppPackages})
      if (package.isNotEmpty) '$package.',
  ];
  bool inApp(CrashFrame frame) {
    if (frame.isNative) return _isAppModule(frame.module);
    if (frame.package != null) return packages.contains(frame.package);
    final symbol = frame.symbol;
    return symbol != null && classPrefixes.any(symbol.startsWith);
  }

  return [for (final frame in frames) frame.withInApp(inApp(frame))];
}

bool _isAppModule(String? module) {
  if (module == null) return false;
  // The non-symbolic Dart format names the app's AOT snapshot without a path.
  if (module == 'libapp.so' || module == 'App') return true;
  final name = _baseName(module);
  if (name == 'libflutter.so' || name == 'Flutter') return false;
  return module.startsWith('/data/') ||
      module.startsWith('/mnt/expand/') ||
      module.contains('.app/');
}

/// Computes the [Fingerprint] of a crash, exactly as docs/contract.md
/// section 6 says, so that the client and the symbolize command group the
/// same crash the same way.
///
/// [kind] is the crash item's kind (`dart`, `flutter`, `jvm`, ...), [frames]
/// the stack trace top first, [appPackage] the `package` of the item's
/// `app`. The frames' own `inApp` is ignored: they are marked again from
/// [inAppPackages] and [appPackage] (see [markInAppFrames]).
Fingerprint computeFingerprint({
  required String kind,
  required String exceptionType,
  String? message,
  required List<CrashFrame> frames,
  Set<String> inAppPackages = const {},
  String? appPackage,
}) {
  final marked = markInAppFrames(
    frames,
    inAppPackages: inAppPackages,
    appPackage: appPackage,
  );
  final inApp = marked.where((frame) => frame.inApp);
  final significant = (inApp.isNotEmpty ? inApp : marked)
      .take(Fingerprint.significantFrames)
      .toList();
  final group = kind == 'dart' || kind == 'flutter' ? 'dart' : kind;
  final key =
      '$group\n$exceptionType\n${significant.map(_frameKey).join('\n')}';
  final subtitle = message == null || message.isEmpty
      ? exceptionType
      : '$exceptionType: $message';
  return Fingerprint(
    hash: sha256.convert(utf8.encode(key)).toString(),
    title: significant.isEmpty ? exceptionType : _title(significant.first),
    subtitle: cutCharacters(subtitle, Fingerprint.maxSubtitleLength),
  );
}

// The module is keyed by its file name: Android and iOS put the app's
// binaries under a directory that changes with every install.
String _frameKey(CrashFrame frame) {
  if (!frame.isNative) return '${frame.file ?? ''}#${frame.symbol ?? ''}';
  final module = _baseName(frame.module ?? '');
  final symbol = frame.symbol;
  return symbol != null ? '$module#$symbol' : '$module+${frame.offset ?? ''}';
}

String _title(CrashFrame frame) {
  final String where;
  final String? what;
  if (frame.isNative) {
    where = _baseName(frame.module ?? '');
    what = frame.symbol ?? frame.offset ?? frame.address;
  } else {
    where = _baseName(frame.file ?? '');
    what = frame.symbol;
  }
  if (where.isEmpty) return what ?? '';
  return what == null ? where : '$where - $what';
}

String _baseName(String path) =>
    path.substring(path.lastIndexOf(RegExp(r'[/\\]')) + 1);

/// [text] cut to at most [max] Unicode characters (code points), as the
/// database's `char_length` counts them, never in the middle of a surrogate
/// pair.
String cutCharacters(String text, int max) {
  if (text.length <= max) return text;
  final runes = text.runes;
  return runes.length <= max ? text : String.fromCharCodes(runes.take(max));
}
