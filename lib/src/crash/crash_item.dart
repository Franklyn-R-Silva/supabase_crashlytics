import '../core/ids.dart';
import 'fingerprint.dart';

/// The limits of a `crash` item (docs/contract.md section 2.2), which the
/// database checks: an item over one of them is rejected, so every field is
/// cut to fit before it is queued.
abstract final class CrashLimits {
  /// `stack_trace`, in bytes of UTF-8.
  static const stackTraceBytes = 128 * 1024;

  /// `message` and `reason` each, in bytes of UTF-8.
  static const messageBytes = 4 * 1024;

  /// How many `frames` are kept, from the top.
  static const frames = 256;

  /// How many custom `keys`.
  static const keys = 64;

  /// The length of a custom key's name, in characters.
  static const keyLength = 64;

  /// The length of a custom key's string value, in characters.
  static const keyValueLength = 1024;

  /// How many `logs` are kept, the last ones.
  static const logs = 64;

  /// The length of a log's message, in characters.
  static const logLength = 1024;

  /// `user_id` and each string of `app`, in characters.
  static const shortText = 256;

  /// `exception_type`, in characters.
  static const exceptionTypeLength = 1024;

  /// `build_id`, in characters: a longer one is not a build ID and is left
  /// out.
  static const buildIdLength = 128;
}

/// The fields of a `crash` item that are about the crash (everything but
/// `type`, `id`, `session_id`, `at` and `user_id`), each cut to
/// [CrashLimits], with [frames] marked in-app and the fingerprint, title and
/// subtitle of docs/contract.md section 6. [appPackage] is the app's
/// package name, which marks JVM frames in-app.
///
/// [keys] are read by [crashKeys] and [logs] by [crashLogs]. The
/// exception type is cut before the fingerprint is computed, so that the
/// symbolize command, which reads it back, computes the same one.
Map<String, Object?> crashFields({
  required String kind,
  required bool fatal,
  required String exceptionType,
  String? message,
  String? reason,
  String? stackTrace,
  List<CrashFrame> frames = const [],
  Set<String> inAppPackages = const {},
  String? appPackage,
  bool obfuscated = false,
  String? buildId,
  Map<String, Object?> keys = const {},
  List<Object?> logs = const [],
  Map<String, Object?>? app,
}) {
  final type = cutCharacters(exceptionType, CrashLimits.exceptionTypeLength);
  final kept = markInAppFrames(
    frames.take(CrashLimits.frames).toList(),
    inAppPackages: inAppPackages,
    appPackage: appPackage,
  );
  final fingerprint = computeFingerprint(
    kind: kind,
    exceptionType: type,
    message: message,
    frames: kept,
    inAppPackages: inAppPackages,
    appPackage: appPackage,
  );
  return {
    'fatal': fatal,
    'kind': kind,
    'exception_type': type,
    'message': message == null
        ? null
        : cutUtf8(message, CrashLimits.messageBytes),
    'reason': reason == null ? null : cutUtf8(reason, CrashLimits.messageBytes),
    'stack_trace': stackTrace == null
        ? null
        : cutUtf8(stackTrace, CrashLimits.stackTraceBytes),
    'frames': [for (final frame in kept) frame.toJson()],
    'fingerprint': fingerprint.hash,
    'title': fingerprint.title,
    'subtitle': fingerprint.subtitle,
    'obfuscated': obfuscated,
    'build_id': buildId != null && buildId.length <= CrashLimits.buildIdLength
        ? buildId
        : null,
    'keys': crashKeys(keys),
    'logs': crashLogs(logs),
    'app': app == null
        ? null
        : {
            for (final name in const ['version', 'build', 'package'])
              name: switch (app[name]) {
                final String value => cutCharacters(
                  value,
                  CrashLimits.shortText,
                ),
                _ => null,
              },
            'revision': ?appRevision(app['revision']),
          },
  };
}

/// The custom keys the contract allows, at most [CrashLimits.keys]: keys of
/// at most [CrashLimits.keyLength] characters whose [crashKeyValue] is not
/// null.
Map<String, Object> crashKeys(Map<String, Object?> keys) {
  final result = <String, Object>{};
  for (final MapEntry(:key, :value) in keys.entries) {
    if (result.length == CrashLimits.keys) break;
    if (key.runes.length > CrashLimits.keyLength) continue;
    if (crashKeyValue(value) case final allowed?) result[key] = allowed;
  }
  return result;
}

/// [value] as a custom key's value may be: a string cut to
/// [CrashLimits.keyValueLength] characters, a boolean, or a number the
/// database stores as a double (0, or a magnitude from 1e-307 to 1e308). A
/// number outside that range (NaN and the infinities included) becomes its
/// text, so that it cannot make the server refuse the whole crash. Null for
/// any other type.
Object? crashKeyValue(Object? value) => switch (value) {
  final String text => cutCharacters(text, CrashLimits.keyValueLength),
  final bool flag => flag,
  final num number
      when number == 0 || (number.abs() >= 1e-307 && number.abs() <= 1e308) =>
    number,
  final num number => '$number',
  _ => null,
};

/// The last [CrashLimits.logs] valid entries of [logs], each `{"at",
/// "message"}` with the message cut to [CrashLimits.logLength] characters.
List<Map<String, String>> crashLogs(List<Object?> logs) {
  final valid = [
    for (final entry in logs)
      if (entry case {
        'at': final String at,
        'message': final String message,
      } when _timestamp.hasMatch(at))
        {'at': at, 'message': cutCharacters(message, CrashLimits.logLength)},
  ];
  return valid.length <= CrashLimits.logs
      ? valid
      : valid.sublist(valid.length - CrashLimits.logs);
}

// The timestamps the database accepts: ISO 8601 with an offset.
final _timestamp = RegExp(
  r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?'
  r'(?:Z|[+-](?:0\d|1[0-4])(?::?[0-5]\d)?)$',
);

/// [text] cut to at most [maxBytes] bytes of UTF-8 as it is sent, never in
/// the middle of a character: U+0000 and lone surrogates, which the uploader
/// replaces with U+FFFD, count as its 3 bytes.
String cutUtf8(String text, int maxBytes) {
  // A UTF-16 code unit is at most 3 bytes of UTF-8.
  if (text.length * 3 <= maxBytes) return text;
  var bytes = 0;
  var end = 0;
  for (final rune in text.runes) {
    // U+0000 is sent as U+FFFD, 3 bytes, like a lone surrogate (which
    // `runes` gives as itself, so it counts 3 below): the limit is on what
    // is sent.
    bytes += rune == 0
        ? 3
        : rune < 0x80
        ? 1
        : rune < 0x800
        ? 2
        : rune < 0x10000
        ? 3
        : 4;
    if (bytes > maxBytes) return text.substring(0, end);
    end += rune > 0xffff ? 2 : 1;
  }
  return text;
}
