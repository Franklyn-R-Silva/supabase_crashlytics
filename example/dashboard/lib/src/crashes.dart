import 'dart:async';

import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:url_launcher/link.dart';

import 'backend.dart';
import 'brand.dart';
import 'filter.dart';
import 'source_links.dart';
import 'widgets.dart';

const _pageSize = 50;

/// The issues with crashes in the range (`crashlytics_dash_issues`).
class CrashesPage extends StatefulWidget {
  /// The issues of [backend] for [filter].
  const CrashesPage({
    super.key,
    required this.backend,
    required this.filter,
    this.sourceUrlTemplate,
  });

  /// The project.
  final Backend backend;

  /// The range and filters.
  final DashFilter filter;

  /// Reads the setting that links frames to the source, for each issue
  /// opened; null for no links.
  final Future<String?> Function()? sourceUrlTemplate;

  @override
  State<CrashesPage> createState() => _CrashesPageState();
}

class _CrashesPageState extends State<CrashesPage> {
  var _status = 'all';
  var _sort = 'crashes';
  var _offset = 0;
  var _query = '';
  Timer? _typing;
  // Here, not in the field: the list builds the field lazily, and a field
  // scrolled away would come back empty while the list stays filtered.
  final _search = TextEditingController();

  @override
  void dispose() {
    _typing?.cancel();
    _search.dispose();
    super.dispose();
  }

  // Asks once typing pauses, not on every key.
  void _searchChanged(String text) {
    _typing?.cancel();
    _typing = Timer(const Duration(milliseconds: 400), () {
      // The SQL function takes 200 characters, counted as code points.
      final query = String.fromCharCodes(text.trim().runes.take(200));
      if (query == _query) return;
      setState(() {
        _query = query;
        _offset = 0;
      });
    });
  }

