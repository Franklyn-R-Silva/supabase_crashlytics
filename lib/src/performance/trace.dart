import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../core/ids.dart';
import 'url_pattern.dart';

/// Receives each finished trace as the fields of a `trace` item
/// (docs/contract.md section 2.2): `kind`, `name`, `at`, `duration_ms`,
/// `attributes` and `metrics`. Must not throw.
typedef TraceSink = Future<void> Function(Map<String, Object?> trace);

/// The most attributes of a trace.
const maxAttributes = 16;

/// The most metrics of a trace.
const maxMetrics = 32;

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
      Trace._(this, kind, name, maxAttributes);

  /// A metric for one [method] request to [url], not started.
  HttpMetric newHttpMetric(Uri url, String method) =>
      HttpMetric._(this, reduceUrl(url, method), method);

  /// Hands [sink] a trace of [kind] named [name] that ran from [start] until
  /// now, with [attributes] and [metrics] already within their limits.
  Future<void> record({
    required String kind,
    required String name,
    required DateTime start,
    Map<String, String> attributes = const {},
    Map<String, int> metrics = const {},
  }) => sink({
    'kind': kind,
    'name': cutChars(name, maxTraceChars),
    'at': isoTimestamp(start),
    // The wall clock can go back; the database refuses a negative time.
    'duration_ms': math.max(0.0, now().difference(start).inMicroseconds / 1000),
    'attributes': {...attributes},
    'metrics': {...metrics},
  });
}

/// A piece of work timed from [start] to [stop], with attributes and
/// metrics: a `custom` trace (docs/contract.md section 2.2). Get one from
/// `SupabasePerformance.instance.newTrace`.
///
/// Nothing here throws. A call out of order (a second [start], [stop] before
/// [start] or twice, a change after [stop]) and a value over a limit are
/// ignored, with a `debugPrint` in debug builds.
class Trace {
  Trace._(this._recorder, this._kind, String name, this._maxAttributes)
    : _name = cutChars(name, maxTraceChars);

  final TraceRecorder _recorder;
  final String _kind;
  final String _name;
  final int _maxAttributes;
  final _attributes = <String, String>{};
  final _metrics = <String, int>{};
  DateTime? _startedAt;
  bool _stopped = false;

  /// Starts timing.
  Future<void> start() async {
    if (_startedAt != null) {
      return _ignore('start', _stopped ? 'stopped' : 'started already');
    }
    _startedAt = _recorder.now();
  }

  /// Stops timing and records the trace; completes once it is queued.
  Future<void> stop() async {
    final startedAt = _startedAt;
    if (startedAt == null || _stopped) {
      return _ignore('stop', _stopped ? 'stopped already' : 'not started');
    }
    _stopped = true;
    await _recorder.record(
      kind: _kind,
      name: _name,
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
    if (_attributes.length >= _maxAttributes &&
        !_attributes.containsKey(name)) {
      return _ignore('putAttribute', 'it has $_maxAttributes attributes');
    }
    _attributes[name] = value;
  }

  /// Removes the attribute [name].
  void removeAttribute(String name) => _attributes.remove(name);

  /// The value of the attribute [name], or null.
  String? getAttribute(String name) => _attributes[name];

  /// Every attribute, as a copy.
  Map<String, String> getAttributes() => {..._attributes};

  /// Adds [value] to the metric [name], which starts at 0.
  void incrementMetric(String name, int value) =>
      _setMetric('incrementMetric', name, getMetric(name) + value);

  /// Sets the metric [name] to [value]. A trace holds at most 32 metrics.
  void setMetric(String name, int value) =>
      _setMetric('setMetric', name, value);

  /// The value of the metric [name], 0 when it was never set.
  int getMetric(String name) => _metrics[name] ?? 0;

  void _setMetric(String call, String name, int value) {
    if (_stopped) return _ignore(call, 'stopped');
    if (_metrics.length >= maxMetrics && !_metrics.containsKey(name)) {
      return _ignore(call, 'it has $maxMetrics metrics');
    }
    _metrics[name] = value;
  }

  void _ignore(String call, String why) {
    if (kDebugMode) {
      debugPrint(
        'supabase_crashlytics: $call of trace "$_name" ignored: $why.',
      );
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
      _trace = Trace._(recorder, 'http', _url.name, maxAttributes - _own);

  // method, status, host, path, content_type and error: room is kept for
  // them, and they replace an attribute of the same name.
  static const _own = 6;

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
  Future<void> start() => _trace.start();

  /// Stops timing, once the response arrived or failed, and records it;
  /// completes once it is queued.
  Future<void> stop() {
    if (_trace._startedAt != null && !_trace._stopped) {
      _trace._attributes.addAll({
        'method': _method,
        'status': '${httpResponseCode ?? 0}',
        'host': _url.host,
        'path': _url.path,
        if (responseContentType case final type?)
          'content_type': cutChars(type, maxTraceChars),
        'error': ?_error,
      });
      _trace._metrics.addAll({
        'request_bytes': ?requestPayloadSize,
        'response_bytes': ?responsePayloadSize,
      });
    }
    return _trace.stop();
  }

  /// Sets the attribute [name] to [value], at most 100 characters. A metric
  /// holds at most 10 attributes of the app's: the rest of the 16 a trace
  /// may have is kept for its own (`method`, `status`, `host`, `path`,
  /// `content_type`, `error`), which replace an attribute of the same name.
  void putAttribute(String name, String value) =>
      _trace.putAttribute(name, value);

  /// Removes the attribute [name].
  void removeAttribute(String name) => _trace.removeAttribute(name);

  /// The value of the attribute [name], or null.
  String? getAttribute(String name) => _trace.getAttribute(name);

  /// Every attribute, as a copy.
  Map<String, String> getAttributes() => _trace.getAttributes();
}

/// Marks [metric] as a request that got no response because of [error]:
/// status `"0"` and the `error` attribute naming its type.
void httpMetricFailed(HttpMetric metric, Object error) {
  metric
    ..httpResponseCode = null
    .._error = cutChars('${error.runtimeType}', maxTraceChars);
}
