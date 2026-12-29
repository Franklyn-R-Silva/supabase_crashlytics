// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'alerts.dart';
import 'backend.dart';
import 'brand.dart';
import 'source_links.dart';
import 'widgets.dart';

/// The settings every admin shares (`crashlytics_dash_settings`), and the
/// alerts.
class SettingsPage extends StatelessWidget {
  /// The settings of [backend]; [onSourceUrlTemplate] gets the template after
  /// a save.
  const SettingsPage({
    super.key,
    required this.backend,
    required this.onSourceUrlTemplate,
  });

  /// The project.
  final Backend backend;

  /// The template was saved, or cleared (null).
  final ValueChanged<String?> onSourceUrlTemplate;

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(16),
    children: [
      DashData(
        backend: backend,
        name: 'settings',
        params: const {},
        builder: (context, d, _) => SourceLinksEditor(
          backend: backend,
          template: d['source_url_template'] as String?,
          onSaved: onSourceUrlTemplate,
        ),
      ),
      AlertsSection(backend: backend),
    ],
  );
}

/// Sets where the frames of a crash link to.
class SourceLinksEditor extends StatefulWidget {
  /// Edits [template] on [backend]; [onSaved] gets the new one.
  const SourceLinksEditor({
    super.key,
    required this.backend,
    required this.template,
    required this.onSaved,
  });

  /// The project.
  final Backend backend;

  /// The saved template, or null when there is none.
  final String? template;

  /// The template was saved, or cleared (null).
  final ValueChanged<String?> onSaved;

  @override
  State<SourceLinksEditor> createState() => _SourceLinksEditorState();
}

class _SourceLinksEditorState extends State<SourceLinksEditor> {
  // Text not saved yet outlives a visit to another page.
  late final _drafts = PageStorage.of(context);
  late final _template = TextEditingController(
    text:
        _drafts.readState(context, identifier: widget.backend) as String? ??
        widget.template,
  );
  var _busy = false;

  @override
  void dispose() {
    _template.dispose();
    super.dispose();
  }

  void _keepDraft(String? text) {
    if (mounted) {
      _drafts.writeState(context, text, identifier: widget.backend);
    }
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final saved = await widget.backend.dash('set_settings', {
        // '' clears it.
        'p_settings': {'source_url_template': _template.text.trim()},
      });
      _keepDraft(null);
      messenger.showSnackBar(const SnackBar(content: Text('Saved')));
      widget.onSaved(saved['source_url_template'] as String?);
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(describeError(e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _preview(String template) => template.isEmpty
      ? 'Empty: frames show without links.'
      : !template.contains('{path}') || !template.contains('{line}')
      ? 'No link: {path} and {line} are required.'
      : template.replaceAll(RegExp('{[^{}]*}'), '').contains(RegExp('[{}]'))
      ? 'No link: a { or } is not part of a placeholder.'
      : sourceUrl(
              template,
              const {
                'file': 'package:shop/src/cart_page.dart',
                'line': 58,
                'package': 'shop',
                'in_app': true,
              },
              const {
                'app_version': '1.4.0',
                'app_build': '37',
                'app_revision': '9fceb02d0ae598e95dc970b74767f19372d61af8',
              },
            ) ??
            'No link: start with https:// and a host, and use only the '
                'placeholders above.';

  @override
  Widget build(BuildContext context) => Section(
    title: 'Source links',
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          "Each frame of your app's own Dart code in a crash links to this "
          'address, filled in with {version}, {build} and {revision} of the '
          'crash and {package}, {path} and {line} of the frame. {path} and '
          '{line} are required. Only crashes of builds that set '
          'CrashlyticsOptions.sourceRevision have a {revision}; with it in '
          'the address, the others get no links.',
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _template,
          onChanged: _keepDraft,
          decoration: const InputDecoration(
            labelText: 'Address of a line in your repository',
            hintText:
                'https://github.com/acme/shop/blob/v{version}/lib/{path}#L{line}',
          ),
          keyboardType: TextInputType.url,
        ),
        const SizedBox(height: 16),
        const Text(
          'package:shop/src/cart_page.dart 58:7 in version 1.4.0 (37):',
        ),
        ValueListenableBuilder(
          valueListenable: _template,
          builder: (context, value, _) => SelectableText(
            _preview(value.text.trim()),
            style: const TextStyle(fontFamily: monoFont, fontSize: 12),
          ),
        ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: _busy ? null : _save,
          child: const Text('Save'),
        ),
      ],
    ),
  );
}