  @override
  void didUpdateWidget(CrashesPage old) {
    super.didUpdateWidget(old);
    if (!mapEquals(old.filter.params, widget.filter.params)) _offset = 0;
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(16),
    children: [
      Wrap(
        spacing: 16,
        runSpacing: 8,
        children: [
          SegmentedButton(
            segments: const [
              ButtonSegment(value: 'all', label: Text('All')),
              ButtonSegment(value: 'open', label: Text('Open')),
              ButtonSegment(value: 'regressed', label: Text('Regressed')),
              ButtonSegment(value: 'closed', label: Text('Closed')),
              ButtonSegment(value: 'muted', label: Text('Muted')),
            ],
            selected: {_status},
            onSelectionChanged: (s) => setState(() {
              _status = s.single;
              _offset = 0;
            }),
          ),
          SegmentedButton(
            segments: const [
              ButtonSegment(value: 'crashes', label: Text('Most crashes')),
              ButtonSegment(value: 'users', label: Text('Most users')),
            ],
            selected: {_sort},
            onSelectionChanged: (s) => setState(() {
              _sort = s.single;
              _offset = 0;
            }),
          ),
          SizedBox(
            width: 320,
            child: TextField(
              controller: _search,
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                labelText: 'Search',
                hintText: 'Title, exception type or file',
              ),
              onChanged: _searchChanged,
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
      DashData(
        backend: widget.backend,
        name: 'issues',
        params: {
          ...widget.filter.params,
          'p_status': _status == 'all' ? null : _status,
          'p_sort': _sort,
          'p_limit': _pageSize,
          'p_offset': _offset,
          // Only when searching: a project that has not run the script again
          // has no p_query, and PostgREST matches arguments by name.
          if (_query.isNotEmpty) 'p_query': _query,
        },
        builder: (context, d, reload) {
          final issues = (d['issues'] as List<dynamic>)
              .cast<Map<String, dynamic>>();
          if (issues.isEmpty && _offset == 0) {
            return EmptyState(
              _query.isEmpty
                  ? 'No crashes in this range.'
                  : 'No issue matches "$_query" in this range.',
            );
          }
          return Column(
            children: [
              for (final issue in issues)
                Card(
                  child: ListTile(
                    leading: _IssueIcon(issue),
                    title: Text(issue['title'] as String),
                    subtitle: Text(
                      [
                        if (issue['subtitle'] != null) issue['subtitle'],
                        '${issue['status']} · last seen '
                            '${formatTime(issue['last_seen_at'])} in '
                            '${issue['last_version'] ?? '—'}',
                      ].join('\n'),
                    ),
                    isThreeLine: issue['subtitle'] != null,
                    trailing: Text(
                      '${issue['crashes']} crashes\n${issue['users']} users',
                      textAlign: TextAlign.end,
                    ),
                    onTap: () async {
                      final template = widget.sourceUrlTemplate?.call();
                      await Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => IssuePage(
                            backend: widget.backend,
                            filter: widget.filter,
                            issueId: issue['id'] as int,
                            sourceUrlTemplate: template,
                          ),
                        ),
                      );
                      reload();
                    },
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
}

class _IssueIcon extends StatelessWidget {
  const _IssueIcon(this.issue);

  final Map<String, dynamic> issue;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fatal = issue['fatal'] == true;
    return Tooltip(
      message: fatal ? 'Fatal' : 'Non-fatal',
      child: Icon(
        fatal ? Icons.error : Icons.warning_amber,
        color: fatal ? scheme.error : scheme.tertiary,
      ),
    );
  }
}

/// One issue: its crashes in the range, where they happen, one crash whole,
/// and its status and notes (`crashlytics_dash_issue`,
/// `crashlytics_dash_issue_crashes`, `crashlytics_dash_set_issue`).
class IssuePage extends StatefulWidget {
  /// Issue [issueId] of [backend] for [filter].
  const IssuePage({
    super.key,
    required this.backend,
    required this.filter,
    required this.issueId,
    this.sourceUrlTemplate,
  });

  /// The project.
  final Backend backend;

  /// The range and filters.
  final DashFilter filter;

  /// `crashlytics_issues.id`.
  final int issueId;

  /// The setting that links frames to the source; null for no links.
  final Future<String?>? sourceUrlTemplate;

  @override
  State<IssuePage> createState() => _IssuePageState();
}

class _IssuePageState extends State<IssuePage> {
  String? _crashId;
  // Kept from one crash to the next.
  var _raw = false;
  var _offset = 0;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Issue')),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        DashData(
          backend: widget.backend,
          name: 'issue',
          params: {
            'p_issue_id': widget.issueId,
            ...widget.filter.params,
            'p_crash_id': _crashId,
          },
          builder: (context, d, reload) {
            final issue = d['issue'] as Map<String, dynamic>;
            final crash = d['crash'] as Map<String, dynamic>?;
            final daily = d['daily'] as List<dynamic>;
            final text = Theme.of(context).textTheme;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SelectableText(
                  issue['title'] as String,
                  style: text.titleLarge,
                ),
                if (issue['subtitle'] != null)
                  SelectableText(issue['subtitle'] as String),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final label in [
                      issue['status'],
                      issue['kind'],
                      if (issue['fatal'] == true) 'fatal' else 'non-fatal',
                      'first seen ${formatTime(issue['first_seen_at'])} in '
                          '${issue['first_version'] ?? '—'}',
                      'last seen ${formatTime(issue['last_seen_at'])} in '
                          '${issue['last_version'] ?? '—'}',
                      '${issue['crash_count']} crashes in all',
                    ])
                      Chip(label: Text('$label')),
                  ],
                ),
                if (d['github_repo'] case final String repo) ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Link(
                      uri: githubIssueUrl(
                        repo,
                        d,
                        widget.filter,
                        widget.backend.magicLinkRedirect,
                      ),
                      target: LinkTarget.blank,
                      builder: (context, follow) => OutlinedButton.icon(
                        onPressed: follow,
                        icon: const Icon(Icons.open_in_new),
                        label: const Text('New GitHub issue'),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                IssueEditor(
                  key: ValueKey((issue['status'], issue['notes'])),
                  backend: widget.backend,
                  issue: issue,
                  onSaved: reload,
                ),
                const SizedBox(height: 16),
                Stats([
                  StatTile('Crashes in range', '${d['crashes']}'),
                  StatTile('Users in range', '${d['users']}'),
                ]),
                Section(
                  title: 'Crashes per day',
                  child: DailyChart(
                    days: daysOf(daily),
                    series: {'Crashes': valuesOf(daily, 'crashes')},
                    bars: true,
                  ),
                ),
                Wrap(
                  spacing: 16,
                  children: [
                    for (final (key, title) in [
                      ('versions', 'App versions'),
                      ('devices', 'Devices'),
                      ('os_versions', 'OS versions'),
                      ('platforms', 'Platforms'),
                    ])
                      SizedBox(
                        width: 280,
                        child: Section(
                          title: title,
                          child: Breakdown(
                            d[key] as List<dynamic>,
                            countKey: 'crashes',
                          ),
                        ),
                      ),
                  ],
                ),
                if (crash == null)
                  const EmptyState('No crash of this issue in this range.')
                else
                  CrashDetail(
                    key: ValueKey(crash['id']),
                    crash: crash,
                    sourceUrlTemplate: widget.sourceUrlTemplate,
                    raw: _raw,
                    onRaw: (raw) => setState(() => _raw = raw),
                  ),
              ],
            );
          },
        ),
        Section(
          title: 'Crashes in this range',
          child: DashData(
            backend: widget.backend,
            name: 'issue_crashes',
            params: {
              'p_issue_id': widget.issueId,
              ...widget.filter.params,
              'p_limit': _pageSize,
              'p_offset': _offset,
            },
            builder: (context, d, _) {
              final crashes = (d['crashes'] as List<dynamic>)
                  .cast<Map<String, dynamic>>();
              if (crashes.isEmpty && _offset == 0) {
                return const EmptyState('None.');
              }
              return Column(
                children: [
                  for (final c in crashes)
                    ListTile(
                      selected: c['id'] == _crashId,
                      leading: Icon(
                        c['symbolicated'] == true
                            ? Icons.text_snippet_outlined
                            : Icons.notes,
                      ),
                      title: Text(
                        '${formatTime(c['occurred_at'])} · '
                        '${c['exception_type']}',
                      ),
                      subtitle: Text(
                        '${c['app_version'] ?? '—'} · ${c['platform']} '
                        '${c['os_version'] ?? ''} · ${c['model'] ?? ''}',
                      ),
                      onTap: () => setState(() => _crashId = c['id'] as String),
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
        ),
      ],
    ),
  );
}

/// Sets an issue's status and notes.
class IssueEditor extends StatefulWidget {
  /// Edits [issue] on [backend]; [onSaved] runs after a save.
  const IssueEditor({
    super.key,
    required this.backend,
    required this.issue,
    required this.onSaved,
  });

  /// The project.
  final Backend backend;

  /// The issue's row.
  final Map<String, dynamic> issue;

  /// Reads the issue again.
  final VoidCallback onSaved;

  @override
  State<IssueEditor> createState() => _IssueEditorState();
}

class _IssueEditorState extends State<IssueEditor> {
  // Regressed is set by a new crash only: it is not one of the choices.
  late String? _status =
      const ['open', 'closed', 'muted'].contains(widget.issue['status'])
      ? widget.issue['status'] as String
      : null;
  late final _notes = TextEditingController(
    text: widget.issue['notes'] as String?,
  );
  var _busy = false;

  @override
  void dispose() {
    _notes.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await widget.backend.dash('set_issue', {
        'p_issue_id': widget.issue['id'],
        'p_status': _status == widget.issue['status'] ? null : _status,
        // '' clears them.
        'p_notes': _notes.text,
      });
      messenger.showSnackBar(const SnackBar(content: Text('Saved')));
      widget.onSaved();
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(describeError(e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Section(
    title: 'Status and notes',
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DropdownButton<String>(
          value: _status,
          hint: Text('${widget.issue['status']}'),
          items: const [
            DropdownMenuItem(value: 'open', child: Text('Open')),
            DropdownMenuItem(value: 'closed', child: Text('Closed')),
            DropdownMenuItem(value: 'muted', child: Text('Muted')),
          ],
          onChanged: (s) => setState(() => _status = s),
        ),
        TextField(
          controller: _notes,
          decoration: const InputDecoration(labelText: 'Notes'),
          maxLines: null,
          maxLength: 10000,
        ),
        FilledButton(
          onPressed: _busy ? null : _save,
          child: const Text('Save'),
        ),
      ],
    ),
  );
}

/// One crash whole: what, where, its trace (symbolicated when it was), keys
/// and logs.
class CrashDetail extends StatefulWidget {
  /// Shows [crash], a `crashlytics_crashes` row.
  const CrashDetail({
    super.key,
    required this.crash,
    required this.raw,
    required this.onRaw,
    this.sourceUrlTemplate,
  });

  /// The crash's row.
  final Map<String, dynamic> crash;

  /// The setting that links frames to the source; null for no links.
  final Future<String?>? sourceUrlTemplate;

  /// Whether the trace is shown as text, not as frames.
  final bool raw;

  /// Frames or Raw was chosen.
  final ValueChanged<bool> onRaw;

  @override
  State<CrashDetail> createState() => _CrashDetailState();
}

class _CrashDetailState extends State<CrashDetail> {
  var _original = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.crash;
    final symbolicated = c['symbolicated_stack_trace'] as String?;
    final trace = _original || symbolicated == null
        ? c['stack_trace'] as String?
        : symbolicated;
    final keys = (c['keys'] as Map<String, dynamic>?) ?? const {};
    final logs = ((c['logs'] as List<dynamic>?) ?? const [])
        .cast<Map<String, dynamic>>();
    final frames = ((c['frames'] as List<dynamic>?) ?? const [])
        .cast<Map<String, dynamic>>();
    // Frames are the symbolicated ones once there are.
    final raw = widget.raw || frames.isEmpty;
    const mono = TextStyle(fontFamily: monoFont, fontSize: 12);
    return Section(
      title: 'Crash at ${formatTime(c['occurred_at'])}',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(
            [c['exception_type'], c['message']].nonNulls.join(': '),
            style: Theme.of(context).textTheme.titleSmall,
          ),
          if (c['reason'] != null) Text('Reason: ${c['reason']}'),
          const SizedBox(height: 8),
          Text(
            [
              if (c['fatal'] == true) 'Fatal' else 'Non-fatal',
              '${c['kind']}',
              'app ${c['app_version'] ?? '—'} (${c['app_build'] ?? '—'})',
              [c['platform'], c['os_version'], c['model']].nonNulls.join(' '),
              'user ${c['user_id'] ?? '—'}',
              'install ${c['install_id']}',
            ].join(' · '),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                symbolicated == null
                    ? 'Stack trace'
                    : raw && _original
                    ? 'Stack trace, as sent'
                    : 'Stack trace, symbolicated',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              if (frames.isNotEmpty)
                SegmentedButton(
                  segments: const [
                    ButtonSegment(value: false, label: Text('Frames')),
                    ButtonSegment(value: true, label: Text('Raw')),
                  ],
                  selected: {widget.raw},
                  onSelectionChanged: (s) => widget.onRaw(s.single),
                ),
              if (symbolicated != null && raw)
                TextButton(
                  onPressed: () => setState(() => _original = !_original),
                  child: Text(_original ? 'Show symbolicated' : 'Show as sent'),
                ),
            ],
          ),
          if (symbolicated == null && c['obfuscated'] == true)
            const Text(
              'Obfuscated: run `dart run supabase_crashlytics:symbolize` '
              'to read it.',
            ),
          if (raw)
            SelectableText(trace ?? 'No stack trace.', style: mono)
          else
            FutureBuilder(
              future: widget.sourceUrlTemplate,
              builder: (context, template) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final (i, frame) in frames.indexed)
                    _FrameLine(
                      '#$i  ${frameText(frame)}',
                      inApp: frame['in_app'] == true,
                      url: sourceUrl(template.data ?? '', frame, c),
                    ),
                ],
              ),
            ),
          const SizedBox(height: 12),
          Text('Keys', style: Theme.of(context).textTheme.titleSmall),
          if (keys.isEmpty) const Text('—'),
          for (final e in keys.entries)
            SelectableText('${e.key}: ${e.value}', style: mono),
          const SizedBox(height: 12),
          Text('Logs', style: Theme.of(context).textTheme.titleSmall),
          if (logs.isEmpty) const Text('—'),
          for (final log in logs)
            SelectableText(
              '${formatTime(log['at'])}  ${log['message']}',
              style: mono,
            ),
        ],
      ),
    );
  }
}

