import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'backend.dart';
import 'shell.dart';
import 'widgets.dart';

/// The dashboard: connect to a project, sign in, and, for admins, the pages.
class DashboardApp extends StatefulWidget {
  /// The app, opening projects with [connect].
  const DashboardApp({super.key, this.connect = connectSupabase});

  /// Opens a project; tests pass a fake.
  final Connector connect;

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
        onError: (Object e) => setState(() => _error = describeError(e)),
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
  Widget build(BuildContext context) {
    const seed = Color(0xFF3ECF8E);
    return MaterialApp(
      title: 'supabase_crashlytics',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: seed),
      darkTheme: ThemeData(colorSchemeSeed: seed, brightness: Brightness.dark),
      home: _home(),
    );
  }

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

/// A narrow centered column, for the pages before the dashboard.
class _Narrow extends StatelessWidget {
  const _Narrow({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          ),
        ),
      ),
    ),
  );
}

Widget _errorText(BuildContext context, String? error) => error == null
    ? const SizedBox.shrink()
    : Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Text(
          error,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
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
    final url = _url.text.trim();
    widget.onConnect(
      Connection(
        url.endsWith('/') ? url.substring(0, url.length - 1) : url,
        _key.text.trim(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => _Narrow(
    children: [
      Text(
        'supabase_crashlytics',
        style: Theme.of(context).textTheme.headlineMedium,
      ),
      const SizedBox(height: 8),
      const Text(
        'Connect to a Supabase project that ran supabase/crashlytics.sql. '
        'The URL and anon key are in Project Settings › API; they stay in '
        'this browser.',
      ),
      const SizedBox(height: 16),
      Form(
        key: _form,
        child: Column(
          children: [
            TextFormField(
              controller: _url,
              decoration: const InputDecoration(
                labelText: 'Project URL',
                hintText: 'https://<project-ref>.supabase.co',
              ),
              keyboardType: TextInputType.url,
              validator: (v) {
                final uri = Uri.tryParse(v?.trim() ?? '');
                return uri != null &&
                        (uri.scheme == 'https' || uri.scheme == 'http') &&
                        uri.host.isNotEmpty
                    ? null
                    : 'An http or https URL';
              },
            ),
            const SizedBox(height: 8),
            TextFormField(
              controller: _key,
              decoration: const InputDecoration(
                labelText: 'Anon or publishable key',
              ),
              validator: (v) =>
                  (v?.trim() ?? '').isEmpty ? 'The key is required' : null,
              onFieldSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      _errorText(context, widget.error),
      const SizedBox(height: 16),
      FilledButton(onPressed: _submit, child: const Text('Connect')),
    ],
  );
}

/// Signs in with e-mail and password, or with a link sent by e-mail.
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

  @override
  Widget build(BuildContext context) {
    final email = _email.text.trim();
    return _Narrow(
      children: [
        Text('Sign in', style: Theme.of(context).textTheme.headlineMedium),
        const SizedBox(height: 16),
        TextField(
          controller: _email,
          decoration: const InputDecoration(labelText: 'E-mail'),
          keyboardType: TextInputType.emailAddress,
          autofillHints: const [AutofillHints.email],
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _password,
          decoration: const InputDecoration(labelText: 'Password'),
          obscureText: true,
          autofillHints: const [AutofillHints.password],
          onSubmitted: (_) => _run(
            () => widget.backend.signInWithPassword(email, _password.text),
          ),
        ),
        _errorText(context, _error ?? widget.error),
        if (_info != null)
          Padding(padding: const EdgeInsets.only(top: 12), child: Text(_info!)),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: _busy || email.isEmpty
              ? null
              : () => _run(
                  () =>
                      widget.backend.signInWithPassword(email, _password.text),
                ),
          child: const Text('Sign in'),
        ),
        const SizedBox(height: 8),
        OutlinedButton(
          onPressed: _busy || email.isEmpty
              ? null
              : () => _run(
                  () => widget.backend.sendMagicLink(email),
                  'Check $email for a sign-in link.',
                ),
          child: const Text('E-mail me a sign-in link'),
        ),
        const SizedBox(height: 8),
        Text(
          'The link brings you back to ${widget.backend.magicLinkRedirect}: '
          'add it to Authentication › URL Configuration › Redirect URLs.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 16),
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
    return _Narrow(
      children: [
        Text(
          'You are not an admin yet',
          style: Theme.of(context).textTheme.headlineMedium,
        ),
        const SizedBox(height: 8),
        Text(
          'Signed in as ${backend.userEmail ?? backend.userId}. Only the users '
          'in crashlytics_admins see the data. To add yourself, run this in '
          'the SQL editor of the project:',
        ),
        const SizedBox(height: 12),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(
                  child: SelectableText(
                    sql,
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                ),
                IconButton(
                  tooltip: 'Copy',
                  icon: const Icon(Icons.copy),
                  onPressed: () => Clipboard.setData(ClipboardData(text: sql)),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        FilledButton(onPressed: onCheckAgain, child: const Text('Check again')),
        const SizedBox(height: 8),
        OutlinedButton(
          onPressed: backend.signOut,
          child: const Text('Sign out'),
        ),
        TextButton(
          onPressed: onDisconnect,
          child: const Text('Use another project'),
        ),
      ],
    );
  }
}
