import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'url_pattern.dart';

/// Receives each finished trace as the fields of a `trace` item
/// (docs/contract.md section 2.2): `kind`, `name`, `at`, `duration_ms`,
/// `attributes` and `metrics`. Must not throw.
typedef TraceSink = void Function(Map<String, Object?> trace);

/// The most attributes of a trace.
const maxAttributes = 16;

/// The most metrics of a trace.
const maxMetrics = 32;

/// Whether the database takes [value] as a metric: a number a double holds,
/// and not a subnormal one (`crashlytics_number_ok`).
bool fitsDouble(num value) {
  final abs = value.abs();
  return abs == 0 || (abs >= 1e-307 && abs <= 1e308);
}

/// Makes traces on the clock [now] and hands each finished one to [sink]:
/// what `SupabasePerformance`, the HTTP client, the screen traces and the
/// app start record through.
class TraceRecorder {
  /// A recorder on the clock [now] that hands traces to [sink].
  TraceRecorder({required this.now, required this.sink});

  /// The clock of the start and the duration of every trace.
  final DateTime Function() now;

  /// Where finished traces go.
  final TraceSink sink;

  /// A trace of [kind] (`custom`, `screen`), not started.
  Trace newTrace(String name, {String kind = 'custom'}) =>
      Trace._(this, kind, name);

  /// A metric for one [method] request to [url], not started.
  HttpMetric newHttpMetric(Uri url, String method) =>
      HttpMetric._(this, reduceUrl(url, method), method);

  /// Hands [sink] a trace of [kind] named [name] that ran from [start] until
  /// now, with [attributes] and [metrics] already within their limits.
  void record({
    required String kind,
    required String name,
    required DateTime start,
    Map<String, String> attributes = const {},
    Map<String, num> metrics = const {},
  }) {
    sink({
      'kind': kind,
      'name': cutChars(name, maxTraceChars),
      'at': _iso(start),
      // The wall clock can go back; the database refuses a negative time.
      'duration_ms': math.max(
        0.0,
        now().difference(start).inMicroseconds / 1000,
      ),
      'attributes': {...attributes},
      'metrics': {...metrics},
    });
  }
}

/// A piece of work timed from [start] to [stop], with attributes and
/// metrics: a `custom` trace (docs/contract.md section 2.2). Get one from
/// `SupabasePerformance.instance.newTrace`.
///
/// Nothing here throws. A call out of order (a second [start], [stop] before
/// [start] or twice, a change after [stop]) and a value over a limit are
/// ignored, with a `debugPrint` in debug builds.
class Trace {
  Trace._(this._recorder, this._kind, String name)
    : name = cutChars(name, maxTraceChars);

  final TraceRecorder _recorder;
  final String _kind;
  final _attributes = <String, String>{};
  final _metrics = <String, num>{};
  DateTime? _startedAt;
  bool _stopped = false;

  /// The name of the trace, cut to 100 characters.
  final String name;

  /// Starts timing.
  void start() {
    if (_startedAt != null) {
      return _ignore('start', _stopped ? 'stopped' : 'started already');
    }
    _startedAt = _recorder.now();
  }

  /// Stops timing and records the trace.
  void stop() {
    final startedAt = _startedAt;
    if (startedAt == null || _stopped) {
      return _ignore('stop', _stopped ? 'stopped already' : 'not started');
    }
    _stopped = true;
    _recorder.record(
      kind: _kind,
      name: name,
      start: startedAt,
      attributes: _attributes,
      metrics: _metrics,
    );
  }

  /// Sets the attribute [name] to [value], at most 100 characters. A trace
  /// holds at most 16 attributes.
  void putAttribute(String name, String value) {
    if (_stopped) return _ignore('putAttribute', 'stopped');
    if (value.runes.length > maxTraceChars) {
      return _ignore('putAttribute', '"$name" is over $maxTraceChars chars');
    }
    if (_attributes.length >= maxAttributes && !_attributes.containsKey(name)) {
      return _ignore('putAttribute', 'it has $maxAttributes attributes');
    }
    _attributes[name] = value;
  }

