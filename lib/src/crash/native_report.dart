import 'dart:convert';

import 'crash_item.dart';
import 'fingerprint.dart';

/// What [convertNativeReport] made of one native report: the `crash` item,
/// or why there is none.
class NativeReportResult {
  const NativeReportResult._({this.id, this.item, this.error});

  /// The report's id, to delete it once its item is queued (or at once when
  /// it is malformed); null when not even that could be read.
  final String? id;

  /// The `crash` item of docs/contract.md section 2.2, `type`, `id`,
  /// `session_id`, `at` and `user_id` included; null when the report is
  /// malformed.
  final Map<String, Object?>? item;

  /// Why the report is malformed, naming the field: `not JSON`, `v`,
  /// `kind`, ...; null when [item] is set.
  final String? error;
}

/// The kinds of crash a native report can have (docs/contract.md section
/// 5.1).
const nativeReportKinds = {'jvm', 'nsexception', 'signal', 'anr'};

/// Converts one native report file (docs/contract.md section 5.1), as
/// `pendingReports` returns it, into its `crash` item. Never throws: a
/// malformed report (not JSON, an unknown `v`, a missing or mistyped field)
/// gives a result with an [NativeReportResult.error], so that it can be
/// deleted without holding up the others.
///
/// `at` comes from `at_ms`; `user_id`, `session_id`, `keys`, `logs` and
/// `app` from `metadata`; `obfuscated` is true when a native frame has no
/// symbol, and `build_id` is the one of the image of the first in-app frame.
NativeReportResult convertNativeReport(
  String json, {
  Set<String> inAppPackages = const {},
}) {
  final Object? report;
  try {
    report = jsonDecode(json);
  } on FormatException {
    return NativeReportResult._(
      id: _idInText.firstMatch(json)?[1],
      error: 'not JSON',
    );
  }
  if (report is! Map<String, Object?>) {
    return const NativeReportResult._(error: 'not an object');
  }
  final id = report['id'];
  if (id is! String || !_uuid.hasMatch(id)) {
    return const NativeReportResult._(error: 'id');
  }
  NativeReportResult bad(String field) =>
      NativeReportResult._(id: id, error: field);

  if (report['v'] != 1) return bad('v');
  final kind = report['kind'];
  if (kind is! String || !nativeReportKinds.contains(kind)) return bad('kind');
  final fatal = report['fatal'];
  if (fatal is! bool) return bad('fatal');
  final atMs = report['at_ms'];
  if (atMs is! num ||
      !atMs.isFinite ||
      atMs != atMs.truncate() ||
      atMs.abs() > _maxMs) {
    return bad('at_ms');
  }
  final exceptionType = report['exception_type'];
  if (exceptionType is! String || exceptionType.isEmpty) {
    return bad('exception_type');
  }
  final message = report['message'];
  if (message is! String?) return bad('message');
  final stackTrace = report['stack_trace'];
  if (stackTrace is! String?) return bad('stack_trace');
  final frameList = report['frames'] ?? const <Object?>[];
  if (frameList is! List<Object?>) return bad('frames');
  final images = report['images'] ?? const <Object?>[];
  if (images is! List<Object?>) return bad('images');
  final metadata = report['metadata'] ?? const <String, Object?>{};
  if (metadata is! Map<String, Object?>) return bad('metadata');

  final frames = markInAppFrames([
    for (final frame in frameList)
      if (frame is Map<String, Object?>) CrashFrame.fromJson(frame),
  ], inAppPackages: inAppPackages);
  final sessionId = metadata['session_id'];
  final userId = metadata['user_id'];
  final keys = metadata['keys'];
  final logs = metadata['logs'];
  final app = metadata['app'];
  return NativeReportResult._(
    id: id,
    item: {
      'type': 'crash',
      'id': id,
      'session_id': sessionId is String && _uuid.hasMatch(sessionId)
          ? sessionId
          : null,
      'at': DateTime.fromMillisecondsSinceEpoch(
        atMs.toInt(),
        isUtc: true,
      ).toIso8601String(),
      'user_id': userId is String
          ? cutCharacters(userId, CrashLimits.shortText)
          : null,
      ...crashFields(
        kind: kind,
        fatal: fatal,
        exceptionType: exceptionType,
        message: message,
        stackTrace: stackTrace,
        frames: frames,
        inAppPackages: inAppPackages,
        obfuscated: frames.any(
          (frame) => frame.isNative && frame.symbol == null,
        ),
        buildId: _buildId(frames, images),
        keys: keys is Map<String, Object?> ? keys : const {},
        logs: logs is List<Object?> ? logs : const [],
        app: app is Map<String, Object?> ? app : null,
      ),
    },
  );
}

// DateTime's range.
const _maxMs = 8640000000000000;

final _uuid = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
  r'[0-9a-fA-F]{12}$',
);

// The id of a report that is not JSON, so that its file can still go.
final _idInText = RegExp(
  r'"id"\s*:\s*"([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
  r'[0-9a-fA-F]{4}-[0-9a-fA-F]{12})"',
);

/// The build ID of the image that holds the first in-app frame.
String? _buildId(List<CrashFrame> frames, List<Object?> images) {
  final module = frames
      .where((frame) => frame.inApp && frame.module != null)
      .firstOrNull
      ?.module;
  if (module == null) return null;
  for (final image in images) {
    if (image case {
      'name': final String name,
      'build_id': final String buildId,
    } when buildId.isNotEmpty && _sameModule(name, module)) {
      return buildId;
    }
  }
  return null;
}

// One side may give a path and the other the file name.
bool _sameModule(String a, String b) =>
    a == b || a.endsWith('/$b') || b.endsWith('/$a');
