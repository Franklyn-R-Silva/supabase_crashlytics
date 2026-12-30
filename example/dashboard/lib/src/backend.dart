import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'clear_return_url_stub.dart'
    if (dart.library.js_interop) 'clear_return_url_web.dart'
    as return_url;

/// The Supabase project the dashboard reads: its URL and anon (or
/// publishable) key, kept in the browser.
class Connection {
  /// A connection to [url] with [anonKey].
  const Connection(this.url, this.anonKey);

  /// The project URL, `https://<ref>.supabase.co`.
  final String url;

  /// The anon or publishable key: public, like the one apps ship with.
  final String anonKey;

  static const _url = 'supabase_crashlytics_dashboard.url';
  static const _anonKey = 'supabase_crashlytics_dashboard.anon_key';

  /// The connection kept in the browser, or null.
  static Future<Connection?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString(_url);
    final key = prefs.getString(_anonKey);
    return url == null || key == null ? null : Connection(url, key);
  }

  /// Keeps this connection in the browser.
  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_url, url);
    await prefs.setString(_anonKey, anonKey);
  }

  /// Forgets the kept connection.
  static Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_url);
    await prefs.remove(_anonKey);
  }
}

/// What an alert links to, an issue (`?issue=<id>`) or the Performance page
/// (`?page=performance`), kept in the browser until the dashboard opens it: a
/// sign-in link or a provider brings the user back without the query.
class AlertLink {
  static const _key = 'supabase_crashlytics_dashboard.alert_link';

  /// Keeps what [page]'s address links to, if it links to something.
  static Future<void> keep(Uri page) async {
    final id = int.tryParse(page.queryParameters['issue'] ?? '');
    if (id == null && page.queryParameters['page'] != 'performance') return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, id == null ? 'performance' : '$id');
  }

  /// The id of the issue kept, `performance`, or null; it is forgotten, so it
  /// opens once.
  static Future<String?> take() async {
    final prefs = await SharedPreferences.getInstance();
    final link = prefs.getString(_key);
    if (link != null) await prefs.remove(_key);
    return link;
  }
}

/// What the dashboard needs from a project: Supabase Auth and the
/// `crashlytics_dash_*` functions. [SupabaseBackend] in the app; tests use a
/// fake.
abstract class Backend {
  /// The signed-in user's id, or null when signed out.
  String? get userId;

  /// The signed-in user's e-mail, or null.
  String? get userEmail;

  /// Where a magic link or a provider's sign-in brings the user back: this
  /// page.
  String get magicLinkRedirect;

  /// Of Google and GitHub, the providers the project has turned on.
  List<OAuthProvider> get oauthProviders;

  /// Leaves for [provider]'s sign-in, which comes back to [magicLinkRedirect]
  /// signed in, or with an error on [authChanges].
  Future<void> signInWithOAuth(OAuthProvider provider);

  /// An event on every sign-in and sign-out; an error when a magic link fails.
  Stream<void> get authChanges;

  /// Drops what a sign-in that failed for good left in the page's URL, so a
  /// reload does not fail again. supabase_flutter does it only after one that
  /// worked.
  void clearReturnUrl();

  /// Signs in with e-mail and password.
  Future<void> signInWithPassword(String email, String password);

  /// Sends a sign-in link to [email].
  Future<void> sendMagicLink(String email);

  /// Signs out.
  Future<void> signOut();

  /// `crashlytics_is_admin()`.
  Future<bool> isAdmin();

  /// Calls `crashlytics_dash_<name>` with [params] and returns its JSON object.
  Future<Map<String, dynamic>> dash(String name, Map<String, Object?> params);

  /// What `crashlytics_ingest` stores while this is listened to, each
  /// `{"install_id", "platform", "items": [...]}` (docs/contract.md, section
  /// 3.3); null each time it connects, and an error when Realtime refuses or
  /// loses the connection.
  Stream<Map<String, dynamic>?> live();

  /// Lets go of the project, before connecting to another.
  Future<void> close();
}

/// The address of the dashboard open at [page]: its folder, the same with or
/// without `index.html`, a query or a fragment.
Uri dashboardUrl(Uri page) => page.resolve('.');

/// Opens a [Backend] on [connection].
typedef Connector = Future<Backend> Function(Connection connection);

/// The [Connector] of the app: supabase_flutter, which also completes a magic
/// link or provider sign-in when the page opens from one. The project's auth
/// settings are read first, so a wrong URL or key fails here and not at
/// sign-in.
Future<Backend> connectSupabase(Connection connection) async {
  final providers = await readOAuthProviders(connection);
  final supabase = await Supabase.initialize(
    url: connection.url,
    publishableKey: connection.anonKey,
  );
  return SupabaseBackend(supabase, providers);
}

/// Why connecting failed, said as what to fix.
class ConnectionFailed implements Exception {
  /// Fails with [message].
  const ConnectionFailed(this.message);

  /// What to fix.
  final String message;

  @override
  String toString() => message;
}