/// A frame of a crash as one line: its symbol and where it is, in a source
/// file or, without one, in a library.
String frameText(Map<String, dynamic> frame) => [
  ?frame['symbol'],
  if (frame['file'] != null)
    [frame['file'], frame['line'], frame['column']].nonNulls.join(':')
  else ...[
    ?frame['module'],
    ?(frame['offset'] ?? frame['address']),
  ],
].join('  ');

/// One line of the Frames view, a link when it has a [url].
class _FrameLine extends StatelessWidget {
  const _FrameLine(this.text, {required this.inApp, required this.url});

  final String text;
  final bool inApp;
  final String? url;

  @override
  Widget build(BuildContext context) {
    final uri = switch (url) {
      final url? => Uri.tryParse(url),
      _ => null,
    };
    final line = Padding(
      // A link is tall enough to click, and on a phone to tap.
      padding: EdgeInsets.symmetric(
        vertical: uri == null
            ? 2
            : MediaQuery.sizeOf(context).width < 600
            ? 16
            : 4,
      ),
      child: Text(
        text,
        style: TextStyle(
          fontFamily: monoFont,
          fontSize: 12,
          color: inApp ? null : Theme.of(context).colorScheme.onSurfaceVariant,
          decoration: uri == null ? null : TextDecoration.underline,
        ),
      ),
    );
    if (uri == null) return line;
    return Link(
      uri: uri,
      target: LinkTarget.blank,
      builder: (context, follow) => InkWell(onTap: follow, child: line),
    );
  }
}

