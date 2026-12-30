import 'dart:async';
import 'dart:convert';

import 'package:supabase_crashlytics_dashboard/src/backend.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show OAuthProvider;

/// A [Backend] that answers each `crashlytics_dash_*` call from [answers]: a
/// JSON object, an error to throw, a future to wait for, or a function of
/// the call's arguments.
class FakeBackend implements Backend {
  FakeBackend({this.userId, this.admin = true}) : answers = fixtures();

  @override
  String? userId;

  @override
  String? get userEmail => userId == null ? null : 'alice@example.com';

  bool admin;
  Object? adminError;
  final Map<String, Object> answers;
  final calls = <(String, Map<String, Object?>)>[];
  final magicLinks = <String>[];
  final oauthSignIns = <OAuthProvider>[];
  var closed = false;
  var returnUrlCleared = false;
  final _auth = StreamController<void>.broadcast();

  /// The arguments of the latest call of [name].
  Map<String, Object?> last(String name) =>
      calls.lastWhere((c) => c.$1 == name).$2;

  /// Fails the auth stream, as an expired magic link does.
  void failAuth(Object error) => _auth.addError(error);

  @override
  String get magicLinkRedirect => 'https://example.com/supabase_crashlytics/';

  @override
  List<OAuthProvider> oauthProviders = [];

  @override
  Future<void> signInWithOAuth(OAuthProvider provider) async =>
      oauthSignIns.add(provider);

  @override
  Stream<void> get authChanges => _auth.stream;

  @override
  void clearReturnUrl() => returnUrlCleared = true;

  @override
  Future<void> signInWithPassword(String email, String password) async {
    if (password != 'secret') throw Exception('Invalid login credentials');
    userId = 'u-1';
    _auth.add(null);
  }

  @override
  Future<void> sendMagicLink(String email) async => magicLinks.add(email);

  @override
  Future<void> signOut() async {
    userId = null;
    _auth.add(null);
  }

  @override
  Future<bool> isAdmin() async {
    if (adminError != null) throw adminError!;
    return admin;
  }

  @override
  Future<Map<String, dynamic>> dash(
    String name,
    Map<String, Object?> params,
  ) async {
    calls.add((name, params));
    final answer = answers[name];
    if (answer is Future<Map<String, dynamic>>) return answer;
    if (answer is Map<String, dynamic>) return answer;
    if (answer is Map<String, dynamic> Function(Map<String, Object?>)) {
      return answer(params);
    }
    throw answer ?? StateError('no answer for $name');
  }

  /// What [live] gives: batches, null for connected, errors.
  var liveBatches = StreamController<Map<String, dynamic>?>();

  @override
  Stream<Map<String, dynamic>?> live() => liveBatches.stream;

  @override
  Future<void> close() async => closed = true;
}

Map<String, dynamic> _json(String s) => jsonDecode(s) as Map<String, dynamic>;

