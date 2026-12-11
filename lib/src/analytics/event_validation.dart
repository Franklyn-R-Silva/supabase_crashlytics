import 'automatic_events.dart';

// The patterns of crashlytics_item_error in supabase/crashlytics.sql. Dart's
// `$`, like Postgres's, matches only at the very end.
final _eventName = RegExp(r'^[A-Za-z][A-Za-z0-9_]{0,39}$');
final _propertyName = RegExp(r'^[A-Za-z][A-Za-z0-9_]{0,23}$');

/// An event or user property that `crashlytics_ingest` would skip, as the
/// [ArgumentError] the analytics API throws for it in debug builds.
class AnalyticsArgumentError extends ArgumentError {
  /// The server's [reason] for skipping the item; [value], [name] and
  /// [message] as for [ArgumentError.value].
  AnalyticsArgumentError(
    this.reason,
    Object? value,
    String name,
    String message,
  ) : super.value(value, name, message);

  /// What `crashlytics_ingest` reports for the item (docs/contract.md
  /// section 2.3): `event name`, `event params`, `user_property name` or
  /// `user_property value`.
  final String reason;
}

/// Checks an event as `crashlytics_ingest` does: [name] matches
/// `^[A-Za-z][A-Za-z0-9_]{0,39}$` and [parameters] pass
/// [checkEventParameters]. Unless [automatic], the [automaticEventNames]
/// are refused too, which the server cannot tell apart and accepts.
///
/// [parameters] are the ones sent, default parameters included (see
/// [mergeEventParameters]). Returns null for an event the server stores.
AnalyticsArgumentError? checkEvent(
  String name,
  Map<String, Object?>? parameters, {
  bool automatic = false,
}) {
  if (!_eventName.hasMatch(name)) {
    return AnalyticsArgumentError(
      'event name',
      name,
      'name',
      'must match ${_eventName.pattern}',
    );
  }
  if (!automatic && automaticEventNames.contains(name)) {
    return AnalyticsArgumentError(
      'event name',
      name,
      'name',
      'is logged automatically',
    );
  }
  return checkEventParameters(parameters);
}

/// Checks event [parameters] as `crashlytics_ingest` does: at most 25 keys,
/// each matching the event name pattern, whose values are booleans, numbers
/// that a double holds, or strings of at most 100 characters (Unicode code
/// points, as Postgres counts them). Null values, maps and lists are
/// refused. Returns null when they pass.
AnalyticsArgumentError? checkEventParameters(Map<String, Object?>? parameters) {
  if (parameters == null) return null;
  if (parameters.length > 25) {
    return AnalyticsArgumentError(
      'event params',
      parameters,
      'parameters',
      'has ${parameters.length} parameters (default ones included), '
          'at most 25',
    );
  }
  for (final MapEntry(:key, :value) in parameters.entries) {
    final problem = !_eventName.hasMatch(key)
        ? 'must match ${_eventName.pattern}'
        : switch (value) {
            bool() => null,
            num() when _fitsDouble(value) => null,
            num() => 'is not a number between 1e-307 and 1e308, or 0',
            String() => _stringProblem(value, 100),
            _ => 'must be a string, a number or a boolean',
          };
    if (problem != null) {
      return AnalyticsArgumentError(
        'event params',
        parameters,
        'parameters',
        '"$key" $problem',
      );
    }
  }
  return null;
}

/// Checks default event parameters: as [checkEventParameters], and at most
/// 23 of them, so that every automatic event still fits the limit of 25
/// with the parameters it adds (`screen_view` adds two). Returns null when
/// they pass.
AnalyticsArgumentError? checkDefaultEventParameters(
  Map<String, Object?> parameters,
) =>
    checkEventParameters(parameters) ??
    (parameters.length > 23
        ? AnalyticsArgumentError(
            'event params',
            parameters,
            'defaultParameters',
            'has ${parameters.length} parameters, at most 23: automatic '
                'events add up to 2 of their own',
          )
        : null);

/// Checks a user property as `crashlytics_ingest` does: [name] matches
/// `^[A-Za-z][A-Za-z0-9_]{0,23}$`, and [value] is null (which removes the
/// property) or a string of at most 36 characters (Unicode code points).
/// Returns null when it passes.
///
/// The server's limit of 25 properties per install (`user_property limit`)
/// depends on what it stored, so only the server checks it.
AnalyticsArgumentError? checkUserProperty(String name, String? value) {
  if (!_propertyName.hasMatch(name)) {
    return AnalyticsArgumentError(
      'user_property name',
      name,
      'name',
      'must match ${_propertyName.pattern}',
    );
  }
  final problem = value == null ? null : _stringProblem(value, 36);
  if (problem != null) {
    return AnalyticsArgumentError(
      'user_property value',
      value,
      'value',
      problem,
    );
  }
  return null;
}

/// The parameters an event is sent with: [defaults] (from
/// `setDefaultEventParameters`) and [parameters], which win for a key in
/// both. [checkEvent] then holds the merged set to the limit of 25.
Map<String, Object?> mergeEventParameters(
  Map<String, Object?> defaults,
  Map<String, Object?>? parameters,
) => {...defaults, ...?parameters};

/// The default event parameters after `setDefaultEventParameters(update)`,
/// as Firebase Analytics does it: a null [update] clears them, a null value
/// removes its key, and the other values are added or replace [current].
Map<String, Object> updateDefaultParameters(
  Map<String, Object> current,
  Map<String, Object?>? update,
) {
  if (update == null) return {};
  final result = {...current};
  update.forEach(
    (key, value) => value == null ? result.remove(key) : result[key] = value,
  );
  return result;
}

// crashlytics_number_ok: 0, or an absolute value in [1e-307, 1e308]. A
// double compares as the decimal Dart encodes it, which round-trips.
bool _fitsDouble(num value) {
  final size = value.toDouble().abs();
  return size == 0 || (size >= 1e-307 && size <= 1e308);
}

String? _stringProblem(String value, int maxChars) =>
    value.runes.length > maxChars
    ? 'is longer than $maxChars characters'
    : null;
