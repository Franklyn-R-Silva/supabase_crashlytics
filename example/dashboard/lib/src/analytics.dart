import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'backend.dart';
import 'filter.dart';
import 'widgets.dart';

const _pageSize = 50;

/// Events per day and per name, and user properties
/// (`crashlytics_dash_events`, `crashlytics_dash_set_key_event`,
/// `crashlytics_dash_user_properties`).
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
  var _keyOnly = false;
  var _marking = false;

  @override
  void didUpdateWidget(AnalyticsPage old) {
    super.didUpdateWidget(old);
    if (!mapEquals(old.filter.params, widget.filter.params)) _offset = 0;
  }

  Future<void> _toggleKeyEvent(Map<String, dynamic> event) async {
    final messenger = ScaffoldMessenger.of(context);
    final key = event['key_event'] != true;
    setState(() => _marking = true);
    try {
      await widget.backend.dash('set_key_event', {
        'p_name': event['name'],
        'p_key': key,
      });
      // In place: reading the events again is slow, and loses the scroll.
      event['key_event'] = key;
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(describeError(e))));
    } finally {
      if (mounted) setState(() => _marking = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(16),
    children: [
      // Outside DashData: it stays on screen to be turned off when the read
      // fails.
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: FilterChip(
          label: const Text('List key events only'),
          selected: _keyOnly,
          onSelected: (only) => setState(() {
            _keyOnly = only;
            _offset = 0;
          }),
        ),
      ),
      const SizedBox(height: 8),
      DashData(
        backend: widget.backend,
        name: 'events',
        params: {
          ...widget.filter.params,
          'p_limit': _pageSize,
          'p_offset': _offset,
          // Only when on: a project that has not run the script again has no
          // p_key_only, and PostgREST matches arguments by name.
          if (_keyOnly) 'p_key_only': true,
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
                    ? EmptyState(
                        _keyOnly
                            ? 'No key events yet. The star of an event marks '
                                  'it as one.'
                            : 'No events in this range. Apps log them with '
                                  'SupabaseAnalytics.instance.logEvent.',
                      )
                    : Column(
                        children: [
                          for (final n in names)
                            ListTile(
                              title: Text(n['name'] as String),
                              // Not trailing: on a phone the text took the
                              // whole row and the list was not drawn.
                              subtitle: Text(
                                '${n['events']} events · ${n['users']} users',
                              ),
                              trailing: IconButton(
                                tooltip: n['key_event'] == true
                                    ? 'Unmark as a key event'
                                    : 'Mark as a key event',
                                icon: Icon(
                                  n['key_event'] == true
                                      ? Icons.star
                                      : Icons.star_border,
                                ),
                                onPressed: _marking
                                    ? null
                                    : () => _toggleKeyEvent(n),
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
