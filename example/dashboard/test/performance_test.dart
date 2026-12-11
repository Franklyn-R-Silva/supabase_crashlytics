import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/performance.dart';

import 'fake_backend.dart';
import 'support.dart';

void main() {
  late FakeBackend backend;

  setUp(() => backend = FakeBackend(userId: 'u-1'));

  testWidgets('traces with percentiles, http errors and screen frames', (
    tester,
  ) async {
    await pumpPage(tester, PerformancePage(backend: backend, filter: march));

    expect(backend.last('performance'), {
      ...march.params,
      'p_kind': null,
      'p_limit': 50,
      'p_offset': 0,
    });
    expect(
      find.text('p50 300 ms · p90 460 ms · p95 480 ms · 2 errors'),
      findsOneWidget,
    );
    expect(
      find.text(
        'p50 2.00 s · p90 2.80 s · p95 2.90 s · 5.00% slow frames · 1 frozen',
      ),
      findsOneWidget,
    );
    expect(find.text('cold_start'), findsOneWidget);

    await tester.tap(find.text('HTTP'));
    await tester.pumpAndSettle();
    expect(backend.last('performance')['p_kind'], 'http');
  });

  testWidgets('a page of traces emptied meanwhile goes back to the last '
      'page with traces', (tester) async {
    await expectBackFromAnEmptyPage(
      tester,
      backend,
      PerformancePage(backend: backend, filter: march),
      name: 'performance',
      rows: 'traces',
      firstRow: 'cold_start',
      empty: 'No traces in this range.',
    );
  });

  testWidgets('nothing in the range', (tester) async {
    backend.answers['performance'] = {'total': 0, 'traces': <Object>[]};
    await pumpPage(tester, PerformancePage(backend: backend, filter: march));
    expect(find.text('No traces in this range.'), findsOneWidget);
  });

  testWidgets('a trace: per day, per version, attributes and metrics', (
    tester,
  ) async {
    await pumpPage(tester, PerformancePage(backend: backend, filter: march));
    await tester.tap(find.text('GET api.example.com/items/*'));
    await tester.pumpAndSettle();

    expect(backend.last('trace'), {
      'p_kind': 'http',
      'p_name': 'GET api.example.com/items/*',
      ...march.params,
    });
    expect(find.text('300 ms'), findsOneWidget);
    expect(find.text('480 ms'), findsOneWidget);
    expect(find.text('250 ms / 440 ms / 470 ms'), findsOneWidget);
    expect(find.text('status · on 5'), findsOneWidget);
    expect(find.text('404'), findsOneWidget);
    expect(find.text('response_bytes'), findsOneWidget);
    expect(find.text('sum 11000 · 2500 / 4400 / 4700'), findsOneWidget);
    // A sum past what an int holds: printed, not converted.
    expect(
      find.text('sum 123456789012345683968 · 0.5 / 1 / 1'),
      findsOneWidget,
    );
  });
}
