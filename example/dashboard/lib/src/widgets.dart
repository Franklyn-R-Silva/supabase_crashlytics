import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'backend.dart';

/// Calls `crashlytics_dash_<name>` with [params], again whenever they change,
/// and builds [builder] with its answer: a spinner while it loads, the error
/// and a retry button when it fails.
class DashData extends StatefulWidget {
  /// Reads [name] from [backend].
  const DashData({
    super.key,
    required this.backend,
    required this.name,
    required this.params,
    required this.builder,
  });

  /// Where to read.
  final Backend backend;

  /// The function, without `crashlytics_dash_`.
  final String name;

  /// Its arguments.
  final Map<String, Object?> params;

  /// Builds the page from the answer; `reload` reads it again.
  final Widget Function(
    BuildContext context,
    Map<String, dynamic> data,
    VoidCallback reload,
  )
  builder;

  @override
  State<DashData> createState() => _DashDataState();
}

class _DashDataState extends State<DashData> {
  late Future<Map<String, dynamic>> _future = _read();

  Future<Map<String, dynamic>> _read() =>
      widget.backend.dash(widget.name, widget.params);

  void _reload() => setState(() {
    _future = _read();
  });

  @override
  void didUpdateWidget(DashData old) {
    super.didUpdateWidget(old);
    if (old.name != widget.name || !mapEquals(old.params, widget.params)) {
      _future = _read();
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _future,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const Loading();
      }
      if (snapshot.hasError) {
        return ErrorState(
          message: describeError(snapshot.error!),
          onRetry: switch (snapshot.error) {
            // What it asks for does not exist: no retry brings it back.
            PostgrestException(code: 'P0002') => null,
            _ => _reload,
          },
        );
      }
      return widget.builder(context, snapshot.data!, _reload);
    },
  );
}

/// A spinner.
class Loading extends StatelessWidget {
  /// A spinner.
  const Loading({super.key});

  @override
  Widget build(BuildContext context) => const Center(
    child: Padding(
      padding: EdgeInsets.all(32),
      child: CircularProgressIndicator(),
    ),
  );
}

/// What failed, and a button to try again when that can help.
class ErrorState extends StatelessWidget {
  /// Shows [message]; [onRetry] runs on the button, null for none.
  const ErrorState({super.key, required this.message, required this.onRetry});

  /// What failed.
  final String message;

  /// Tries again.
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.error_outline, color: Theme.of(context).colorScheme.error),
          const SizedBox(height: 8),
          SelectableText(message, textAlign: TextAlign.center),
          if (onRetry != null) ...[
            const SizedBox(height: 16),
            FilledButton.tonal(onPressed: onRetry, child: const Text('Retry')),
          ],
        ],
      ),
    ),
  );
}

/// Why a list is empty.
class EmptyState extends StatelessWidget {
  /// Shows [message].
  const EmptyState(this.message, {super.key});

  /// Why there is nothing.
  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(24),
    child: Center(
      child: Text(
        message,
        textAlign: TextAlign.center,
        style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
    ),
  );
}

/// A titled card.
class Section extends StatelessWidget {
  /// [child] under [title].
  const Section({super.key, required this.title, required this.child});

  /// The card's title.
  final String title;

  /// Its content.
  final Widget child;

  @override
  Widget build(BuildContext context) => Card(
    margin: const EdgeInsets.only(bottom: 16),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          child,
        ],
      ),
    ),
  );
}

/// One number with its name.
class StatTile extends StatelessWidget {
  /// [value] named [label], with an optional [caption] under it.
  const StatTile(this.label, this.value, {super.key, this.caption});

  /// What the number is.
  final String label;

  /// The number, formatted.
  final String value;

  /// What it is out of, or similar.
  final String? caption;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return SizedBox(
      width: 180,
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: text.labelMedium),
              const SizedBox(height: 4),
              Text(value, style: text.headlineSmall),
              if (caption != null) Text(caption!, style: text.bodySmall),
            ],
          ),
        ),
      ),
    );
  }
}

/// A row of [StatTile]s that wraps.
class Stats extends StatelessWidget {
  /// Lays out [tiles].
  const Stats(this.tiles, {super.key});

