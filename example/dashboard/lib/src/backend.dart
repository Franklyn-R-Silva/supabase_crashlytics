import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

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

/// What the dashboard needs from a project: Supabase Auth and the
/// `crashlytics_dash_*` functions. [SupabaseBackend] in the app; tests use a
/// fake.
abstract class Backend {
  /// The signed-in user's id, or null when signed out.
  String? get userId;

  /// The signed-in user's e-mail, or null.
  String? get userEmail;

  /// Where the magic link brings the user back: this page.
  String get magicLinkRedirect;

  /// An event on every sign-in and sign-out; an error when a magic link fails.
  Stream<void> get authChanges;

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

  /// Lets go of the project, before connecting to another.
  Future<void> close();
}

/// Opens a [Backend] on [connection].
typedef Connector = Future<Backend> Function(Connection connection);

/// The [Connector] of the app: supabase_flutter, which also completes a magic
/// link sign-in when the page opens from one.
Future<Backend> connectSupabase(Connection connection) async {
  final supabase = await Supabase.initialize(
    url: connection.url,
    publishableKey: connection.anonKey,
  );
  return SupabaseBackend(supabase);
}

/// A [Backend] on supabase_flutter.
class SupabaseBackend implements Backend {
  /// Reads through [_supabase].
  SupabaseBackend(this._supabase);

  final Supabase _supabase;

  GoTrueClient get _auth => _supabase.client.auth;

  @override
  String? get userId => _auth.currentUser?.id;

  @override
  String? get userEmail => _auth.currentUser?.email;

  @override
  String get magicLinkRedirect => '${Uri.base.origin}${Uri.base.path}';

  @override
  Stream<void> get authChanges => _auth.onAuthStateChange;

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
  Future<void> close() => _supabase.dispose();
}

/// What to show for [error]: the message of a database or auth error.
String describeError(Object error) => switch (error) {
  PostgrestException(:final message, :final code) =>
    code == null ? message : '$message ($code)',
  AuthException(:final message) => message,
  _ => '$error',
};
