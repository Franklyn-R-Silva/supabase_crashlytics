import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthRetryableFetchException, OAuthProvider;

import 'backend.dart';
import 'brand.dart';
import 'shell.dart';
import 'widgets.dart';

/// The dashboard: connect to a project, sign in, and, for admins, the pages.
class DashboardApp extends StatefulWidget {
  /// The app at [page], opening projects with [connect].
  const DashboardApp({super.key, this.connect = connectSupabase, this.page});

  /// Opens a project; tests pass a fake.
  final Connector connect;

  /// The page's address, [Uri.base] when null; `?issue=<id>` opens that issue,
  /// `?page=performance` the Performance page.
  final Uri? page;

  @override
  State<DashboardApp> createState() => _DashboardAppState();
}

class _DashboardAppState extends State<DashboardApp> {
  var _busy = true;
  Connection? _connection;
  Backend? _backend;
  StreamSubscription<void>? _auth;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    await AlertLink.keep(widget.page ?? Uri.base);
    final kept = await Connection.load();
    if (kept != null) return _connect(kept);
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _connect(Connection connection) async {
    setState(() {
      _busy = true;
      _connection = connection;
      _error = null;
    });
    try {
      final backend = await widget.connect(connection);
      await connection.save();
      _auth = backend.authChanges.listen(
        (_) => setState(() => _error = null),
        // A magic link that expired or was used already.
        onError: (Object e) {
          setState(() => _error = describeError(e));
          // After a network or server failure the code may still work on a reload.
          if (e is! AuthRetryableFetchException) backend.clearReturnUrl();
        },
      );
      if (mounted) setState(() => _backend = backend);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _disconnect() async {
    // Nothing to wait for: no more events are wanted.
    unawaited(_auth?.cancel());
    await _backend?.close();
    await Connection.clear();
    if (!mounted) return;
    setState(() {
      _auth = null;
      _backend = null;
      _error = null;
    });
  }

  @override
  void dispose() {
    unawaited(_auth?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'supabase_crashlytics',
    debugShowCheckedModeBanner: false,
    theme: dashboardTheme(Brightness.light),
    darkTheme: dashboardTheme(Brightness.dark),
    home: _home(),
  );

  Widget _home() {
    final backend = _backend;
    if (_busy) return const Scaffold(body: Loading());
    if (backend == null) {
      return ConnectPage(
        initial: _connection,
        error: _error,
        onConnect: _connect,
      );
    }
    if (backend.userId == null) {
      return SignInPage(
        backend: backend,
        error: _error,
        onDisconnect: _disconnect,
      );
    }
    return AdminGate(
      key: ValueKey(backend.userId),
      backend: backend,
      onDisconnect: _disconnect,
    );
  }
}

/// The pages before the dashboard: a form under the brand and [title], and
/// on wide screens a panel beside it that shows what the dashboard is for.
class _AuthLayout extends StatelessWidget {
  const _AuthLayout({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final form = Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 48),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const BrandHeader(),
              const SizedBox(height: 40),
              Text(title, style: Theme.of(context).textTheme.headlineMedium),
              const SizedBox(height: 12),
              ...children,
            ],
          ),
        ),
      ),
    );
    return Scaffold(
      body: LayoutBuilder(
        builder: (context, constraints) => constraints.maxWidth < 960
            ? form
            : Row(
                children: [
                  const Expanded(child: _Pitch()),
                  Expanded(child: form),
                ],
              ),
      ),
    );
  }
}

