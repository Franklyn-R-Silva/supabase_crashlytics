import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'backend.dart';
import 'brand.dart';
import 'widgets.dart';

/// Where alerts are sent, and the latest ones
/// (`crashlytics_dash_alert_targets`).
class AlertsSection extends StatefulWidget {
  /// The alert targets of [backend].
  const AlertsSection({super.key, required this.backend});

  /// The project.
  final Backend backend;

  @override
  State<AlertsSection> createState() => _AlertsSectionState();
}

class _AlertsSectionState extends State<AlertsSection> {
  /// A test or a deletion is on its way: a second tap would send it twice.
  var _busy = false;

  /// Calls [name] on the target [t], says [done] or why it failed, and then
  /// runs [then].
  Future<void> _call(
    BuildContext context,
    String name,
    Map<String, dynamic> t, {
    required String Function(Map<String, dynamic> answer) done,
    VoidCallback? then,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    try {
      final answer = await widget.backend.dash(name, {'p_id': t['id']});
      messenger.showSnackBar(SnackBar(content: Text(done(answer))));
      if (mounted) then?.call();
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(describeError(e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit(
    BuildContext context,
    Map<String, dynamic>? target,
    VoidCallback reload,
  ) async {
    final saved = await showDialog<bool>(
      context: context,
      // A tap outside would lose what was typed.
      barrierDismissible: false,
      builder: (_) =>
          AlertTargetDialog(backend: widget.backend, target: target),
    );
    if (saved ?? false) reload();
  }

  Future<void> _delete(
    BuildContext context,
    Map<String, dynamic> t,
    VoidCallback reload,
  ) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${t['name']}?'),
        content: const Text('It gets no more alerts, and its log is deleted.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (sure != true || !context.mounted) return;
    await _call(
      context,
      'delete_alert_target',
      t,
      done: (_) => 'Deleted',
      then: reload,
    );
  }

  @override
  Widget build(BuildContext context) => Section(
    title: 'Alerts',
    child: DashData(
      backend: widget.backend,
      name: 'alert_targets',
      params: const {},
      builder: (context, d, reload) {
        final targets = (d['targets'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        final alerts = (d['alerts'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'A new issue, a closed one that comes back, one that crashes '
              'many sessions and a trace that gets slow are sent to these. '
              'The message carries the title and the exception message of the '
              'issue, which everyone in the channel can read.',
            ),
            if (d['pg_net'] != true)
              const _Note(
                'No alert can be sent: enable pg_net under Database › '
                'Extensions in Supabase.',
              ),
            // Null from a project whose SQL is older.
            if (d['threshold_job'] == false &&
                targets.any(
                  (t) => (t['events'] as List<dynamic>).any(
                    const {'velocity', 'trace'}.contains,
                  ),
                ))
              const _Note(
                'Nothing checks for issues that crash many sessions, nor for '
                'slow traces: enable pg_cron under Database › Extensions in '
                'Supabase and run supabase/crashlytics.sql again, or call '
                'crashlytics_threshold_alerts() from a job of your own.',
              ),
            if (d['dashboard_url'] == null) ...[
              const _Note(
                'Alerts have no link to the issue yet. To add it, run in the '
                'SQL editor:',
              ),
              SelectableText(
                "update crashlytics_settings set dashboard_url = '"
                "${widget.backend.magicLinkRedirect}';",
                style: const TextStyle(fontFamily: monoFont, fontSize: 12),
              ),
            ],
            if (d['capped'] case final int capped when capped > 0)
              _Note(
                '$capped alerts of the last 24 hours were not sent: at most '
                '${d['max_alerts_per_hour']} are sent per hour '
                '(max_alerts_per_hour).',
              ),
            const SizedBox(height: 8),
            for (final t in targets)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(t['name'] as String),
                subtitle: Text(
                  [
                    t['url'],
                    [
                      ...t['events'] as List<dynamic>,
                      if (t['fatal_only'] == true) 'fatal only',
                      if (t['enabled'] != true) 'off',
                    ].join(' · '),
                  ].join('\n'),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Send a test to ${t['name']}',
                      icon: const Icon(Icons.send_outlined),
                      onPressed: _busy
                          ? null
                          : () => _call(
                              context,
                              'test_alert_target',
                              t,
                              done: (answer) => answer['status'] == 'sent'
                                  // pg_net posts it later, and what the other side
                                  // answers to a test is not in the log.
                                  ? 'Test queued for ${t['name']}. If it does not '
                                        'arrive, check the URL.'
                                  : 'Not sent: pg_net is not enabled',
                            ),
                    ),
                    IconButton(
                      tooltip: 'Delete ${t['name']}',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: _busy
                          ? null
                          : () => _delete(context, t, reload),
                    ),
                  ],
                ),
                onTap: _busy ? null : () => _edit(context, t, reload),
              ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: () => _edit(context, null, reload),
              child: const Text('Add a target'),
            ),
            if (alerts.isNotEmpty) ...[
              const SizedBox(height: 24),
              Text(
                'Latest alerts',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              for (final a in alerts)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('${a['title']}'),
                  subtitle: Text(
                    '${a['event']} · ${formatTime(a['created_at'])} · '
                    '${a['target']} · ${_outcome(a)}',
                  ),
                ),
            ],
          ],
        );
      },
    ),
  );

  static String _outcome(Map<String, dynamic> alert) =>
      switch (alert['status']) {
        'throttled' => 'not sent: this issue was sent within the hour',
        'capped' => 'not sent: over max_alerts_per_hour',
        'no_sender' => 'not sent: pg_net is not enabled',
        'error' => 'not sent: the Postgres logs say why',
        _ => switch ((alert['error_msg'], alert['status_code'])) {
          (final String error, _) => 'failed: $error',
          (_, final int code) when code >= 200 && code < 300 => 'delivered',
          (_, final int code) => 'refused with HTTP $code',
          // Not answered yet, or pg_net forgot the answer after 6 hours.
          _ => 'sent',
        },
      };
}

class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 12, bottom: 4),
    child: Text(
      text,
      style: TextStyle(color: Theme.of(context).colorScheme.tertiary),
    ),
  );
}