  /// The tiles.
  final List<StatTile> tiles;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Wrap(spacing: 8, runSpacing: 8, children: tiles),
  );
}

/// Previous and next buttons for a list of [total] rows shown [limit] at a
/// time from [offset]; nothing when it all fits. A page past the end goes
/// back to the last page that has rows, so lists show it even when the page
/// came back empty, and say they are empty only on the first page.
class Pager extends StatelessWidget {
  /// Pages through [total] rows.
  const Pager({
    super.key,
    required this.offset,
    required this.limit,
    required this.total,
    required this.onChanged,
  });

  /// The first row shown, 0-based.
  final int offset;

  /// Rows per page.
  final int limit;

  /// Rows in all.
  final int total;

  /// Shows the page that starts at the given offset.
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    if (offset > 0 && offset >= total) {
      // Rows left the list while a later page was open (an issue closed
      // under the Open filter, a prune).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) onChanged(math.max(0, total - 1) ~/ limit * limit);
      });
      return const Loading();
    }
    if (offset == 0 && total <= limit) return const SizedBox.shrink();
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        Text('${offset + 1}–${math.min(offset + limit, total)} of $total'),
        IconButton(
          tooltip: 'Previous page',
          onPressed: offset > 0
              ? () => onChanged(math.max(0, offset - limit))
              : null,
          icon: const Icon(Icons.chevron_left),
        ),
        IconButton(
          tooltip: 'Next page',
          onPressed: offset + limit < total
              ? () => onChanged(offset + limit)
              : null,
          icon: const Icon(Icons.chevron_right),
        ),
      ],
    );
  }
}

/// Value and count rows, as the functions return their top values:
/// `[{"value": ..., "<countKey>": n}]`.
class Breakdown extends StatelessWidget {
  /// Lists [rows], counting [countKey].
  const Breakdown(this.rows, {super.key, required this.countKey});

  /// The rows.
  final List<dynamic> rows;

  /// The key of the count in each row.
  final String countKey;

  @override
  Widget build(BuildContext context) {
    if (rows.isEmpty) return const Text('—');
    return Table(
      columnWidths: const {1: IntrinsicColumnWidth()},
      children: [
        for (final row in rows.cast<Map<String, dynamic>>())
          TableRow(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(
                  row['value'] == null ? '(none)' : '${row['value']}',
                ),
              ),
              Text('${row[countKey]}', textAlign: TextAlign.end),
            ],
          ),
      ],
    );
  }
}

/// A chart of one value per day, from the `daily` arrays of the functions:
/// lines (one per series) or bars (the first series). A missing value is a
/// gap.
class DailyChart extends StatelessWidget {
  /// Charts [series] over [days].
  const DailyChart({
    super.key,
    required this.days,
    required this.series,
    this.bars = false,
  });

  /// The days, `YYYY-MM-DD`.
  final List<String> days;

  /// Values per day, by name.
  final Map<String, List<num?>> series;

