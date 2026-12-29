import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'backend.dart';
import 'filter.dart';
import 'widgets.dart';

const _pageSize = 50;

/// Events per day and per name, and user properties
/// (`crashlytics_dash_events`, `crashlytics_dash_user_properties`).
class AnalyticsPage extends StatefulWidget {
  /// The analytics of [backend] for [filter].
  const AnalyticsPage({super.key, required this.backend, required this.filter});

  /// The project.
  final Backend backend;

  /// The range and filters.
  final DashFilter filter;

  @override
  State<AnalyticsPage> createState() => _AnalyticsPageState();
}

class _AnalyticsPageState extends State<AnalyticsPage> {
  var _offset = 0;

  @override
  void didUpdateWidget(AnalyticsPage old) {
    super.didUpdateWidget(old);
    if (!mapEquals(old.filter.params, widget.filter.params)) _offset = 0;
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(16),
    children: [
      DashData(
        backend: widget.backend,
        name: 'events',
        params: {
          ...widget.filter.params,
          'p_limit': _pageSize,
          'p_offset': _offset,
        },
        builder: (context, d, _) {
          final daily = d['daily'] as List<dynamic>;
          final names = (d['names'] as List<dynamic>)
              .cast<Map<String, dynamic>>();
          return Column(
            children: [
              Stats([
                StatTile('Events', '${d['events']}'),
                StatTile('Users', '${d['users']}'),
              ]),
              Section(
                title: 'Events per day',
                child: DailyChart(
                  days: daysOf(daily),
                  series: {'Events': valuesOf(daily, 'events')},
                  bars: true,
                ),
              ),
              Section(
                title: 'Events by name',
                child: names.isEmpty && _offset == 0
                    ? const EmptyState(
                        'No events in this range. Apps log them with '
                        'SupabaseAnalytics.instance.logEvent.',
                      )
                    : Column(
                        children: [
                          for (final n in names)
                            ListTile(
                              title: Text(n['name'] as String),
                              // Not trailing: on a phone it took the
                              // whole row and the list was not drawn.
                              subtitle: Text(
                                '${n['events']} events · ${n['users']} users',
                              ),
                              onTap: () => Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => EventPage(
                                    backend: widget.backend,
                                    filter: widget.filter,
                                    name: n['name'] as String,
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
                      ),
              ),
            ],
          );
        },
      ),
      Section(
        title: 'User properties of the users with a session in this range',
        child: DashData(
          backend: widget.backend,
          name: 'user_properties',
          params: widget.filter.params,
          builder: (context, d, _) {
            final properties = (d['properties'] as List<dynamic>)
                .cast<Map<String, dynamic>>();
            if (properties.isEmpty) {
              return const EmptyState('No user properties set.');
            }
            return Wrap(
              spacing: 16,
              children: [
                for (final p in properties)
                  SizedBox(
                    width: 280,
                    child: Section(
                      title:
                          '${p['name']} · ${p['users']} of ${d['users']} users',
                      child: Breakdown(
                        p['values'] as List<dynamic>,
                        countKey: 'users',
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    ],
  );
}

/// One event name: per day and its parameters' most frequent values
/// (`crashlytics_dash_event`).
class EventPage extends StatelessWidget {
  /// Event [name] of [backend] for [filter].
  const EventPage({
    super.key,
    required this.backend,
    required this.filter,
    required this.name,
  });

  /// The project.
  final Backend backend;

  /// The range and filters.
  final DashFilter filter;

  /// The event name.
  final String name;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(name)),
    body: DashData(
      backend: backend,
      name: 'event',
      params: {'p_name': name, ...filter.params},
      builder: (context, d, _) {
        final daily = d['daily'] as List<dynamic>;
        final params = (d['params'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Stats([
              StatTile('Events', '${d['events']}'),
              StatTile('Users', '${d['users']}'),
            ]),
            Section(
              title: 'Per day',
              child: DailyChart(
                days: daysOf(daily),
                series: {'Events': valuesOf(daily, 'events')},
                bars: true,
              ),
            ),
            if (params.isEmpty) const EmptyState('No parameters.'),
            Wrap(
              spacing: 16,
              children: [
                for (final p in params)
                  SizedBox(
                    width: 280,
                    child: Section(
                      title: '${p['key']} · in ${p['events']} events',
                      child: Breakdown(
                        p['values'] as List<dynamic>,
                        countKey: 'events',
                      ),
                    ),
                  ),
              ],
            ),
          ],
        );
      },
    ),
  );
}