  /// Removes the attribute [name].
  void removeAttribute(String name) => _attributes.remove(name);

  /// The value of the attribute [name], or null.
  String? getAttribute(String name) => _attributes[name];

  /// Adds [value] to the metric [name], which starts at 0.
  void incrementMetric(String name, num value) =>
      _setMetric('incrementMetric', name, getMetric(name) + value);

  /// Sets the metric [name] to [value]. A trace holds at most 32 metrics,
  /// each a number a double holds.
  void setMetric(String name, num value) =>
      _setMetric('setMetric', name, value);

  /// The value of the metric [name], 0 when it was never set.
  num getMetric(String name) => _metrics[name] ?? 0;

  void _setMetric(String call, String name, num value) {
    if (_stopped) return _ignore(call, 'stopped');
    if (!fitsDouble(value)) {
      return _ignore(call, '"$name" = $value is no double');
    }
    if (_metrics.length >= maxMetrics && !_metrics.containsKey(name)) {
      return _ignore(call, 'it has $maxMetrics metrics');
    }
    _metrics[name] = value;
  }

  void _ignore(String call, String why) {
    if (kDebugMode) {
      debugPrint('supabase_crashlytics: $call of trace "$name" ignored: $why.');
    }
  }
}

/// One HTTP request timed from [start] to [stop]: an `http` trace
/// (docs/contract.md sections 2.2 and 7). Get one from
/// `SupabasePerformance.instance.newHttpMetric`, or let a
/// `CrashlyticsHttpClient` make them.
///
/// The URL is recorded as its host and path, with ids replaced by `*`. As
/// for [Trace], calls out of order are ignored, never thrown.
class HttpMetric {
  HttpMetric._(TraceRecorder recorder, this._url, String method)
    : _method = cutChars(method.toUpperCase(), maxTraceChars),
      _trace = Trace._(recorder, 'http', _url.name);

  final ({String host, String path, String name}) _url;
  final String _method;
  final Trace _trace;
  String? _error;

  /// The status code of the response; null, recorded as `"0"`, when no
  /// response arrived.
  int? httpResponseCode;

  /// The size of the request body in bytes, when known.
  int? requestPayloadSize;

  /// The size of the response body in bytes, when known.
  int? responsePayloadSize;

  /// The `content-type` of the response, when known.
  String? responseContentType;

  /// Starts timing, before the request is sent.
  void start() => _trace.start();

  /// Stops timing, once the response arrived or failed, and records it.
  void stop() {
    if (_trace._startedAt != null && !_trace._stopped) {
      _trace
        ..putAttribute('method', _method)
        ..putAttribute('status', '${httpResponseCode ?? 0}')
        ..putAttribute('host', _url.host)
        ..putAttribute('path', _url.path);
      if (responseContentType case final type?) {
        _trace.putAttribute('content_type', cutChars(type, maxTraceChars));
      }
      if (_error case final error?) _trace.putAttribute('error', error);
      if (requestPayloadSize case final bytes?) {
        _trace.setMetric('request_bytes', bytes);
      }
      if (responsePayloadSize case final bytes?) {
        _trace.setMetric('response_bytes', bytes);
      }
    }
    _trace.stop();
  }
}

/// Marks [metric] as a request that got no response because of [error]:
/// status `"0"` and the `error` attribute naming its type.
void httpMetricFailed(HttpMetric metric, Object error) {
  metric
    ..httpResponseCode = null
    .._error = cutChars('${error.runtimeType}', maxTraceChars);
}

// shortcut: a copy of the core's isoTimestamp until this branch sits on the
// core; stage 2 imports it instead.
String _iso(DateTime time) {
  if (time.isUtc) return time.toIso8601String();
  final offset = time.timeZoneOffset;
  final minutes = offset.inMinutes.abs();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${time.toIso8601String()}${offset.isNegative ? '-' : '+'}'
      '${two(minutes ~/ 60)}:${two(minutes % 60)}';
}
