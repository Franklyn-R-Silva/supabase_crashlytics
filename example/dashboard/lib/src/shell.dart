import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'analytics.dart';
import 'backend.dart';
import 'brand.dart';
import 'crashes.dart';
import 'filter.dart';
import 'live.dart';
import 'overview.dart';
import 'performance.dart';
import 'settings.dart';

/// The pages, with the range and filters they share.
class Shell extends StatefulWidget {
  /// The pages of [backend].
  const Shell({super.key, required this.backend, required this.onDisconnect});

  /// The project.
  final Backend backend;

  /// Connects to another project.
  final VoidCallback onDisconnect;

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  var _page = 0;
  var _filter = DashFilter.lastDays(7);

  @override
  void initState() {
    super.initState();
    unawaited(_openAlertLink());
  }

  Future<void> _openAlertLink() async {
    final link = await AlertLink.take();
    if (link == null || !mounted) return;
    // Or a reload would open it again, maybe in another project.
    widget.backend.clearReturnUrl();
    final id = int.tryParse(link);
    if (id == null) {
      setState(() => _page = 3);
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => IssuePage(
          backend: widget.backend,
          // Longer than the pages start with: the alert may be weeks old.
          filter: DashFilter.lastDays(90),
          issueId: id,
          sourceUrlTemplate: _template(),
        ),
      ),
    );
  }

  // Read once, when the first issue opens.
  Future<String?>? _sourceUrlTemplate;

  Future<String?> _template() =>
      _sourceUrlTemplate ??= _readSourceUrlTemplate();

  Future<String?> _readSourceUrlTemplate() async {
    try {
      final settings = await widget.backend.dash('settings', const {});
      return settings['source_url_template'] as String?;
    } on Object {
      // Frames show without links, and the next issue opened reads again. With
      // SQL from before this function, the Settings page says why.
      _sourceUrlTemplate = null;
      return null;
    }
  }

  static const _pages = [
    (Icons.dashboard_outlined, 'Overview'),
    (Icons.bug_report_outlined, 'Crashes'),
    (Icons.insights_outlined, 'Analytics'),
    (Icons.speed_outlined, 'Performance'),
    (Icons.sensors_outlined, 'Live'),
    (Icons.settings_outlined, 'Settings'),
  ];

  @override
  Widget build(BuildContext context) {
    final backend = widget.backend;
    final page = switch (_page) {
      0 => OverviewPage(backend: backend, filter: _filter),
      1 => CrashesPage(
        backend: backend,
        filter: _filter,
        sourceUrlTemplate: _template,
      ),
      2 => AnalyticsPage(backend: backend, filter: _filter),
      3 => PerformancePage(backend: backend, filter: _filter),
      4 => LivePage(backend: backend),
      _ => SettingsPage(
        backend: backend,
        onSourceUrlTemplate: (template) =>
            _sourceUrlTemplate = Future.value(template),
      ),
    };
    // A phone: the rail would take 80 px of a 390 px screen.
    final narrow = MediaQuery.sizeOf(context).width < 600;
    final content = Column(
      children: [
        // The settings and the live view have no range.
        if (page is! SettingsPage && page is! LivePage) ...[
          FilterBar(
            filter: _filter,
            onChanged: (f) => setState(() => _filter = f),
          ),
          const Divider(height: 1),
        ],
        Expanded(child: page),
      ],
    );
    void select(int i) => setState(() => _page = i);
    return Scaffold(
      appBar: AppBar(
        leading: const Padding(padding: EdgeInsets.all(12), child: BrandMark()),
        title: Text(_pages[_page].$2),
        actions: [
          if (!narrow && backend.userEmail != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Center(child: Text(backend.userEmail!)),
            ),
          IconButton(
            tooltip: 'Sign out',
            icon: const Icon(Icons.logout),
            onPressed: backend.signOut,
          ),
          IconButton(
            tooltip: 'Use another project',
            icon: const Icon(Icons.swap_horiz),
            onPressed: widget.onDisconnect,
          ),
        ],
      ),
      body: narrow
          ? content
          : Row(
              children: [
                NavigationRail(
                  // A phone on its side is too low for every page.
                  scrollable: true,
                  selectedIndex: _page,
                  labelType: NavigationRailLabelType.all,
                  onDestinationSelected: select,
                  destinations: [
                    for (final (icon, label) in _pages)
                      NavigationRailDestination(
                        icon: Icon(icon),
                        label: Text(label),
                      ),
                  ],
                ),
                const VerticalDivider(width: 1),
                Expanded(child: content),
              ],
            ),
      bottomNavigationBar: narrow
          ? NavigationBarTheme(
              // At the default 12 px, Performance breaks in two on a phone.
              data: NavigationBarThemeData(
                labelTextStyle: WidgetStatePropertyAll(
                  Theme.of(context).textTheme.labelSmall!.copyWith(
                    fontSize: 10,
                    letterSpacing: 0,
                  ),
                ),
              ),
              child: NavigationBar(
                selectedIndex: _page,
                onDestinationSelected: select,
                destinations: [
                  for (final (icon, label) in _pages)
                    NavigationDestination(icon: Icon(icon), label: label),
                ],
              ),
            )
          : null,
    );
  }
}

