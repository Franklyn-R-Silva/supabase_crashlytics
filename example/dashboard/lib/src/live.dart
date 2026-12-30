import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'backend.dart';
import 'widgets.dart';

/// What arrives while the page is open, or how to turn that on.
class LivePage extends StatelessWidget {
  /// The live view of [backend].
  const LivePage({super.key, required this.backend});

  /// The project.
  final Backend backend;

  @override
  Widget build(BuildContext context) => DashData(
    backend: backend,
    name: 'settings',
    params: const {},
    builder: (context, d, reload) => switch (d['live_enabled']) {
      true => LiveFeed(backend: backend),
      false => ErrorState(
        message:
            'The live view is off. Turn it on in the SQL editor, and off again '
            'when you are done: each message counts against the Realtime quota '
            'of your plan.\n\n'
            'update crashlytics_settings set live_enabled = true;',
        onRetry: reload,
      ),
      _ => ErrorState(
        message:
            "This project's SQL is older than this page: run the latest "
            'supabase/crashlytics.sql in its SQL editor.',
        onRetry: reload,
      ),
    },
  );
}

/// The items as they arrive, newest first, all or of one install.
class LiveFeed extends StatefulWidget {
  /// Listens to [backend] while it is shown.
  const LiveFeed({super.key, required this.backend});

  /// The project.
  final Backend backend;

  /// How many items are kept; with a filter, how many that match it.
  static const maxItems = 500;

  @override
  State<LiveFeed> createState() => _LiveFeedState();
}

class _LiveFeedState extends State<LiveFeed> {
  late StreamSubscription<Map<String, dynamic>?> _subscription;
  final _install = TextEditingController();
  var _items = <Map<String, dynamic>>[];

  /// The items as they were when paused; null while running.
  List<Map<String, dynamic>>? _paused;
  var _connected = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void dispose() {
    unawaited(_subscription.cancel());
    _install.dispose();
    super.dispose();
  }

  void _listen() => _subscription = widget.backend.live().listen(
    (batch) => setState(() {
      _connected = true;
      _error = null;
      if (batch != null) _add(batch);
    }),
    onError: (Object e) => setState(() {
      _connected = false;
      _error = e;
    }),
  );

  String get _filter => _install.text.trim().toLowerCase();

  bool _matches(Map<String, dynamic> item) =>
      '${item['install_id']}'.contains(_filter);

  void _add(Map<String, dynamic> batch) {
    final added = [
      for (final item in (batch['items'] as List).cast<Map<String, dynamic>>())
        {
          ...item,
          'install_id': batch['install_id'],
          'platform': batch['platform'],
        },
    ];
    final ids = {for (final item in added) item['id']};
    // Counted apart, so other installs never push out those of the filter.
    var matching = 0, others = 0;
    _items =
        [
          ...added.reversed,
          // A session comes again with every send: it moves up.
          ..._items.where((item) => !ids.contains(item['id'])),
        ].where((item) {
          final newer = _matches(item) ? matching++ : others++;
          return newer < LiveFeed.maxItems;
        }).toList();
  }

  void _retry() {
    unawaited(_subscription.cancel());
    setState(() => _error = null);
    _listen();
  }

  @override
  Widget build(BuildContext context) {
    final items = (_paused ?? _items).where(_matches).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Wrap(
            spacing: 16,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SizedBox(
                width: 320,
                child: TextField(
                  controller: _install,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    labelText: 'Install id',
                    hintText: 'All installs',
                    isDense: true,
                    border: UnderlineInputBorder(),
                  ),
                ),
              ),
              FilledButton.tonalIcon(
                onPressed: () =>
                    setState(() => _paused = _paused == null ? _items : null),
                icon: Icon(_paused == null ? Icons.pause : Icons.play_arrow),
                label: Text(_paused == null ? 'Pause' : 'Resume'),
              ),
              Text(
                _paused != null
                    ? _connected
                          ? 'Paused: what arrives shows when you resume'
                          : 'Paused, and not connected'
                    : _connected
                    ? 'Listening'
                    : _error == null
                    ? 'Connecting…'
                    : 'Not connected',
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        // What already arrived stays readable without a connection.
        if (_error != null && items.isNotEmpty)
          MaterialBanner(
            leading: Icon(
              Icons.error_outline,
              color: Theme.of(context).colorScheme.error,
            ),
            content: Text(describeError(_error!)),
            actions: [
              TextButton(onPressed: _retry, child: const Text('Retry')),
            ],
          ),
        Expanded(
          child: _error != null && items.isEmpty
              ? ErrorState(message: describeError(_error!), onRetry: _retry)
              : items.isEmpty && !_connected
              ? const SizedBox()
              : items.isEmpty
              ? EmptyState(
                  _filter.isEmpty
                      ? 'Nothing arrived yet. Apps send in batches, unless '
                            'CrashlyticsOptions.debugView is on.'
                      : 'Nothing from this install yet.',
                )
              : ListView.builder(
                  itemCount: items.length,
                  itemBuilder: (context, i) => _LiveItem(items[i]),
                ),
        ),
      ],
    );
  }
}

class _LiveItem extends StatelessWidget {
  const _LiveItem(this.item);

  final Map<String, dynamic> item;

  static const _icons = {
    'session': Icons.timer_outlined,
    'event': Icons.insights_outlined,
    'user_property': Icons.person_outline,
    'crash': Icons.bug_report_outlined,
    'trace': Icons.speed_outlined,
  };

  @override
  Widget build(BuildContext context) {
    final type = item['type'] as String;
    final params = item['params'] as Map<String, dynamic>? ?? const {};
    // Seconds matter here, unlike in formatTime.
    final at = item['at'] as String;
    final utc = DateTime.tryParse(at)?.toUtc().toIso8601String();
    return ListTile(
      leading: Icon(_icons[type]),
      title: Text(item['name'] as String? ?? type),
      subtitle: Text(
        [
          [
            type,
            if (utc == null) at else '${utc.split('T')[1].substring(0, 8)} UTC',
            '${item['platform']} ${item['app_version'] ?? '?'}',
            item['install_id'],
          ].join(' · '),
          if (params.isNotEmpty)
            [
              for (final MapEntry(:key, :value) in params.entries)
                '$key: $value',
            ].join(', '),
        ].join('\n'),
      ),
    );
  }
}
