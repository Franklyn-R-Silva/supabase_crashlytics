# Changelog

## 0.1.0 - Unreleased

- Package scaffold: a Flutter plugin for Android and iOS, with Dart-only capture on the web, macOS, Windows and Linux; CI, release and repository files (#2).
- Client core: `SupabaseCrashlytics.initialize(client, options:)`, the install and session ids, a queue in shared_preferences that survives restarts, the uploader of `docs/contract.md` section 2.4 (batches, triggers, backoff with jitter, `retry_after_s`), consent per kind, device and app info, the native bridge, and `FakeCrashlyticsBackend` in `package:supabase_crashlytics/testing.dart` (#4).
