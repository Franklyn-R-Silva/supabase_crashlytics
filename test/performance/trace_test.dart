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
    recorder = TraceRecorder(now: () => clock, sink: traces.add);
    debugPrint = (message, {wrapWidth}) => prints.add(message!);
    addTearDown(() => debugPrint = debugPrintThrottled);
  });

  group('Trace', () {
    test('records kind, name, start, duration, attributes and metrics', () {
      final trace = recorder.newTrace('load_cart')
        ..putAttribute('source', 'cache')
        ..start();
      clock = clock.add(const Duration(milliseconds: 182, microseconds: 400));
      trace
        ..incrementMetric('items', 2)
        ..incrementMetric('items', 3)
        ..setMetric('ratio', 0.5)
        ..stop();

      expect(traces, [
        {
          'kind': 'custom',
          'name': 'load_cart',
          'at': '2026-12-11T12:00:00.000Z',
          'duration_ms': 182.4,
          'attributes': {'source': 'cache'},
          'metrics': {'items': 5, 'ratio': 0.5},
        },
      ]);
      expect(prints, isEmpty);
    });

    test('at keeps the offset of a local time', () {
      clock = DateTime(2026, 12, 11, 9);
      recorder.newTrace('t')
        ..start()
        ..stop();

      expect(
        traces.single['at'],
        matches(RegExp(r'^2026-12-11T09:00:00\.000([+-]\d\d:\d\d|Z)$')),
      );
    });

    test('a clock that goes back gives a duration of 0', () {
      final trace = recorder.newTrace('t')..start();
      clock = clock.subtract(const Duration(seconds: 1));
      trace.stop();

      expect(traces.single['duration_ms'], 0);
    });

    test('lifecycle mistakes are ignored with a debug print, never thrown', () {
      final trace = recorder.newTrace('t');
      trace.stop(); // before start
      trace.start();
      trace.start(); // twice
      trace.stop();
      trace.stop(); // twice
      trace.start(); // after stop
      trace.putAttribute('a', 'b'); // after stop
      trace.setMetric('m', 1); // after stop
      trace.incrementMetric('m', 1); // after stop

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
    });

    test('a 17th attribute is ignored; replacing one is not', () {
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
        ..putAttribute('a17', 'v')
        ..start()
        ..stop();
      expect(traces.single['attributes'], hasLength(16));
      expect(trace.getAttribute('a2'), isNull);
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
        ..incrementMetric('m1', 10);

      expect(trace.getMetric('m33'), 0);
      expect(trace.getMetric('m34'), 0);
      expect(trace.getMetric('m1'), 11);
      expect(prints, [
        'supabase_crashlytics: setMetric of trace "t" ignored: it has 32 metrics.',
        'supabase_crashlytics: incrementMetric of trace "t" ignored: it has 32 metrics.',
      ]);
    });

    test('metric values a double does not hold are ignored', () {
      final trace = recorder.newTrace('t')
        ..setMetric('zero', 0)
        ..setMetric('negative', -1.5)
        ..setMetric('big', 1e308)
        ..setMetric('small', 1e-307)
        ..setMetric('int', 9007199254740993)
        ..setMetric('nan', double.nan)
        ..setMetric('infinity', double.infinity)
        ..setMetric('too_big', 1.5e308)
        ..setMetric('subnormal', 1e-310)
        ..setMetric('sum', 1e308)
        ..incrementMetric('sum', 1e308);

      expect(trace.getMetric('zero'), 0);
      expect(trace.getMetric('negative'), -1.5);
      expect(trace.getMetric('big'), 1e308);
      expect(trace.getMetric('small'), 1e-307);
      expect(trace.getMetric('int'), 9007199254740993);
      expect(trace.getMetric('sum'), 1e308);
      expect(prints, [
        'supabase_crashlytics: setMetric of trace "t" ignored: "nan" = NaN is no double.',
        'supabase_crashlytics: setMetric of trace "t" ignored: "infinity" = Infinity is no double.',
        'supabase_crashlytics: setMetric of trace "t" ignored: "too_big" = 1.5e+308 is no double.',
        'supabase_crashlytics: setMetric of trace "t" ignored: "subnormal" = 1e-310 is no double.',
        'supabase_crashlytics: incrementMetric of trace "t" ignored: "sum" = Infinity is no double.',
      ]);
    });

    test('getMetric of an unset metric is 0', () {
      expect(recorder.newTrace('t').getMetric('nothing'), 0);
    });

    test('a name of more than 100 characters is cut', () {
      final trace = recorder.newTrace('😀' * 101)
        ..start()
        ..stop();

      expect(trace.name, '😀' * 100);
      expect(traces.single['name'], '😀' * 100);
    });
  });

  group('HttpMetric', () {
    test('records the request as an http trace', () {
      final metric =
          recorder.newHttpMetric(
              Uri.parse('https://api.example.com/items/42?page=2'),
              'get',
            )
            ..start()
            ..httpResponseCode = 200
            ..requestPayloadSize = 0
            ..responsePayloadSize = 5120
            ..responseContentType = 'application/json';
      clock = clock.add(const Duration(milliseconds: 182));
      metric.stop();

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

    test('with nothing set: status "0" and no sizes', () {
      recorder.newHttpMetric(Uri.parse('https://a.com/x'), 'POST')
        ..start()
        ..stop();

      expect(traces.single['attributes'], {
        'method': 'POST',
        'status': '0',
        'host': 'a.com',
        'path': '/x',
      });
      expect(traces.single['metrics'], isEmpty);
    });

    test('a failure records status "0" and the error type', () {
      final metric = recorder.newHttpMetric(Uri.parse('https://a.com/x'), 'GET')
        ..start()
        ..httpResponseCode = 200;
      httpMetricFailed(metric, const FormatException('bad'));
      metric.stop();

      expect(traces.single['attributes'], containsPair('status', '0'));
      expect(
        traces.single['attributes'],
        containsPair('error', 'FormatException'),
      );
    });

    test('a long content type is cut to 100 characters', () {
      recorder.newHttpMetric(Uri.parse('https://a.com/x'), 'GET')
        ..start()
        ..responseContentType = 'multipart/mixed; boundary=${'b' * 200}'
        ..stop();

      expect(
        (traces.single['attributes']! as Map)['content_type'],
        hasLength(100),
      );
    });

    test('lifecycle mistakes are ignored with a debug print', () {
      recorder.newHttpMetric(Uri.parse('https://a.com/x'), 'GET')
        ..stop()
        ..start()
        ..start()
        ..stop()
        ..stop();

      expect(traces, hasLength(1));
      expect(prints, [
        'supabase_crashlytics: stop of trace "GET a.com/x" ignored: not started.',
        'supabase_crashlytics: start of trace "GET a.com/x" ignored: started already.',
        'supabase_crashlytics: stop of trace "GET a.com/x" ignored: stopped already.',
      ]);
    });
  });
}