/// A crash as the dashboard groups it: by the first frame of the app's own
/// code, which names the issue.
class _Pitch extends StatelessWidget {
  const _Pitch();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    Widget frame(String text, {bool crashed = false}) => Container(
      padding: const EdgeInsets.fromLTRB(12, 3, 12, 3),
      decoration: BoxDecoration(
        color: crashed ? crashAmber.withValues(alpha: .14) : null,
        border: Border(
          left: BorderSide(
            width: 3,
            color: crashed ? crashAmber : Colors.transparent,
          ),
        ),
      ),
      child: Text(
        text,
        style: crashed ? TextStyle(color: scheme.onSurface) : null,
      ),
    );
    return ColoredBox(
      color: scheme.surfaceContainerLow,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(48),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ExcludeSemantics(
                  child: DefaultTextStyle.merge(
                    style: TextStyle(
                      fontFamily: monoFont,
                      fontSize: 13,
                      height: 1.6,
                      color: scheme.onSurfaceVariant,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(left: 15, bottom: 8),
                          child: Text(
                            'StateError: Bad state: No element',
                            style: TextStyle(color: scheme.error),
                          ),
                        ),
                        frame('#0  List.first (dart:core)'),
                        frame(
                          '#1  CartPage.total (cart_page.dart:58)',
                          crashed: true,
                        ),
                        frame('#2  CartPage.build (cart_page.dart:31)'),
                        frame('#3  StatelessElement.build (framework.dart)'),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 40),
                Text(
                  "Your Flutter app's crashes, grouped by where your own "
                  'code failed.',
                  style: theme.textTheme.headlineSmall,
                ),
                const SizedBox(height: 12),
                Text(
                  'Crash reports, analytics and performance, stored in your '
                  'Supabase project.',
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Widget _errorText(BuildContext context, String? error) {
  if (error == null) return const SizedBox.shrink();
  final scheme = Theme.of(context).colorScheme;
  return Padding(
    padding: const EdgeInsets.only(top: 16),
    child: Semantics(
      liveRegion: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.errorContainer,
          borderRadius: const BorderRadius.all(Radius.circular(10)),
        ),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.error_outline,
                size: 20,
                color: scheme.onErrorContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  error,
                  style: TextStyle(color: scheme.onErrorContainer),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// Secondary text: hints under a title or a form.
Text _note(BuildContext context, String text) => Text(
  text,
  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
    color: Theme.of(context).colorScheme.onSurfaceVariant,
  ),
);

/// Asks for the project URL and anon key.
class ConnectPage extends StatefulWidget {
  /// Prefilled with [initial]; shows [error]; [onConnect] gets the input.
  const ConnectPage({
    super.key,
    this.initial,
    this.error,
    required this.onConnect,
  });

  /// The last connection tried, if any.
  final Connection? initial;

  /// Why the last try failed.
  final String? error;

  /// Connects.
  final ValueChanged<Connection> onConnect;

  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  final _form = GlobalKey<FormState>();
  late final _url = TextEditingController(text: widget.initial?.url);
  late final _key = TextEditingController(text: widget.initial?.anonKey);

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_form.currentState!.validate()) return;
    widget.onConnect(Connection(projectUrl(_url.text), _key.text.trim()));
  }

  @override
  Widget build(BuildContext context) => _AuthLayout(
    title: 'Connect a project',
    children: [
      _note(
        context,
        'The Supabase project your app reports to, once it has run '
        'supabase/crashlytics.sql. Both values are in Project Settings › API.',
      ),
      const SizedBox(height: 24),
      Form(
        key: _form,
        child: Column(
          children: [
            TextFormField(
              controller: _url,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Project URL',
                hintText: 'https://<project-ref>.supabase.co',
              ),
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.next,
              validator: (v) => projectUrlError(v ?? ''),
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _key,
              decoration: const InputDecoration(
                labelText: 'Anon or publishable key',
                helperText:
                    'Public, like the key in your app. Both stay in this '
                    'browser.',
              ),
              validator: (v) =>
                  (v?.trim() ?? '').isEmpty ? 'The key is required' : null,
              onFieldSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      _errorText(context, widget.error),
      const SizedBox(height: 24),
      FilledButton(onPressed: _submit, child: const Text('Connect')),
    ],
  );
}

/// [input] as a project URL: trimmed, without a trailing slash; a link to a
/// project in the Supabase dashboard becomes that project's URL.
String projectUrl(String input) {
  final url = input.trim();
  final ref = RegExp(
    r'^https://supabase\.com/dashboard/project/([a-z0-9]+)',
  ).firstMatch(url)?.group(1);
  if (ref != null) return 'https://$ref.supabase.co';
  return url.endsWith('/') ? url.substring(0, url.length - 1) : url;
}

/// What is wrong with [input] as a project URL, or null.
String? projectUrlError(String input) {
  final uri = Uri.tryParse(projectUrl(input));
  if (uri == null ||
      !(uri.scheme == 'https' || uri.scheme == 'http') ||
      uri.host.isEmpty) {
    return 'An http or https URL';
  }
  if (uri.host == 'supabase.com' || uri.host.endsWith('.supabase.com')) {
    return 'That is the Supabase dashboard. Open the project there and copy '
        'its Project URL, such as https://<project-ref>.supabase.co';
  }
  return null;
}

/// Signs in with e-mail and password, with a link sent by e-mail, or with
/// Google or GitHub when the project has them on.
class SignInPage extends StatefulWidget {
  /// Signs in to [backend]; shows [error]; [onDisconnect] goes back to the
  /// connection.
  const SignInPage({
    super.key,
    required this.backend,
    this.error,
    required this.onDisconnect,
  });

  /// Where to sign in.
  final Backend backend;

  /// An error from the auth state, such as an expired link.
  final String? error;

  /// Connects to another project.
  final VoidCallback onDisconnect;

  @override
  State<SignInPage> createState() => _SignInPageState();
}

class _SignInPageState extends State<SignInPage> {
  final _email = TextEditingController();
  final _password = TextEditingController();
  var _busy = false;
  var _showPassword = false;
  String? _error;
  String? _info;

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action, [String? info]) async {
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    try {
      await action();
      if (mounted) setState(() => _info = info);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Runs [action] with the e-mail typed, or asks for one: a disabled button
  /// would not say why.
  void _withEmail(
    Future<void> Function(String email) action, [
    String Function(String email)? info,
  ]) {
    final email = _email.text.trim();
    if (email.isEmpty) {
      setState(() {
        _error = 'Enter your e-mail first.';
        _info = null;
      });
      return;
    }
    _run(() => action(email), info?.call(email));
  }

  void _signIn() => _withEmail((email) async {
    await widget.backend.signInWithPassword(email, _password.text);
    // Lets the browser offer to save the credentials, now that they worked.
    TextInput.finishAutofillContext();
  });

  @override
  Widget build(BuildContext context) {
    final backend = widget.backend;
    final providers = backend.oauthProviders;
    return _AuthLayout(
      title: 'Sign in',
      children: [
        AutofillGroup(
          // Leaving the page must not offer to save a password that failed.
          onDisposeAction: AutofillContextAction.cancel,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _email,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'E-mail'),
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
                autofillHints: const [AutofillHints.email],
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _password,
                decoration: InputDecoration(
                  labelText: 'Password',
                  suffixIcon: IconButton(
                    tooltip: _showPassword ? 'Hide password' : 'Show password',
                    icon: Icon(
                      _showPassword ? Icons.visibility_off : Icons.visibility,
                    ),
                    onPressed: () =>
                        setState(() => _showPassword = !_showPassword),
                  ),
                ),
                obscureText: !_showPassword,
                autofillHints: const [AutofillHints.password],
                onSubmitted: (_) => _signIn(),
              ),
            ],
          ),
        ),
        _errorText(context, _error ?? widget.error),
        if (_info != null)
          Padding(
            padding: const EdgeInsets.only(top: 16),
            child: Semantics(liveRegion: true, child: Text(_info!)),
          ),
        const SizedBox(height: 24),
        FilledButton(
          onPressed: _busy ? null : _signIn,
          child: const Text('Sign in'),
        ),
        const SizedBox(height: 12),
        OutlinedButton(
          onPressed: _busy
              ? null
              : () => _withEmail(
                  backend.sendMagicLink,
                  (email) => 'Check $email for a sign-in link.',
                ),
          child: const Text('E-mail me a sign-in link'),
        ),
        if (providers.isNotEmpty) ...[
          const SizedBox(height: 24),
          Row(
            children: [
              const Expanded(child: Divider()),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: _note(context, 'or'),
              ),
              const Expanded(child: Divider()),
            ],
          ),
          for (final p in providers) ...[
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: _busy
                  ? null
                  : () => _run(() => backend.signInWithOAuth(p)),
              child: Text(
                'Continue with '
                '${p == OAuthProvider.github ? 'GitHub' : 'Google'}',
              ),
            ),
          ],
        ],
        const SizedBox(height: 24),
        _note(
          context,
          '${providers.isEmpty ? 'The link brings' : 'Links and providers bring'}'
          ' you back to ${backend.magicLinkRedirect}: add it to Authentication '
          '› URL Configuration › Redirect URLs.',
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: widget.onDisconnect,
          child: const Text('Use another project'),
        ),
      ],
    );
  }
}

/// The pages for admins; for anyone else, how to become one.
class AdminGate extends StatefulWidget {
  /// Checks the signed-in user of [backend].
  const AdminGate({
    super.key,
    required this.backend,
    required this.onDisconnect,
  });

