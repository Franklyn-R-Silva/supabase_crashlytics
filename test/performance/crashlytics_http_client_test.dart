import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_crashlytics/src/performance/crashlytics_http_client.dart';
import 'package:supabase_crashlytics/src/performance/trace.dart';

/// An inner client whose [send] the test writes.
class FakeClient extends http.BaseClient {
  FakeClient(this.handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request)
  handler;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      handler(request);

  @override
  void close() => closed = true;
}

class ResponseWithUrl extends http.StreamedResponse
    implements http.BaseResponseWithUrl {
  ResponseWithUrl(super.stream, super.statusCode, {required this.url});

  @override
  final Uri url;
}

void main() {
  late List<Map<String, Object?>> traces;
  late DateTime clock;

  setUp(() {
    traces = [];
    clock = DateTime.utc(2026, 12, 11, 12);
    httpTraceRecorder = TraceRecorder(
      now: () => clock,
      sink: (trace) async => traces.add(trace),
    );
    addTearDown(() => httpTraceRecorder = null);
  });

  void advance(int milliseconds) =>
      clock = clock.add(Duration(milliseconds: milliseconds));

  Map<String, Object?> attributes() =>
      traces.single['attributes']! as Map<String, Object?>;
  Map<String, Object?> metrics() =>
      traces.single['metrics']! as Map<String, Object?>;

  test('records a request, from sending to the end of the body', () async {
    final client = CrashlyticsHttpClient(
      MockClient((request) async {
        advance(100);
        return http.Response(
          '{"items": []}',
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );

    final response = await client.get(
      Uri.parse('https://api.example.com/items/42?page=2'),
    );

    expect(response.body, '{"items": []}');
    expect(traces, [
      {
        'kind': 'http',
        'name': 'GET api.example.com/items/*',
        'at': '2026-12-11T12:00:00.000Z',
        'duration_ms': 100.0,
        'attributes': {
          'method': 'GET',
          'status': '200',
          'host': 'api.example.com',
          'path': '/items/*',
          'content_type': 'application/json',
        },
        'metrics': {'request_bytes': 0, 'response_bytes': 13},
      },
    ]);
  });

  test('records the request body size and an error status', () async {
    final client = CrashlyticsHttpClient(
      MockClient((request) async => http.Response('', 404)),
    );

    await client.post(Uri.parse('https://a.com/items'), body: 'héllo');

    expect(attributes()['status'], '404');
    expect(attributes(), isNot(contains('content_type')));
    expect(metrics(), {'request_bytes': 6, 'response_bytes': 0});
  });

  test('leaves out the request size when it is not known', () async {
    final client = CrashlyticsHttpClient(
      MockClient.streaming((request, body) async {
        await body.drain<void>();
        return http.StreamedResponse(Stream.value([1, 2]), 200);
      }),
    );
    final request = http.StreamedRequest('PUT', Uri.parse('https://a.com/f'));
    unawaited(request.sink.close());

    await http.Response.fromStream(await client.send(request));

    expect(metrics(), {'response_bytes': 2});
  });

  for (final (description, throwSync) in [
    ('a failed request', false),
    ('a request whose client throws at once', true),
  ]) {
    test('records $description with status "0" and rethrows', () async {
      final error = http.ClientException('connection refused');
      final client = CrashlyticsHttpClient(
        FakeClient((request) {
          advance(30);
          if (throwSync) throw error;
          return Future.error(error);
        }),
      );

      await expectLater(
        client.get(Uri.parse('https://a.com/items/7')),
        throwsA(same(error)),
      );
      expect(traces.single['duration_ms'], 30.0);
      expect(attributes(), {
        'method': 'GET',
        'status': '0',
        'host': 'a.com',
        'path': '/items/*',
        'error': 'ClientException',
      });
      expect(metrics(), {'request_bytes': 0});
    });
  }

  test('never records the ingest call', () async {
    final inner = http.StreamedResponse(const Stream.empty(), 200);
    final client = CrashlyticsHttpClient(FakeClient((_) async => inner));

    final response = await client.post(
      Uri.parse('https://xyz.supabase.co/rest/v1/rpc/crashlytics_ingest'),
      body: '{}',
    );
    final failing = CrashlyticsHttpClient(
      FakeClient((_) => Future.error(http.ClientException('offline'))),
    );
    await expectLater(
      failing.post(
        Uri.parse('http://localhost:54321/rest/v1/rpc/crashlytics_ingest'),
      ),
      throwsA(isA<http.ClientException>()),
    );

    expect(response.statusCode, 200);
    expect(traces, isEmpty);
  });

  test('without a recorder, forwards the response untouched', () async {
    httpTraceRecorder = null;
    final inner = http.StreamedResponse(const Stream.empty(), 200);
    final client = CrashlyticsHttpClient(FakeClient((_) async => inner));

    final response = await client.send(
      http.Request('GET', Uri.parse('https://a.com/x')),
    );

    expect(response, same(inner));
    expect(traces, isEmpty);
  });

  test('a body that fails is recorded with the bytes read', () async {
    final body = StreamController<List<int>>();
    final client = CrashlyticsHttpClient(
      FakeClient((_) async => http.StreamedResponse(body.stream, 200)),
    );
    final response = await client.send(
      http.Request('GET', Uri.parse('https://a.com/x')),
    );
    final received = <Object>[];
    response.stream.listen(received.add, onError: received.add);

    body.add([1, 2, 3]);
    await pumpEventQueue();
    advance(50);
    body.addError(http.ClientException('reset'));
    await pumpEventQueue();

    expect(received, [
      [1, 2, 3],
      isA<http.ClientException>(),
    ]);
    expect(traces.single['duration_ms'], 50.0);
    expect(attributes()['status'], '200');
    expect(metrics()['response_bytes'], 3);
    await body.close();
    expect(traces, hasLength(1));
  });

  test('a body cancelled by its reader is recorded at once', () async {
    var cancelled = false;
    final body = StreamController<List<int>>(onCancel: () => cancelled = true);
    final client = CrashlyticsHttpClient(
      FakeClient((_) async => http.StreamedResponse(body.stream, 200)),
    );
    final response = await client.send(
      http.Request('GET', Uri.parse('https://a.com/x')),
    );
    final subscription = response.stream.listen(null);

    body.add([1, 2]);
    await pumpEventQueue();
    subscription.pause();
    expect(body.isPaused, isTrue);
    subscription.resume();
    expect(body.isPaused, isFalse);
    advance(20);
    await subscription.cancel();

    expect(cancelled, isTrue);
    expect(traces.single['duration_ms'], 20.0);
    expect(metrics()['response_bytes'], 2);
  });

  test('keeps the URL the inner client reports after redirects', () async {
    final redirected = Uri.parse('https://b.com/final');
    final client = CrashlyticsHttpClient(
      FakeClient(
        (_) async => ResponseWithUrl(
          Stream.value(utf8.encode('ok')),
          200,
          url: redirected,
        ),
      ),
    );

    final response = await client.send(
      http.Request('GET', Uri.parse('https://a.com/start')),
    );

    expect((response as http.BaseResponseWithUrl).url, redirected);
    expect(await response.stream.bytesToString(), 'ok');
    expect(metrics()['response_bytes'], 2);
  });

  test('close closes the inner client', () {
    final inner = FakeClient((_) async => throw UnimplementedError());

    CrashlyticsHttpClient(inner).close();

    expect(inner.closed, isTrue);
  });
}