  /// Bars instead of lines.
  final bool bars;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final colors = [scheme.primary, scheme.tertiary, scheme.error];
    final names = series.keys.toList();
    final step = math.max(1, (days.length / 6).ceil()).toDouble();
    // What the chart plots: bars draw a missing value as 0, lines skip it.
    final plotted = bars
        ? [for (final v in series[names.first]!) v ?? 0]
        : [for (final values in series.values) ...values.nonNulls];
    final flat = plotted.every((v) => v == plotted.firstOrNull);
    final titles = FlTitlesData(
      topTitles: const AxisTitles(),
      rightTitles: const AxisTitles(),
      leftTitles: AxisTitles(
        // The data's own min and max (3.34K, 99.91) are labeled on top of
        // the nearest round tick, and wrap: round ticks only. A flat chart
        // has no round tick between them, so it labels them instead.
        sideTitles: SideTitles(
          showTitles: true,
          reservedSize: 44,
          minIncluded: flat,
          maxIncluded: flat,
        ),
      ),
      bottomTitles: AxisTitles(
        sideTitles: SideTitles(
          showTitles: true,
          interval: step,
          getTitlesWidget: (value, meta) {
            final i = value.round();
            if (i != value || i < 0 || i >= days.length) {
              return const SizedBox.shrink();
            }
            return SideTitleWidget(
              meta: meta,
              child: Text(
                days[i].substring(5),
                style: const TextStyle(fontSize: 11),
              ),
            );
          },
        ),
      ),
    );
    final chart = bars
        ? BarChart(
            BarChartData(
              titlesData: titles,
              barGroups: [
                for (var i = 0; i < days.length; i++)
                  BarChartGroupData(
                    x: i,
                    barRods: [
                      BarChartRodData(
                        toY: (series[names.first]![i] ?? 0).toDouble(),
                        color: colors.first,
                        width: days.length > 45 ? 3 : 10,
                      ),
                    ],
                  ),
              ],
            ),
          )
        : LineChart(
            LineChartData(
              titlesData: titles,
              minX: 0,
              maxX: math.max(1, days.length - 1).toDouble(),
              lineBarsData: [
                for (final (n, name) in names.indexed)
                  LineChartBarData(
                    color: colors[n % colors.length],
                    dotData: FlDotData(show: days.length <= 31),
                    spots: [
                      for (final (i, v) in series[name]!.indexed)
                        v == null
                            ? FlSpot.nullSpot
                            : FlSpot(i.toDouble(), v.toDouble()),
                    ],
                  ),
              ],
            ),
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (names.length > 1)
          Wrap(
            spacing: 16,
            children: [
              for (final (n, name) in names.indexed)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.circle,
                      size: 10,
                      color: colors[n % colors.length],
                    ),
                    const SizedBox(width: 4),
                    Text(name),
                  ],
                ),
            ],
          ),
        Semantics(
          label: [
            for (final name in names)
              '$name from ${days.firstOrNull} to ${days.lastOrNull}: '
                  '${series[name]!.map((v) => v ?? 'none').join(', ')}',
          ].join('. '),
          child: ExcludeSemantics(
            child: SizedBox(
              height: 200,
              child: Padding(
                padding: const EdgeInsets.only(top: 12, right: 12),
                child: chart,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// [rate] (0 to 1) as a percentage, `—` when there is none.
String percent(Object? rate) =>
    rate == null ? '—' : '${((rate as num) * 100).toStringAsFixed(2)}%';

/// [ms] milliseconds, in ms or s; `—` when there is none.
String millis(Object? ms) {
  if (ms == null) return '—';
  final v = (ms as num).toDouble();
  return v < 1000
      ? '${v.toStringAsFixed(v.truncateToDouble() == v ? 0 : 1)} ms'
      : '${(v / 1000).toStringAsFixed(2)} s';
}

/// [ms] milliseconds of use, as `45s`, `2m 05s` or `1h 04m`; `—` when there
/// is none, as when no app version in the range sends it.
String timeSpent(Object? ms) {
  if (ms == null || ms == 0) return '—';
  final s = ((ms as num) / 1000).round();
  String two(int n) => n.toString().padLeft(2, '0');
  if (s < 60) return '${s}s';
  if (s < 3600) return '${s ~/ 60}m ${two(s % 60)}s';
  return '${s ~/ 3600}h ${two(s % 3600 ~/ 60)}m';
}

/// A number as the database sent it, without a trailing `.0`; `—` for none.
/// A sum can be larger than an int holds (and on the web every number is a
/// double), so whole doubles are printed as they are, never converted.
String number(Object? v) => switch (v) {
  null => '—',
  double d when d == d.roundToDouble() && d.abs() < 1e21 => d.toStringAsFixed(
    0,
  ),
  _ => '$v',
};

/// An ISO 8601 time from the database, in UTC like the days of the charts.
String formatTime(Object? iso) {
  if (iso == null) return '—';
  final t = DateTime.tryParse(iso as String)?.toUtc();
  if (t == null) return iso;
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)} UTC';
}

/// The `day` of each entry of a `daily` array.
List<String> daysOf(List<dynamic> daily) => [
  for (final d in daily.cast<Map<String, dynamic>>()) d['day'] as String,
];

/// [key] of each entry of a `daily` array.
List<num?> valuesOf(List<dynamic> daily, String key) => [
  for (final d in daily.cast<Map<String, dynamic>>()) d[key] as num?,
];
