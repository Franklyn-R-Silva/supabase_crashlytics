import 'dart:async';

import 'package:http/http.dart' as http;

import '../core/core.dart';
import 'trace.dart';

/// Where [CrashlyticsHttpClient] records; null while performance is not
/// being recorded, and then the client only forwards.
TraceRecorder? httpTraceRecorder;

/// An `http` client that records an `http` trace for every request it sends
/// through the client it wraps (docs/contract.md sections 2.2 and 7):
/// method, host and path, status, request and response sizes, content type
/// and the time from sending until the response body was read.
///
/// ```dart
/// await Supabase.initialize(
///   url: url,
///   anonKey: anonKey,
///   httpClient: CrashlyticsHttpClient(http.Client()),
/// );
/// ```
///
/// A request that gets no response is recorded with status `"0"` and the
/// type of the error, which is rethrown unchanged. A response whose body is
/// never listened to is not recorded. The ingest calls of
/// supabase_crashlytics are never recorded.
class CrashlyticsHttpClient extends http.BaseClient {
  /// A client that sends through [inner] and records what it sends.
  CrashlyticsHttpClient(http.Client inner) : _inner = inner;

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final recorder = httpTraceRecorder;
    if (recorder == null ||
        request.url.path.endsWith(CrashlyticsCore.ingestPath)) {
      return _inner.send(request);
    }
    return _send(recorder, request);
  }

  Future<http.StreamedResponse> _send(
    TraceRecorder recorder,
    http.BaseRequest request,
  ) async {
    final metric = recorder.newHttpMetric(request.url, request.method)
      ..requestPayloadSize = request.contentLength;
    unawaited(metric.start());
    final http.StreamedResponse response;
    try {
      response = await _inner.send(request);
    } catch (error) {
      httpMetricFailed(metric, error);
      unawaited(metric.stop());
      rethrow;
    }
    metric
      ..httpResponseCode = response.statusCode
      ..responseContentType = response.headers['content-type'];
    final body = _counted(response.stream, (bytes) {
      metric.responsePayloadSize = bytes;
      unawaited(metric.stop());
    });
    return switch (response) {
      http.BaseResponseWithUrl(:final url) => _CountedResponseWithUrl(
        body,
        response,
        url,
      ),
      _ => _CountedResponse(body, response),
    };
  }

  @override
  void close() => _inner.close();
}

/// [body] as it is, calling [done] with the bytes read once, when it ends,
/// fails or is cancelled.
Stream<List<int>> _counted(
  Stream<List<int>> body,
  void Function(int bytes) done,
) {
  var bytes = 0;
  var ended = false;
  var sourceDone = false;
  void end() {
    if (ended) return;
    ended = true;
    done(bytes);
  }

  late StreamSubscription<List<int>> source;
  final controller = StreamController<List<int>>(sync: true);
  controller
    ..onListen = () {
      source = body.listen(
        (chunk) {
          bytes += chunk.length;
          controller.add(chunk);
        },
        onError: (Object error, StackTrace stack) {
          end();
          controller.addError(error, stack);
        },
        onDone: () {
          sourceDone = true;
          end();
          controller.close();
        },
      );
    }
    ..onPause = (() => source.pause())
    ..onResume = (() => source.resume())
    ..onCancel = () {
      end();
      // A finished source needs no cancel, and the reader's done event then
      // does not wait for one.
      return sourceDone ? null : source.cancel();
    };
  return controller.stream;
}

class _CountedResponse extends http.StreamedResponse {
  _CountedResponse(Stream<List<int>> body, http.StreamedResponse response)
    : super(
        body,
        response.statusCode,
        contentLength: response.contentLength,
        request: response.request,
        headers: response.headers,
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
        reasonPhrase: response.reasonPhrase,
      );
}

// Keeps the URL after redirects that the inner client reported.
class _CountedResponseWithUrl extends _CountedResponse
    implements http.BaseResponseWithUrl {
  _CountedResponseWithUrl(super.body, super.response, this.url);

  @override
  final Uri url;
}