/// GitHub's new issue form in [repo] (`owner/name`), filled from an issue's
/// page [d] (`crashlytics_dash_issue`) read with [filter]: what, where, how
/// often, the top of its crash's trace, and [dashboard]'s address. The admin
/// reviews it and submits it; no token. User ids, keys and logs stay out: the
/// repository may be public.
Uri githubIssueUrl(
  String repo,
  Map<String, dynamic> d,
  DashFilter filter,
  String dashboard,
) {
  // GitHub refuses longer addresses (about 8 KB); the trace is cut first.
  const maxLength = 8000;
  const maxFrames = 20;
  final issue = d['issue'] as Map<String, dynamic>;
  final crash = d['crash'] as Map<String, dynamic>?;
  final trace =
      '${crash?['symbolicated_stack_trace'] ?? crash?['stack_trace'] ?? ''}'
          .split('\n')
          .where((l) => l.trim().isNotEmpty)
          .toList();
  final platforms = (d['platforms'] as List<dynamic>)
      .map((p) => (p as Map<String, dynamic>)['value'])
      .nonNulls
      .join(', ');
  final scope = [
    filter.label,
    filter.platform,
    filter.appVersion,
  ].nonNulls.join(', ');

  // frames -1 leaves the crash out, for when even its first line is too long.
  Uri build(int frames) {
    // Everything here comes from the apps: in a code block, so no Markdown,
    // link or @mention of it is live.
    final text = [
      ?issue['subtitle'],
      'First seen in ${issue['first_version'] ?? '—'}, last seen in '
          '${issue['last_version'] ?? '—'}; ${issue['crash_count']} crashes '
          'in all',
      'In $scope: ${d['crashes']} crashes of ${d['users']} users, on '
          '${platforms.isEmpty ? '—' : platforms}',
      if (crash != null && frames >= 0) ...[
        '',
        'Crash at ${formatTime(crash['occurred_at'])}, app '
            '${crash['app_version'] ?? '—'} (${crash['app_build'] ?? '—'}), '
            '${[crash['platform'], crash['os_version'], crash['model']].nonNulls.join(' ')}',
        ...trace.take(frames),
        if (frames < trace.length) '…',
      ],
    ].join('\n');
    final fence =
        '`' *
        RegExp('`+')
            .allMatches(text)
            .fold(3, (n, m) => m[0]!.length < n ? n : m[0]!.length + 1);
    return Uri.https('github.com', '/$repo/issues/new', {
      'title': issue['title'],
      'body':
          '$fence\n$text\n$fence\n\nDashboard: $dashboard (Crashes, search '
          'for the title; issue ${issue['id']})\n',
    });
  }

  var frames = trace.length < maxFrames ? trace.length : maxFrames;
  var url = build(frames);
  while (frames >= 0 && url.toString().length > maxLength) {
    url = build(--frames);
  }
  return url;
}
