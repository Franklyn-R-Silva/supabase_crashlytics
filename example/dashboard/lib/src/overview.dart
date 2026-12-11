// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'backend.dart';
import 'filter.dart';
import 'widgets.dart';

/// Crash-free users and sessions, active users, crashes and issues
/// (`crashlytics_dash_overview`).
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
      // Per day, in percent; none on a day without any.
      List<num?> crashFree(String part, String total) => [
        for (final day in daily.cast<Map<String, dynamic>>())
          day[total] == 0
              ? null
              : 100 * (day[part] as num) / (day[total] as num),
      ];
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
            StatTile(
              'Crashes',
              '${d['crashes']}',
              caption: '${d['fatal_crashes']} fatal',
            ),
            StatTile('New issues', '${d['new_issues']}'),
            StatTile('Regressed issues', '${d['regressed_issues']}'),
          ]),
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
        ],
      );
    },
  );
}
