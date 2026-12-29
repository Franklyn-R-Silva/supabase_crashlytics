import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'backend.dart';
import 'filter.dart';
import 'widgets.dart';

const _pageSize = 50;

const _kinds = {
  'app_start': ('App start', Icons.rocket_launch_outlined),
  'http': ('HTTP', Icons.public),
  'screen': ('Screens', Icons.phone_android),
  'custom': ('Custom', Icons.timer_outlined),
};

/// Durations per trace: app start, HTTP requests, screens and custom traces
/// (`crashlytics_dash_performance`).
class PerformancePage extends StatefulWidget {
  /// The traces of [backend] for [filter].
  const PerformancePage({
    super.key,
    required this.backend,
    required this.filter,
  });

  /// The project.
  final Backend backend;

  /// The range and filters.
  final DashFilter filter;

  @override
  State<PerformancePage> createState() => _PerformancePageState();
}

class _PerformancePageState extends State<PerformancePage> {
  var _kind = 'all';
  var _offset = 0;

  @override
  void didUpdateWidget(PerformancePage old) {
    super.didUpdateWidget(old);
    if (!mapEquals(old.filter.params, widget.filter.params)) _offset = 0;
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(16),
    children: [
      SegmentedButton(
        segments: [
          const ButtonSegment(value: 'all', label: Text('All')),
          for (final MapEntry(:key, :value) in _kinds.entries)
            ButtonSegment(value: key, label: Text(value.$1)),
        ],
        selected: {_kind},
        onSelectionChanged: (s) => setState(() {
          _kind = s.single;
          _offset = 0;
        }),
      ),
      const SizedBox(height: 8),
      DashData(
        backend: widget.backend,
        name: 'performance',
        params: {
          ...widget.filter.params,
          'p_kind': _kind == 'all' ? null : _kind,
          'p_limit': _pageSize,
          'p_offset': _offset,
        },
        builder: (context, d, _) {
          final traces = (d['traces'] as List<dynamic>)
              .cast<Map<String, dynamic>>();
          if (traces.isEmpty && _offset == 0) {
            return const EmptyState('No traces in this range.');
          }
          return Column(
            children: [
              for (final t in traces)
                Card(
                  child: ListTile(
                    leading: Tooltip(
                      message: _kinds[t['kind']]?.$1 ?? '${t['kind']}',
                      child: Icon(_kinds[t['kind']]?.$2 ?? Icons.timer),
                    ),
                    title: Text(t['name'] as String),
                    subtitle: Text(_summary(t)),
                    trailing: Text('${t['count']}×'),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => TracePage(
                          backend: widget.backend,
                          filter: widget.filter,
                          kind: t['kind'] as String,
                          name: t['name'] as String,
                        ),
                      ),
                    ),
                  ),
                ),
              Pager(
                offset: _offset,
                limit: _pageSize,
                total: d['total'] as int,
                onChanged: (o) => setState(() => _offset = o),
              ),
            ],
          );
        },
      ),
    ],
  );

  static String _summary(Map<String, dynamic> t) {
    final frames = t['frames_total'] as num?;
    return [
      'p50 ${millis(t['p50'])}',
      'p90 ${millis(t['p90'])}',
      'p95 ${millis(t['p95'])}',
      if (t['errors'] != null) '${t['errors']} errors',
      if (frames != null && frames > 0) ...[
        '${percent((t['frames_slow'] as num? ?? 0) / frames)} slow frames',
        '${number(t['frames_frozen'] ?? 0)} frozen',
      ],
    ].join(' · ');
  }
}

/// One trace: percentiles per day and per app version, attributes and
/// metrics (`crashlytics_dash_trace`).
class TracePage extends StatelessWidget {
  /// Trace [kind] [name] of [backend] for [filter].
  const TracePage({
    super.key,
    required this.backend,
    required this.filter,
    required this.kind,
    required this.name,
  });

  /// The project.
  final Backend backend;

  /// The range and filters.
  final DashFilter filter;

  /// `custom`, `http`, `screen` or `app_start`.
  final String kind;

  /// The trace's name.
  final String name;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(name)),
    body: DashData(
      backend: backend,
      name: 'trace',
      params: {'p_kind': kind, 'p_name': name, ...filter.params},
      builder: (context, d, _) {
        final daily = d['daily'] as List<dynamic>;
        final versions = (d['versions'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        final attributes = (d['attributes'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        final metrics = (d['metrics'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        String pcts(Map<String, dynamic> r) =>
            '${millis(r['p50'])} / ${millis(r['p90'])} / ${millis(r['p95'])}';
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Stats([
              StatTile('Count', '${d['count']}'),
              StatTile('p50', millis(d['p50'])),
              StatTile('p90', millis(d['p90'])),
              StatTile('p95', millis(d['p95'])),
            ]),
            Section(
              title: 'Duration per day (ms)',
              child: DailyChart(
                days: daysOf(daily),
                series: {
                  'p50': valuesOf(daily, 'p50'),
                  'p90': valuesOf(daily, 'p90'),
                  'p95': valuesOf(daily, 'p95'),
                },
              ),
            ),
            Section(
              title: 'App versions: count, p50 / p90 / p95',
              child: versions.isEmpty
                  ? const Text('—')
                  : Column(
                      children: [
                        for (final v in versions)
                          ListTile(
                            dense: true,
                            title: Text('${v['value'] ?? '(none)'}'),
                            subtitle: Text(pcts(v)),
                            trailing: Text('${v['count']}×'),
                          ),
                      ],
                    ),
            ),
            Wrap(
              spacing: 16,
              children: [
                for (final a in attributes)
                  SizedBox(
                    width: 280,
                    child: Section(
                      title: '${a['key']} · on ${a['count']}',
                      child: Breakdown(
                        a['values'] as List<dynamic>,
                        countKey: 'count',
                      ),
                    ),
                  ),
              ],
            ),
            Section(
              title: 'Metrics: count, sum, p50 / p90 / p95',
              child: metrics.isEmpty
                  ? const Text('—')
                  : Column(
                      children: [
                        for (final m in metrics)
                          ListTile(
                            dense: true,
                            title: Text(m['key'] as String),
                            subtitle: Text(
                              'sum ${number(m['sum'])} · '
                              '${number(m['p50'])} / ${number(m['p90'])} / '
                              '${number(m['p95'])}',
                            ),
                            trailing: Text('${m['count']}×'),
                          ),
                      ],
                    ),
            ),
          ],
        );
      },
    ),
  );
}
