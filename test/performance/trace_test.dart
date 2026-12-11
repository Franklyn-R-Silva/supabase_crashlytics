import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/performance/trace.dart';

void main() {
  late List<Map<String, Object?>> traces;
  late List<String> prints;
  late DateTime clock;
  late TraceRecorder recorder;

  setUp(() {
    traces = [];
    prints = [];
    clock = DateTime.utc(2026, 12, 11, 12);
    recorder = TraceRecorder(
      now: () => clock,
      sink: (trace) async => traces.add(trace),
    );
    debugPrint = (message, {wrapWidth}) => prints.add(message!);
    addTearDown(() => debugPrint = debugPrintThrottled);
  });

  group('Trace', () {
    test(
      'records kind, name, start, duration, attributes and metrics',
      () async {
        final trace = recorder.newTrace('load_cart')
          ..putAttribute('source', 'cache');
        await trace.start();
        clock = clock.add(const Duration(milliseconds: 182, microseconds: 400));
        trace
          ..incrementMetric('items', 2)
          ..incrementMetric('items', 3)
          ..setMetric('pages', 1);
        await trace.stop();

        expect(traces, [
          {
            'kind': 'custom',
            'name': 'load_cart',
            'at': '2026-12-11T12:00:00.000Z',
            'duration_ms': 182.4,
            'attributes': {'source': 'cache'},
            'metrics': {'items': 5, 'pages': 1},
          },
        ]);
        expect(prints, isEmpty);
      },
    );

    test('a clock that goes back gives a duration of 0', () async {
      final trace = recorder.newTrace('t');
      await trace.start();
      clock = clock.subtract(const Duration(seconds: 1));
      await trace.stop();

      expect(traces.single['duration_ms'], 0);
    });

    test(
      'lifecycle mistakes are ignored with a debug print, never thrown',
      () async {
        final trace = recorder.newTrace('t');
        await trace.stop(); // before start
        await trace.start();
        await trace.start(); // twice
        await trace.stop();
        await trace.stop(); // twice
        await trace.start(); // after stop
        trace
          ..putAttribute('a', 'b') // after stop
          ..setMetric('m', 1) // after stop
          ..incrementMetric('m', 1); // after stop

        expect(traces, hasLength(1));
        expect(traces.single['attributes'], isEmpty);
        expect(traces.single['metrics'], isEmpty);
        expect(prints, [
          'supabase_crashlytics: stop of trace "t" ignored: not started.',
          'supabase_crashlytics: start of trace "t" ignored: started already.',
          'supabase_crashlytics: stop of trace "t" ignored: stopped already.',
          'supabase_crashlytics: start of trace "t" ignored: stopped.',
          'supabase_crashlytics: putAttribute of trace "t" ignored: stopped.',
          'supabase_crashlytics: setMetric of trace "t" ignored: stopped.',
          'supabase_crashlytics: incrementMetric of trace "t" ignored: stopped.',
        ]);
      },
    );

    test('a 17th attribute is ignored; replacing one is not', () async {
      final trace = recorder.newTrace('t');
      for (var i = 1; i <= 16; i++) {
        trace.putAttribute('a$i', 'v');
      }
      trace
        ..putAttribute('a17', 'v')
        ..putAttribute('a1', 'w');

      expect(trace.getAttribute('a17'), isNull);
      expect(trace.getAttribute('a1'), 'w');
      expect(prints, [
        'supabase_crashlytics: putAttribute of trace "t" ignored: it has 16 attributes.',
      ]);

      // Removing one makes room again.
      trace
        ..removeAttribute('a2')
        ..putAttribute('a17', 'v');
      await trace.start();
      await trace.stop();
      expect(traces.single['attributes'], hasLength(16));
      expect(trace.getAttribute('a2'), isNull);
    });

    test('getAttributes is a copy of every attribute', () {
      final trace = recorder.newTrace('t')
        ..putAttribute('a', '1')
        ..putAttribute('b', '2');

      final attributes = trace.getAttributes()..remove('a');

      expect(attributes, {'b': '2'});
      expect(trace.getAttributes(), {'a': '1', 'b': '2'});
    });

    test('attribute values of more than 100 characters are ignored', () {
      final trace = recorder.newTrace('t')
        ..putAttribute('ok', 'v' * 100)
        // 100 code points, 200 UTF-16 units: the database counts 100.
        ..putAttribute('emoji', '😀' * 100)
        ..putAttribute('long', 'v' * 101);

      expect(trace.getAttribute('ok'), 'v' * 100);
      expect(trace.getAttribute('emoji'), '😀' * 100);
      expect(trace.getAttribute('long'), isNull);
      expect(prints, [
        'supabase_crashlytics: putAttribute of trace "t" ignored: "long" is over 100 chars.',
      ]);
    });

    test('any attribute and metric key is taken, as the database does', () {
      final trace = recorder.newTrace('t')
        ..putAttribute('', 'empty')
        ..putAttribute('with space/and.dots', 'v')
        ..setMetric('', 1);

      expect(trace.getAttribute(''), 'empty');
      expect(trace.getAttribute('with space/and.dots'), 'v');
      expect(trace.getMetric(''), 1);
    });

    test('a 33rd metric is ignored; changing one is not', () {
      final trace = recorder.newTrace('t');
      for (var i = 1; i <= 32; i++) {
        trace.setMetric('m$i', i);
      }
      trace
        ..setMetric('m33', 1)
        ..incrementMetric('m34', 1)
        ..incrementMetric('m1', 10)
        ..setMetric('m2', -9223372036854775808);

      expect(trace.getMetric('m33'), 0);
      expect(trace.getMetric('m34'), 0);
      expect(trace.getMetric('m1'), 11);
      expect(trace.getMetric('m2'), -9223372036854775808);
      expect(prints, [
        'supabase_crashlytics: setMetric of trace "t" ignored: it has 32 metrics.',
        'supabase_crashlytics: incrementMetric of trace "t" ignored: it has 32 metrics.',
      ]);
    });

    test('getMetric of an unset metric is 0', () {
      expect(recorder.newTrace('t').getMetric('nothing'), 0);
    });

    test('a name of more than 100 characters is cut', () async {
      final trace = recorder.newTrace('😀' * 101);
      await trace.start();
      await trace.stop();

      expect(traces.single['name'], '😀' * 100);
    });
  });

  group('HttpMetric', () {
    test('records the request as an http trace', () async {
      final metric =
          recorder.newHttpMetric(
              Uri.parse('https://api.example.com/items/42?page=2'),
              'get',
            )
            ..httpResponseCode = 200
            ..requestPayloadSize = 0
            ..responsePayloadSize = 5120
            ..responseContentType = 'application/json';
      await metric.start();
      clock = clock.add(const Duration(milliseconds: 182));
      await metric.stop();

      expect(traces, [
        {
          'kind': 'http',
          'name': 'GET api.example.com/items/*',
          'at': '2026-12-11T12:00:00.000Z',
          'duration_ms': 182.0,
          'attributes': {
            'method': 'GET',
            'status': '200',
            'host': 'api.example.com',
            'path': '/items/*',
            'content_type': 'application/json',
          },
          'metrics': {'request_bytes': 0, 'response_bytes': 5120},
        },
      ]);
    });

    test('with nothing set: status "0" and no sizes', () async {
      final metric = recorder.newHttpMetric(
        Uri.parse('https://a.com/x'),
        'POST',
      );
      await metric.start();
      await metric.stop();

      expect(traces.single['attributes'], {
        'method': 'POST',
        'status': '0',
        'host': 'a.com',
        'path': '/x',
      });
      expect(traces.single['metrics'], isEmpty);
    });

    test('a failure records status "0" and the error type', () async {
      final metric = recorder.newHttpMetric(Uri.parse('https://a.com/x'), 'GET')
        ..httpResponseCode = 200;
      await metric.start();
      httpMetricFailed(metric, const FormatException('bad'));
      await metric.stop();

      expect(traces.single['attributes'], containsPair('status', '0'));
      expect(
        traces.single['attributes'],
        containsPair('error', 'FormatException'),
      );
    });

    test('a long content type is cut to 100 characters', () async {
      final metric = recorder.newHttpMetric(Uri.parse('https://a.com/x'), 'GET')
        ..responseContentType = 'multipart/mixed; boundary=${'b' * 200}';
      await metric.start();
      await metric.stop();

      expect(
        (traces.single['attributes']! as Map)['content_type'],
        hasLength(100),
      );
    });

    test('keeps 10 attributes of the app and room for its own', () async {
      final metric = recorder.newHttpMetric(Uri.parse('https://a.com/x'), 'GET')
        ..responseContentType = 'text/plain';
      for (var i = 1; i <= 10; i++) {
        metric.putAttribute('a$i', 'v');
      }
      metric
        ..putAttribute('a11', 'v')
        ..putAttribute('status', 'mine')
        ..removeAttribute('a10')
        ..putAttribute('status', 'mine');
      httpMetricFailed(metric, StateError('x'));

      expect(metric.getAttribute('a11'), isNull);
      expect(metric.getAttribute('status'), 'mine');
      expect(metric.getAttributes(), hasLength(10));
      await metric.start();
      await metric.stop();

      final attributes = traces.single['attributes']! as Map;
      expect(attributes, hasLength(15));
      expect(attributes['status'], '0');
      expect(attributes['error'], 'StateError');
      expect(prints, [
        'supabase_crashlytics: putAttribute of trace "GET a.com/x" ignored: it has 10 attributes.',
        'supabase_crashlytics: putAttribute of trace "GET a.com/x" ignored: it has 10 attributes.',
      ]);
    });

    test('lifecycle mistakes are ignored with a debug print', () async {
      final metric = recorder.newHttpMetric(
        Uri.parse('https://a.com/x'),
        'GET',
      );
      await metric.stop();
      await metric.start();
      await metric.start();
      await metric.stop();
      await metric.stop();

      expect(traces, hasLength(1));
      expect(prints, [
        'supabase_crashlytics: stop of trace "GET a.com/x" ignored: not started.',
        'supabase_crashlytics: start of trace "GET a.com/x" ignored: started already.',
        'supabase_crashlytics: stop of trace "GET a.com/x" ignored: stopped already.',
      ]);
    });
  });
}