  /// The project.
  final Backend backend;

  /// Connects to another project.
  final VoidCallback onDisconnect;

  @override
  State<AdminGate> createState() => _AdminGateState();
}

class _AdminGateState extends State<AdminGate> {
  late Future<bool> _admin = widget.backend.isAdmin();

  void _check() => setState(() {
    _admin = widget.backend.isAdmin();
  });

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _admin,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const Scaffold(body: Loading());
      }
      if (snapshot.hasError) {
        return Scaffold(
          body: ErrorState(
            message:
                '${describeError(snapshot.error!)}\n\nHas this project run '
                'supabase/crashlytics.sql?',
            onRetry: _check,
          ),
        );
      }
      if (snapshot.data != true) {
        return NotAdminPage(
          backend: widget.backend,
          onCheckAgain: _check,
          onDisconnect: widget.onDisconnect,
        );
      }
      return Shell(backend: widget.backend, onDisconnect: widget.onDisconnect);
    },
  );
}

/// The SQL that makes the signed-in user an admin.
String addAdminSql(String userId) =>
    "insert into crashlytics_admins (user_id) values ('$userId');";

/// For a signed-in user who is not in `crashlytics_admins`: the SQL that adds
/// them.
class NotAdminPage extends StatelessWidget {
  /// For the user of [backend].
  const NotAdminPage({
    super.key,
    required this.backend,
    required this.onCheckAgain,
    required this.onDisconnect,
  });

  /// The project.
  final Backend backend;

  /// Checks again, once the SQL ran.
  final VoidCallback onCheckAgain;

  /// Connects to another project.
  final VoidCallback onDisconnect;

  @override
  Widget build(BuildContext context) {
    final sql = addAdminSql(backend.userId!);
    return _AuthLayout(
      title: 'You are not an admin yet',
      children: [
        _note(
          context,
          'Signed in as ${backend.userEmail ?? backend.userId}. Only the users '
          'in crashlytics_admins see the data. To add yourself, run this in '
          'the SQL editor of the project:',
        ),
        const SizedBox(height: 16),
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: SelectableText(
                    sql,
                    style: const TextStyle(fontFamily: monoFont, fontSize: 13),
                  ),
                ),
                IconButton(
                  tooltip: 'Copy',
                  icon: const Icon(Icons.copy),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: sql));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(const SnackBar(content: Text('Copied')));
                  },
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 24),
        FilledButton(onPressed: onCheckAgain, child: const Text('Check again')),
        const SizedBox(height: 12),
        OutlinedButton(
          onPressed: backend.signOut,
          child: const Text('Sign out'),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: onDisconnect,
          child: const Text('Use another project'),
        ),
      ],
    );
  }
}