/// The range, platform and app version every page reads with.
class FilterBar extends StatefulWidget {
  /// Shows [filter]; [onChanged] gets the new one.
  const FilterBar({super.key, required this.filter, required this.onChanged});

  /// The current filter.
  final DashFilter filter;

  /// A new filter was picked.
  final ValueChanged<DashFilter> onChanged;

  @override
  State<FilterBar> createState() => _FilterBarState();
}

class _FilterBarState extends State<FilterBar> {
  late final _version = TextEditingController(text: widget.filter.appVersion);

  @override
  void dispose() {
    _version.dispose();
    super.dispose();
  }

  Future<void> _pickRange() async {
    final today = DateTime.now();
    final picked = await showDateRangePicker(
      context: context,
      // The database refuses ranges longer than this.
      firstDate: today.subtract(const Duration(days: DashFilter.maxDays - 1)),
      lastDate: today,
    );
    if (picked == null) return;
    final (s, e) = (picked.start, picked.end);
    String day(DateTime d) => d.toIso8601String().substring(0, 10);
    widget.onChanged(
      widget.filter.withRange(
        DateTime.utc(s.year, s.month, s.day),
        DateTime.utc(e.year, e.month, e.day + 1),
        '${day(s)} – ${day(e)}',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final filter = widget.filter;
    final presets = {
      for (final days in DashFilter.presets)
        DashFilter.lastDays(days).label: days,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Wrap(
        spacing: 16,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          DropdownButton<String>(
            value: filter.label,
            items: [
              for (final label in {...presets.keys, filter.label})
                DropdownMenuItem(value: label, child: Text(label)),
              const DropdownMenuItem(value: '', child: Text('Custom range…')),
            ],
            onChanged: (label) {
              final days = presets[label];
              if (days != null) {
                final range = DashFilter.lastDays(days);
                widget.onChanged(
                  filter.withRange(range.from, range.to, range.label),
                );
              } else if (label == '') {
                _pickRange();
              }
            },
          ),
          DropdownButton<String?>(
            value: filter.platform,
            items: [
              const DropdownMenuItem(child: Text('All platforms')),
              for (final p in DashFilter.platforms)
                DropdownMenuItem(value: p, child: Text(p)),
            ],
            onChanged: (p) =>
                widget.onChanged(filter.withFilters(p, filter.appVersion)),
          ),
          SizedBox(
            width: 180,
            child: TextField(
              controller: _version,
              // Underlined like the dropdowns beside it.
              decoration: const InputDecoration(
                labelText: 'App version',
                hintText: 'All versions',
                isDense: true,
                border: UnderlineInputBorder(),
              ),
              onSubmitted: (v) => widget.onChanged(
                filter.withFilters(
                  filter.platform,
                  v.trim().isEmpty ? null : v.trim(),
                ),
              ),
            ),
          ),
          Text(
            'Days in UTC · long ranges are slower on big projects',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
