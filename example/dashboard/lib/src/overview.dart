// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'backend.dart';
import 'filter.dart';
import 'widgets.dart';

/// Crash-free users and sessions, active users, engagement time, crashes,
/// issues and key events (`crashlytics_dash_overview`).
class OverviewPage extends StatelessWidget {
  /// The overview of [backend] for [filter].
  const OverviewPage({super.key, required this.backend, required this.filter});

  /// The project.
  final Backend backend;

  /// The range and filters.
  final DashFilter filter;

  @override
  Widget build(BuildContext context) => DashData(
    backend: backend,
    name: 'overview',
    params: filter.params,
    builder: (context, d, _) {
      final users = d['crash_free_users'] as Map<String, dynamic>;
      final sessions = d['crash_free_sessions'] as Map<String, dynamic>;
      final daily = d['daily'] as List<dynamic>;
      final days = daysOf(daily);
      // Null from a project that has not run the script again.
      final keyEvents = ((d['key_events'] as List<dynamic>?) ?? const [])
          .cast<Map<String, dynamic>>();
      // Per day, in percent; none on a day without any.
      List<num?> crashFree(String part, String total) => [
        for (final day in daily.cast<Map<String, dynamic>>())
          day[total] == 0
              ? null
              : 100 * (day[part] as num) / (day[total] as num),
      ];
      const engagementCaption = 'average; 0 for older apps';
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (sessions['total'] == 0 && d['crashes'] == 0 && d['mau'] == 0)
            const EmptyState(
              'Nothing was recorded in this range. Apps send what they '
              'collect after SupabaseCrashlytics.initialize.',
            ),
          Stats([
            StatTile(
              'Crash-free users',
              percent(users['rate']),
              caption: '${users['crash_free']} of ${users['total']}',
            ),
            StatTile(
              'Crash-free sessions',
              percent(sessions['rate']),
              caption: '${sessions['crash_free']} of ${sessions['total']}',
            ),
            StatTile('Active users, last day', '${d['dau']}'),
            StatTile('Active users, 7 days', '${d['wau']}'),
            StatTile('Active users, 30 days', '${d['mau']}'),
            // Missing on a project that has not run the script again.
            if (d['engagement_ms']
                case final Map<String, dynamic> engagement) ...[
              StatTile(
                'Engagement per session',
                timeSpent(engagement['per_session']),
                caption: engagementCaption,
              ),
              StatTile(
                'Engagement per user',
                timeSpent(engagement['per_user']),
                caption: engagementCaption,
              ),
            ],
            StatTile(
              'Crashes',
              '${d['crashes']}',
              caption: '${d['fatal_crashes']} fatal',
            ),
            StatTile('New issues', '${d['new_issues']}'),
            StatTile('Regressed issues', '${d['regressed_issues']}'),
          ]),
          if (keyEvents.isNotEmpty)
            Section(
              title: 'Key events, by share of the active users',
              child: Stats([
                for (final k in keyEvents)
                  StatTile(
                    k['name'] as String,
                    percent(k['rate']),
                    caption: '${k['events']} events · ${k['users']} users',
                  ),
              ]),
            ),
          Section(
            title: 'Active users per day',
            child: DailyChart(
              days: days,
              series: {'Active users': valuesOf(daily, 'active_users')},
            ),
          ),
          Section(
            title: 'Crash-free per day (%)',
            child: DailyChart(
              days: days,
              series: {
                'Users': crashFree('crash_free_users', 'users'),
                'Sessions': crashFree('crash_free_sessions', 'sessions'),
              },
            ),
          ),
          Section(
            title: 'Crashes per day',
            child: DailyChart(
              days: days,
              series: {'Crashes': valuesOf(daily, 'crashes')},
              bars: true,
            ),
          ),
          // Missing on a project that has not run the script again.
          if (d['countries'] case final List<dynamic> countries)
            Section(
              title: 'Countries',
              child: _Countries(countries.cast<Map<String, dynamic>>()),
            ),
        ],
      );
    },
  );
}

class _Countries extends StatelessWidget {
  const _Countries(this.rows);

  final List<Map<String, dynamic>> rows;

  @override
  Widget build(BuildContext context) {
    if (rows.isEmpty) return const Text('—');
    TableRow row(List<String> cells, [TextStyle? style]) => TableRow(
      children: [
        for (final (i, cell) in cells.indexed)
          Padding(
            padding: EdgeInsets.fromLTRB(i == 0 ? 0 : 24, 2, 0, 2),
            child: Text(
              cell,
              style: style,
              textAlign: i == 0 ? null : TextAlign.end,
            ),
          ),
      ],
    );
    // Scrolls where large text does not fit, so no number breaks in two.
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Table(
        defaultColumnWidth: const IntrinsicColumnWidth(),
        children: [
          row([
            'Country',
            'Users',
            'Sessions',
            'Crash-free users',
          ], Theme.of(context).textTheme.labelMedium),
          for (final r in rows)
            row([
              '${r['country'] ?? '(none)'}',
              '${r['users']}',
              '${r['sessions']}',
              percent((r['crash_free_users'] as num) / (r['users'] as num)),
            ]),
        ],
      ),
    );
  }
}
