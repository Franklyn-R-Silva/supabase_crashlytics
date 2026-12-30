import 'package:fl_chart/fl_chart.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/widgets.dart';

import 'support.dart';

void main() {
  test('timeSpent, by seconds, minutes and hours', () {
    expect(timeSpent(null), '—');
    expect(timeSpent(0), '—');
    expect(timeSpent(1000), '1s');
    expect(timeSpent(59499), '59s');
    expect(timeSpent(59500), '1m 00s');
    expect(timeSpent(125000), '2m 05s');
    expect(timeSpent(3840000), '1h 04m');
  });

  group('the y axis of a daily chart', () {
    Future<List<String>> labels(
      WidgetTester tester,
      List<num?> values, {
      bool bars = false,
    }) async {
      await pumpPage(
        tester,
        DailyChart(
          days: [for (var i = 0; i < values.length; i++) '2026-03-0${i + 1}'],
          series: {'Values': values},
          bars: bars,
        ),
      );
      return [
        for (final title in tester.widgetList<SideTitleWidget>(
          find.byType(SideTitleWidget),
        ))
          if (title.meta.axisSide == AxisSide.left) title.meta.formattedValue,
      ];
    }

    testWidgets('labels a flat chart with its value', (tester) async {
      expect(await labels(tester, [100, 100, null, 100]), contains('100'));
      expect(await labels(tester, [0, null, 0], bars: true), contains('0'));
    });

    testWidgets('labels a single day with its value', (tester) async {
      expect(await labels(tester, [42]), contains('42'));
    });

    testWidgets('labels only round ticks when the values spread', (
      tester,
    ) async {
      // Not the data's own 800 and 3.34K.
      expect(await labels(tester, [800, 1500, 2300, 3340]), [
        '1K',
        '1.5K',
        '2K',
        '2.5K',
        '3K',
      ]);
    });
  });
}