/// Adds an alert target, or changes one (`crashlytics_dash_set_alert_target`).
/// Pops true once saved.
class AlertTargetDialog extends StatefulWidget {
  /// Changes [target] on [backend]; null adds one.
  const AlertTargetDialog({super.key, required this.backend, this.target});

  /// The project.
  final Backend backend;

  /// The target as `crashlytics_dash_alert_targets` returns it, its URL
  /// masked.
  final Map<String, dynamic>? target;

  @override
  State<AlertTargetDialog> createState() => _AlertTargetDialogState();
}

class _AlertTargetDialogState extends State<AlertTargetDialog> {
  late final _name = TextEditingController(
    text: widget.target?['name'] as String?,
  );
  final _url = TextEditingController();
  final _headers = TextEditingController();
  late var _kind = widget.target?['kind'] as String? ?? 'slack';
  late final _events = {
    ...(widget.target?['events'] as List<dynamic>? ??
            ['new', 'regressed', 'velocity', 'trace'])
        .cast<String>(),
  };
  late var _fatalOnly = widget.target?['fatal_only'] == true;
  late var _enabled = widget.target?['enabled'] != false;
  var _busy = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    _headers.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final url = _url.text.trim();
    final headers = _headers.text.trim();
    final Object? parsed;
    try {
      // Slack and Discord take none.
      parsed = _kind != 'webhook'
          ? const <String, Object?>{}
          : headers.isEmpty
          ? null
          : jsonDecode(headers);
    } on FormatException {
      setState(() => _error = 'The headers are not valid JSON.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.backend.dash('set_alert_target', {
        'p_id': widget.target?['id'],
        'p_name': _name.text.trim(),
        'p_kind': _kind,
        // Left out, the saved ones stay.
        if (url.isNotEmpty) 'p_url': url,
        'p_headers': ?parsed,
        'p_events': _events.toList(),
        'p_fatal_only': _fatalOnly,
        'p_enabled': _enabled,
      });
      if (mounted) Navigator.pop(context, true);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = describeError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final saved = widget.target;
    // Closed before the answer, it could not say that the save failed, nor the
    // list show the new target.
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: Text(saved == null ? 'Add a target' : 'Edit ${saved['name']}'),
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      DropdownButton<String>(
                        isExpanded: true,
                        value: _kind,
                        items: const [
                          DropdownMenuItem(
                            value: 'slack',
                            child: Text('Slack'),
                          ),
                          DropdownMenuItem(
                            value: 'discord',
                            child: Text('Discord'),
                          ),
                          DropdownMenuItem(
                            value: 'webhook',
                            child: Text('Any HTTPS endpoint'),
                          ),
                        ],
                        onChanged: (k) => setState(() => _kind = k!),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _name,
                        decoration: const InputDecoration(labelText: 'Name'),
                      ),
                      const SizedBox(height: 16),
                      TextField(
                        controller: _url,
                        decoration: InputDecoration(
                          labelText: 'Webhook URL',
                          hintText: switch (_kind) {
                            'slack' => 'https://hooks.slack.com/services/…',
                            'discord' => 'https://discord.com/api/webhooks/…',
                            _ => 'https://…',
                          },
                          helperText: saved == null
                              ? null
                              : 'Leave empty to keep ${saved['url']}',
                        ),
                        keyboardType: TextInputType.url,
                      ),
                      if (_kind == 'webhook') ...[
                        const SizedBox(height: 16),
                        TextField(
                          controller: _headers,
                          decoration: InputDecoration(
                            labelText: 'HTTP headers, as JSON',
                            hintText: '{"Authorization": "Bearer …"}',
                            helperText: saved?['has_headers'] == true
                                ? 'Leave empty to keep the saved ones, {} for none'
                                : 'Optional',
                          ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      for (final (event, label) in const [
                        ('new', 'New issues'),
                        ('regressed', 'Closed issues that come back'),
                        ('velocity', 'Issues that crash many sessions'),
                        ('trace', 'Traces slower than a rule set in SQL'),
                      ])
                        CheckboxListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(label),
                          value: _events.contains(event),
                          onChanged: (on) => setState(
                            () => on!
                                ? _events.add(event)
                                : _events.remove(event),
                          ),
                        ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Fatal issues only'),
                        value: _fatalOnly,
                        onChanged: (on) => setState(() => _fatalOnly = on),
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('On'),
                        value: _enabled,
                        onChanged: (on) => setState(() => _enabled = on),
                      ),
                    ],
                  ),
                ),
              ),
              // Below what scrolls, so that it is always seen.
              if (_error != null)
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: _busy ? null : _save,
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }
}