/// What the functions return on the fixture of
/// supabase/test/crashlytics_dashboard_test.sql, in their shapes.
Map<String, Object> fixtures() => {
  'overview': _json(
    '''{
    "crash_free_users": {"total": 3, "crash_free": 1, "rate": 0.333333},
    "crash_free_sessions": {"total": 6, "crash_free": 4, "rate": 0.666667},
    "engagement_ms": {"per_session": 40000, "per_user": 80000},
    "dau": 2, "wau": 3, "mau": 5, "crashes": 8, "fatal_crashes": 2, "new_issues": 2, "regressed_issues": 1,
    "daily": [
      {"day": "2026-03-01", "active_users": 2, "users": 2, "crash_free_users": 1, "sessions": 2, "crash_free_sessions": 1, "crashes": 2},
      {"day": "2026-03-02", "active_users": 2, "users": 2, "crash_free_users": 2, "sessions": 2, "crash_free_sessions": 2, "crashes": 5},
      {"day": "2026-03-03", "active_users": 2, "users": 2, "crash_free_users": 1, "sessions": 2, "crash_free_sessions": 1, "crashes": 1}
    ],
    "countries": [
      {"country": "US", "users": 2, "crash_free_users": 0, "sessions": 5},
      {"country": "BR", "users": 1, "crash_free_users": 1, "sessions": 1}
    ],
    "key_events": [{"name": "purchase", "events": 4, "users": 3, "rate": 1.000000}]}''',
  ),
  'issues': _json(
    '''{"total": 3, "issues": [
    $_issueTwo,
    {"id": 1, "fingerprint": "${'1' * 64}", "title": "cart.dart - CartPage.build",
     "subtitle": "StateError: Bad state: No element", "kind": "dart", "fatal": true, "status": "open",
     "first_seen_at": "2026-03-01T10:30:00+00:00", "last_seen_at": "2026-03-03T08:10:00+00:00",
     "first_version": "1.4.0", "last_version": "1.4.0", "crash_count": 3, "closed_at": null, "notes": null,
     "crashes": 3, "users": 2},
    {"id": 3, "fingerprint": "${'3' * 64}", "title": "api.dart - Api.load", "subtitle": null, "kind": "dart",
     "fatal": false, "status": "regressed", "first_seen_at": "2026-02-15T10:00:00+00:00",
     "last_seen_at": "2026-03-01T11:30:00+00:00", "first_version": "1.3.0", "last_version": "1.4.0",
     "crash_count": 2, "closed_at": "2026-03-01T00:00:00+00:00", "notes": null, "crashes": 1, "users": 1}]}''',
  ),
  'issue': _json('''{
    "issue": {"id": 1, "fingerprint": "${'1' * 64}", "title": "cart.dart - CartPage.build",
      "subtitle": "StateError: Bad state: No element", "kind": "dart", "fatal": true, "status": "open",
      "first_seen_at": "2026-03-01T10:30:00+00:00", "last_seen_at": "2026-03-03T08:10:00+00:00",
      "first_version": "1.4.0", "last_version": "1.4.0", "crash_count": 3, "closed_at": null, "notes": null},
    "crashes": 3, "users": 2,
    "daily": [{"day": "2026-03-01", "crashes": 1}, {"day": "2026-03-02", "crashes": 1}, {"day": "2026-03-03", "crashes": 1}],
    "versions": [{"value": "1.4.0", "crashes": 3}],
    "devices": [{"value": "Pixel 8", "crashes": 2}, {"value": "Pixel 7", "crashes": 1}],
    "os_versions": [{"value": "15 (API 35)", "crashes": 2}, {"value": "14 (API 34)", "crashes": 1}],
    "platforms": [{"value": "android", "crashes": 3}],
    "crash": {"id": "k2", "issue_id": 1, "install_id": "install-b", "session_id": "s5", "user_id": "u-42",
      "fatal": true, "kind": "dart", "exception_type": "StateError", "message": "Bad state: No element",
      "reason": "while loading the cart", "stack_trace": "#0 obfuscated frame", "frames": [],
      "fingerprint": "${'1' * 64}", "title": "cart.dart - CartPage.build",
      "subtitle": "StateError: Bad state: No element", "obfuscated": true, "build_id": "c0ffee",
      "keys": {"screen": "cart"}, "logs": [{"at": "2026-03-03T08:09:00Z", "message": "tapped checkout"}],
      "symbolicated_stack_trace": "#0 CartPage.build (package:shop/cart.dart:42:7)",
      "app_version": "1.4.0", "app_build": "37", "platform": "android", "os_version": "14 (API 34)",
      "model": "Pixel 7", "occurred_at": "2026-03-03T08:10:00+00:00", "received_at": "2026-03-03T08:11:00+00:00"},
    "github_repo": null}'''),
  'issue_crashes': _json('''{"total": 3, "crashes": [
    {"id": "k2", "occurred_at": "2026-03-03T08:10:00+00:00", "fatal": true, "kind": "dart",
     "exception_type": "StateError", "message": "Bad state: No element", "app_version": "1.4.0", "app_build": "37",
     "platform": "android", "os_version": "14 (API 34)", "model": "Pixel 7", "install_id": "install-b",
     "session_id": "s5", "user_id": null, "symbolicated": true},
    {"id": "k3", "occurred_at": "2026-03-02T09:30:00+00:00", "fatal": false, "kind": "dart",
     "exception_type": "RangeError", "message": "Index out of range", "app_version": "1.4.0", "app_build": "37",
     "platform": "android", "os_version": "15 (API 35)", "model": "Pixel 8", "install_id": "install-a",
     "session_id": "s2", "user_id": null, "symbolicated": false}]}'''),
  'set_issue': _json(_issueTwo),
  'settings': _json('''{"retention_days": 90, "max_calls_per_minute": 60,
    "source_url_template": "https://github.com/acme/shop/blob/v{version}/lib/{path}#L{line}",
    "live_enabled": true}'''),
  'alert_targets': _json(
    '''{
    "pg_net": true, "threshold_job": true, "dashboard_url": "https://example.com/", "max_alerts_per_hour": 30,
    "capped": 0,
    "targets": [{"id": 1, "name": "mobile team", "kind": "slack", "url": "https://hooks.slack.com/…x9Zk",
                 "has_headers": false, "events": ["new", "regressed"], "fatal_only": false, "enabled": true},
                {"id": 2, "name": "mail", "kind": "webhook", "url": "https://ci.acme.dev/…mail",
                 "has_headers": true, "events": ["new"], "fatal_only": true, "enabled": false}],
    "alerts": [{"id": 7, "issue_id": 1, "title": "cart.dart - CartPage.build", "target": "mobile team", "event": "new",
                "status": "sent", "created_at": "2026-03-01T10:30:00+00:00", "status_code": 200, "error_msg": null}]}''',
  ),
  'events': _json(
    '''{"events": 7, "users": 3,
    "daily": [{"day": "2026-03-01", "events": 2, "users": 2}, {"day": "2026-03-02", "events": 3, "users": 2},
              {"day": "2026-03-03", "events": 2, "users": 2}],
    "total": 2, "names": [{"name": "purchase", "events": 4, "users": 3, "key_event": true},
                           {"name": "screen_view", "events": 3, "users": 3, "key_event": false}]}''',
  ),
  'set_key_event': _json('{"key_events": ["purchase", "screen_view"]}'),
  'event': _json(
    '''{"name": "purchase", "events": 4, "users": 3,
    "daily": [{"day": "2026-03-01", "events": 2, "users": 2}, {"day": "2026-03-02", "events": 2, "users": 2},
              {"day": "2026-03-03", "events": 0, "users": 0}],
    "params": [{"key": "currency", "events": 4, "values": [{"value": "BRL", "events": 3}, {"value": "USD", "events": 1}]},
               {"key": "value", "events": 4, "values": [{"value": 10, "events": 2}, {"value": 20, "events": 1}]},
               {"key": "first", "events": 1, "values": [{"value": true, "events": 1}]}]}''',
  ),
  'user_properties': _json('''{"users": 3, "properties": [
    {"name": "plan", "users": 3, "values": [{"value": "pro", "users": 2}, {"value": "free", "users": 1}]},
    {"name": "level", "users": 1, "values": [{"value": "3", "users": 1}]}]}'''),
  'performance': _json(
    '''{"total": 3, "traces": [
    {"kind": "http", "name": "GET api.example.com/items/*", "count": 5, "p50": 300.000, "p90": 460.000, "p95": 480.000,
     "errors": 2, "frames_total": null, "frames_slow": null, "frames_frozen": null},
    {"kind": "screen", "name": "/cart", "count": 2, "p50": 2000.000, "p90": 2800.000, "p95": 2900.000,
     "errors": null, "frames_total": 240, "frames_slow": 12, "frames_frozen": 1},
    {"kind": "app_start", "name": "cold_start", "count": 1, "p50": 800.000, "p90": 800.000, "p95": 800.000,
     "errors": null, "frames_total": null, "frames_slow": null, "frames_frozen": null}]}''',
  ),
  'trace': _json(
    '''{"kind": "http", "name": "GET api.example.com/items/*", "count": 5,
    "p50": 300.000, "p90": 460.000, "p95": 480.000,
    "daily": [{"day": "2026-03-01", "count": 2, "p50": 200.000, "p90": 280.000, "p95": 290.000},
              {"day": "2026-03-02", "count": 0, "p50": null, "p90": null, "p95": null},
              {"day": "2026-03-03", "count": 1, "p50": 500.000, "p90": 500.000, "p95": 500.000}],
    "versions": [{"value": "1.4.0", "count": 4, "p50": 250.000, "p90": 440.000, "p95": 470.000},
                 {"value": "1.5.0", "count": 1, "p50": 400.000, "p90": 400.000, "p95": 400.000}],
    "attributes": [{"key": "status", "count": 5, "values": [{"value": "200", "count": 3}, {"value": "0", "count": 1},
                                                           {"value": "404", "count": 1}]}],
    "metrics": [{"key": "response_bytes", "count": 4, "sum": 11000, "p50": 2500.000, "p90": 4400.000, "p95": 4700.000},
                {"key": "request_bytes", "count": 4, "sum": 123456789012345678901, "p50": 0.5, "p90": 1, "p95": 1}]}''',
  ),
};

const _issueTwo =
    '''{"id": 2, "fingerprint": "2222222222222222222222222222222222222222222222222222222222222222",
  "title": "checkout.dart - Checkout.pay", "subtitle": "SocketException: Connection reset", "kind": "dart",
  "fatal": false, "status": "open", "first_seen_at": "2026-03-02T14:05:00+00:00",
  "last_seen_at": "2026-03-02T14:08:00+00:00", "first_version": "1.5.0", "last_version": "1.5.0",
  "crash_count": 4, "closed_at": null, "notes": null, "crashes": 4, "users": 1}''';
