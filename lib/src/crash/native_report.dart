import 'dart:convert';

import 'crash_item.dart';
import 'fingerprint.dart';

/// What [convertNativeReport] made of one native report: the `crash` item,
/// or why there is none.
class NativeReportResult {
  const NativeReportResult._({this.item, this.error});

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

/// Converts the `json` of one native report (docs/contract.md section
/// 5.1), as `pendingReports` returns it, into its `crash` item. Never
/// throws: a malformed report (not JSON, an unknown `v`, a missing or
/// mistyped field) gives a result with an [NativeReportResult.error]; the
/// caller deletes it by the `id` that `pendingReports` gave with it, and
/// goes on with the others.
///
/// `at` comes from `at_ms`; `user_id`, `session_id`, `keys`, `logs` and
/// `app` from `metadata`, whose `app.package` also marks JVM frames in-app;
/// `build_id` is the one of the image of the first in-app frame. A report
/// with `"metadata_at_read": true` (an ANR found at the next launch) has
/// metadata of the run that read it, not of the one that crashed: it is
/// left out, and [appPackage], the package of the app reading the report,
/// marks the JVM frames instead.
/// `obfuscated` is true when a native frame has no symbol, and for `jvm`
/// and `anr` reports when [releaseBuild] (R8 may have renamed the classes).
/// Every field is cut to the limits of section 2.2: the device does not cut
/// them.
NativeReportResult convertNativeReport(
  String json, {
  Set<String> inAppPackages = const {},
  bool releaseBuild = false,
  String? appPackage,
}) {
  final Object? report;
  try {
    report = jsonDecode(json);
  } on FormatException {
    return const NativeReportResult._(error: 'not JSON');
  }
  if (report is! Map<String, Object?>) {
    return const NativeReportResult._(error: 'not an object');
  }
  NativeReportResult bad(String field) => NativeReportResult._(error: field);

  final id = report['id'];
  if (id is! String || !_uuid.hasMatch(id)) return bad('id');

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
  final reported = report['metadata'] ?? const <String, Object?>{};
  if (reported is! Map<String, Object?>) return bad('metadata');
  final metadata = report['metadata_at_read'] == true
      ? const <String, Object?>{}
      : reported;

  final sessionId = metadata['session_id'];
  final userId = metadata['user_id'];
  final keys = metadata['keys'];
  final logs = metadata['logs'];
  final app = switch (metadata['app']) {
    final Map<String, Object?> app => app,
    _ => null,
  };
  final package = switch (app?['package']) {
    final String package => package,
    _ => appPackage,
  };
  final frames = markInAppFrames(
    [
      for (final frame in frameList)
        if (frame is Map<String, Object?>) CrashFrame.fromJson(frame),
    ],
    inAppPackages: inAppPackages,
    appPackage: package,
  );
  return NativeReportResult._(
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
        appPackage: package,
        obfuscated:
            frames.any((frame) => frame.isNative && frame.symbol == null) ||
            (releaseBuild && (kind == 'jvm' || kind == 'anr')),
        buildId: _buildId(frames, images),
        keys: keys is Map<String, Object?> ? keys : const {},
        logs: logs is List<Object?> ? logs : const [],
        app: app,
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
    } when buildId.isNotEmpty && name == module) {
      return buildId;
    }
  }
  return null;
}