/// Reads `/auth/v1/settings` of [connection]'s project: Google and GitHub
/// when it has them on. Throws [ConnectionFailed] when nothing answers like a
/// Supabase project there or the key is refused.
Future<List<OAuthProvider>> readOAuthProviders(
  Connection connection, {
  http.Client? client,
}) async {
  const notAProject =
      'Could not reach a Supabase project at that URL. Check that it is the '
      'Project URL from Project Settings › API '
      '(https://<project-ref>.supabase.co) and that the project is not '
      'paused.';
  final http.Response res;
  try {
    final get = client?.get ?? http.get;
    res = await get(
      Uri.parse('${connection.url}/auth/v1/settings'),
      headers: {'apikey': connection.anonKey},
    ).timeout(const Duration(seconds: 20));
  } on Object {
    // On the web a wrong host fails as CORS does, with no detail to show.
    throw const ConnectionFailed(notAProject);
  }
  if (res.statusCode == 401 || res.statusCode == 403) {
    throw const ConnectionFailed(
      'The project refused the key. Use its anon or publishable key, from '
      'Project Settings › API.',
    );
  }
  final Object? external;
  try {
    if (res.statusCode != 200) throw FormatException('${res.statusCode}');
    external = (jsonDecode(res.body) as Map<String, dynamic>)['external'];
  } on Object {
    throw const ConnectionFailed(notAProject);
  }
  return [
    for (final p in const [OAuthProvider.google, OAuthProvider.github])
      if (external is Map && external[p.name] == true) p,
  ];
}

/// A [Backend] on supabase_flutter.
class SupabaseBackend implements Backend {
  /// Reads through [_supabase], whose project has [oauthProviders] on.
  SupabaseBackend(this._supabase, this.oauthProviders);

  final Supabase _supabase;

  @override
  final List<OAuthProvider> oauthProviders;

  GoTrueClient get _auth => _supabase.client.auth;

  @override
  String? get userId => _auth.currentUser?.id;

  @override
  String? get userEmail => _auth.currentUser?.email;

  @override
  String get magicLinkRedirect => '${dashboardUrl(Uri.base)}';

  @override
  Stream<void> get authChanges => _auth.onAuthStateChange;

  @override
  void clearReturnUrl() => return_url.clearReturnUrl();

  @override
  Future<void> signInWithPassword(String email, String password) =>
      _auth.signInWithPassword(email: email, password: password);

  @override
  Future<void> sendMagicLink(String email) => _auth.signInWithOtp(
    email: email,
    emailRedirectTo: magicLinkRedirect,
    // Admins are added by hand: a link must not create users.
    shouldCreateUser: false,
  );

  // Unlike a magic link, this creates a user when the project allows sign
  // ups, as its own API already does; the data stays for admins only.
  @override
  Future<void> signInWithOAuth(OAuthProvider provider) =>
      _auth.signInWithOAuth(provider, redirectTo: magicLinkRedirect);

  @override
  Future<void> signOut() => _auth.signOut();

  @override
  Future<bool> isAdmin() async =>
      await _supabase.client.rpc<bool>('crashlytics_is_admin') == true;

  @override
  Future<Map<String, dynamic>> dash(
    String name,
    Map<String, Object?> params,
  ) async => await _supabase.client.rpc<Map<String, dynamic>>(
    'crashlytics_dash_$name',
    params: params,
  );

  @override
  Stream<Map<String, dynamic>?> live() {
    final client = _supabase.client;
    late final RealtimeChannel channel;
    late final StreamController<Map<String, dynamic>?> batches;
    batches = StreamController(
      onListen: () => channel = client
          .channel(
            'crashlytics:live',
            opts: const RealtimeChannelConfig(private: true),
          )
          .onBroadcast(
            event: 'items',
            callback: (message) =>
                batches.add(message['payload'] as Map<String, dynamic>),
          )
          .subscribe(
            (status, error) => status == RealtimeSubscribeStatus.subscribed
                ? batches.add(null)
                : batches.addError(
                    // Without a message of the server, only the connection fell.
                    error == null || error is RealtimeCloseEvent
                        ? 'The connection to Realtime was lost. If it does '
                              'not come back in a moment, retry.'
                        : error,
                  ),
          ),
      onCancel: () => client.removeChannel(channel),
    );
    return batches.stream;
  }

  @override
  Future<void> close() => _supabase.dispose();
}

/// What to show for [error]: the message of a database or auth error.
String describeError(Object error) => switch (error) {
  // PostgREST found no such function.
  PostgrestException(code: 'PGRST202') =>
    "This project's SQL is older than this page: run the latest "
        'supabase/crashlytics.sql in its SQL editor (PGRST202).',
  PostgrestException(code: 'P0002', :final message)
      when message.startsWith('crashlytics: no issue') =>
    'This issue no longer exists: its crashes were moved to a readable issue '
        'by the symbolize command, or were too old to keep.',
  PostgrestException(:final message, :final code) =>
    code == null ? message : '$message ($code)',
  // gotrue's text when this browser has no verifier for the code that came
  // back: the sign-in started in another browser (a link e-mailed from a
  // computer and opened on a phone), or the link was used already.
  AuthException(:final message)
      when message.startsWith('Code verifier could not be found') =>
    "This sign-in link can't be used here. Open it in the browser where you "
        'asked for it, or sign in again.',
  AuthException(:final message) => message,
  _ => '$error',
};
