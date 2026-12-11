# Changelog

## 0.1.0 - Unreleased

### Security

- `crashlytics_ingest` measures a batch as the jsonb Postgres stores, never as its text, so a small anon call can no longer make the database print numbers into gigabytes of text (#28, #36).

### New features

- Package scaffold: a Flutter plugin for Android and iOS, with Dart-only capture on the web, macOS, Windows and Linux; CI, release and repository files (#2, #19).
- Database: `supabase/crashlytics.sql` with the tables, `crashlytics_ingest` (validation, rate limit per install, idempotent items), issue grouping with regressions, `crashlytics_symbolicate`, `crashlytics_prune` with pg_cron, and row level security with no policies (#3, #14).
- Client core: `SupabaseCrashlytics.initialize(client, options:)`, the install and session ids, a queue in shared_preferences that survives restarts, batched uploads with backoff and `retry_after_s`, consent per kind, device and app info, the native bridge, and `FakeCrashlyticsBackend` in `package:supabase_crashlytics/testing.dart` (#4, #19).
- Crash reporting: the `FirebaseCrashlytics` API (`recordError`, `recordFlutterError`, `log`, `setCustomKey`, `setUserIdentifier`, unsent reports), the Dart and Flutter error handlers, `runGuarded`, fingerprints of your own frames, and native reports read at launch (#5, #18, #25).
- Android native crashes: uncaught JVM exceptions, fatal signals from native code (written by an async-signal-safe handler and passed on so the system tombstone still happens) and, on Android 11+, ANRs read at the next launch (#6, #16, #26).
- iOS native crashes: NSExceptions and fatal signals, written to report files and sent at the next launch, with the loaded modules for symbolication (#7, #15, #22).
- Analytics: `SupabaseAnalytics` with events, user properties, the user id, default parameters, sessions, the automatic `first_open`, `session_start` and `app_update`, and `SupabaseCrashlyticsObserver` for `screen_view` (#8, #37).
- Performance: `SupabasePerformance` with custom traces, HTTP metrics and `CrashlyticsHttpClient`, slow and frozen frames per screen, app start from `markAppStart()`, and session sampling (#9, #30).
- `dart run supabase_crashlytics:symbolize`: readable traces and regrouping for obfuscated Dart, R8, NDK and dSYM crashes (#10, #38).
- Dashboard: the `crashlytics_dash_*` functions and Studio views, and a Flutter web app for crashes, analytics and performance, with a connect check, Google and GitHub sign-in and admins only (#11, #17, #24, #44).
- Example app with a button for every crash kind, and an Android end-to-end workflow that crashes it natively and checks that the crash is queued at the next launch (#12, #29).

### Fixes

- The client replaces text jsonb refuses before sending, drops calls refused with `22P02` or `22P05`, halves calls that hit the statement timeout, and starts a new session on `resetAnalyticsData` (#21).
- The database reads item times faster and with ASCII digits only, locks rows in one order in ingest, prune and symbolicate, prunes old installs, and limits more crash fields (#23).
- Crashes keep the app package, so the symbolize command groups them as the app did (#27, #36).
- A call that takes over 10 seconds is sent again in two halves, so a slow link drains the queue (#31, #39).
- An error recorded without a stack gets the caller's stack, not the package's own frames (#32, #40).
- On the web, each field of `version.json` is read on its own, so a missing build number no longer hides the version (#33, #41).
- No app start trace for a launch that went to the background before its first frame (#34, #42).
- Crash fields with U+0000 near the byte limit are cut to the size they are sent at (#35, #40).
- The dashboard checks the project when connecting, so a wrong URL fails there with a clear message (#43, #44), and says a project may be paused (#46).
- Closing a dialog after a page opened from it reports the screen underneath (#48, #62).
- `resetAnalyticsData` says what it unlinks: the user id stays until `setUserId(id: null)` (#49, #62).
- The session item is recorded before every flush instead of once a minute, so an idle open app makes no calls (#50, #62).
- At most 23 default event parameters, so the automatic events are never dropped (#51, #62).
- `first_open_done` and `last_app_version` are stored only once their event is queued (#53, #62).
- The dashboard labels the y axis of a flat chart (#52, #55).
- The dashboard says what to do when a sign-in link is opened in another browser (#58).
- The dashboard fits phones, with the pages in a bottom bar below 600 px (#71, #91).
- The dashboard is readable by screen readers from the start, and lets password managers save the sign-in (#72, #91).
- Symbolicate regresses a closed issue when it moves a crash from after the fix into it (#56, #60).
- A running send leaves out the items dropped meanwhile by turning a kind off, `deleteUnsentReports` or `resetAnalyticsData` (#57, #101).
- `FakeCrashlyticsBackend.flush()` sends at once after an offline call instead of waiting for the backoff (#59, #101).

### Documentation

- README with the dashboard banner, tour and screenshots (#45).
- Guides for getting started, crash reporting, native crashes, analytics, performance, the dashboard and its SQL, the database, security, privacy, limits and coming from Firebase (#12, #103).
