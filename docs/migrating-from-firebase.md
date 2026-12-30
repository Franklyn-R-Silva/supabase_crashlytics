# Coming from Firebase

The API follows FlutterFire's: most calls keep their names, and the classes
are renamed. What moves is where the data lives: from Firebase to tables in
your Supabase Postgres, which you can query with SQL.

| FlutterFire | supabase_crashlytics |
| --- | --- |
| `Firebase.initializeApp()` and three packages | `await SupabaseCrashlytics.initialize(Supabase.instance.client)`, one package |
| `FirebaseCrashlytics.instance` | `SupabaseCrashlytics.instance` |
| `FirebaseAnalytics.instance` | `SupabaseAnalytics.instance` |
| `FirebasePerformance.instance` | `SupabasePerformance.instance` |

The three `instance` getters throw a `StateError` until `initialize` has
completed, so await it before `runApp`.

## Crashlytics

| `firebase_crashlytics` | `supabase_crashlytics` |
| --- | --- |
| `FlutterError.onError = FirebaseCrashlytics.instance.recordFlutterFatalError;` and `PlatformDispatcher.instance.onError = ...` in `main` | Nothing: `catchErrors: true` (the default) installs both, and an isolate error listener ([what is caught](crash-reporting.md#what-is-caught-automatically)). Flutter framework errors are recorded as non-fatal; install your own handlers with `catchErrors: false` to change that. |
| `runZonedGuarded(..., FirebaseCrashlytics.instance.recordError)` | `SupabaseCrashlytics.runGuarded(...)` |
| `recordError(exception, stack, reason: ..., information: ..., fatal: ...)` | The same |
| `recordError(..., printDetails: true)` | The same; `CrashlyticsOptions(debugPrintReports: true)` also prints every queued item and every answer of the server |
| `recordFlutterError(details)` | The same |
| `recordFlutterFatalError(details)` | The same |
| `log(message)` | The same; the last 64 lines are kept |
| `setCustomKey(key, value)` | The same; at most 64 keys |
| `setUserIdentifier(identifier)` | The same. It also sets the analytics user id: they are one value here |
| `setCrashlyticsCollectionEnabled(enabled)` | The same; the choice is kept on the device |
| `isCrashlyticsCollectionEnabled` | The same |
| `checkForUnsentReports()` | The same |
| `sendUnsentReports()` | The same |
| `deleteUnsentReports()` | The same |
| `didCrashOnPreviousExecution()` | The same: a fatal Dart crash of the previous run, or a native crash or ANR read at this launch |
| `crash()` | The same name. It throws a Dart `StateError`, where Firebase crashes natively; the [example app](https://github.com/Franklyn-R-Silva/supabase_crashlytics/tree/main/example) has a button for each native crash |
| Symbol upload in the build (the Crashlytics Gradle plugin, the Xcode run script, `firebase crashlytics:symbols:upload`) | `dart run supabase_crashlytics:symbolize` after the crashes arrive, with your debug files ([symbolication](symbolication.md)) |
| Close, mute and regressed issues in the console | The same statuses in the dashboard |
| Crash-free users and sessions | The dashboard's overview, or the view `crashlytics_crash_free_daily` |

## Analytics

| `firebase_analytics` | `supabase_crashlytics` |
| --- | --- |
| `logEvent(name: ..., parameters: ...)` | The same. Booleans are allowed as values too. A bad event throws an `ArgumentError` in debug builds ([rules](analytics.md#events)) |
| `logScreenView(screenName: ..., screenClass: ...)` | The same |
| `FirebaseAnalyticsObserver(analytics: ...)` | `SupabaseCrashlyticsObserver()`. It also records [screen rendering traces](performance.md#screen-rendering) |
| `setUserId(id: ...)` | The same. Shared with `setUserIdentifier` |
| `setUserProperty(name: ..., value: ...)` | The same: names up to 24 characters, values up to 36 |
| `setDefaultEventParameters(parameters)` | The same |
| `setAnalyticsCollectionEnabled(enabled)` | The same; the choice is kept on the device |
| `resetAnalyticsData()` | The same: a new install id, and the queued analytics dropped. The user id stays until `setUserId(id: null)` |
| `setSessionTimeoutDuration(duration)` | `CrashlyticsOptions(sessionTimeout: duration)` on `initialize` |
| `logLogin`, `logSignUp`, `logPurchase`, `logAddToCart`, `logAppOpen` and the other `log...` helpers | `logEvent` with the same event and parameter names, such as `logEvent(name: 'login', parameters: {'method': 'email'})`. Reports keep working if the names match |
| Key events (conversions) marked in the console | The star of an event on the dashboard's Analytics page ([key events](dashboard.md#key-events)) |
| Average engagement time | The dashboard's overview, per session and per user ([sessions](analytics.md#sessions)) |
| DebugView | The dashboard's [Live page](dashboard.md#live-view), filtered by install id, with `CrashlyticsOptions(debugView: true)` on the test device. `debugPrintReports: true` prints what the app sends |
| Realtime report | The [Live page](dashboard.md#live-view) lists the items as they arrive, without counts |
| Automatic `first_open`, `session_start`, `app_update`, `screen_view` | The same four, with the same names |

## Performance

| `firebase_performance` | `supabase_crashlytics` |
| --- | --- |
| `newTrace(name)` | The same |
| `Trace`: `start()`, `stop()` | The same |
| `Trace`: `putAttribute`, `removeAttribute`, `getAttribute`, `getAttributes` | The same; up to 16 attributes, where Firebase allows 5 |
| `Trace`: `incrementMetric`, `setMetric`, `getMetric` | The same |
| `newHttpMetric(url, HttpMethod.Get)` | `newHttpMetric(url, 'GET')` |
| `HttpMetric`: `start()`, `stop()`, `httpResponseCode`, `requestPayloadSize`, `responsePayloadSize`, `responseContentType`, `putAttribute`, `removeAttribute`, `getAttribute`, `getAttributes` | The same; up to 10 attributes of yours |
| `setPerformanceCollectionEnabled(enabled)`, `isPerformanceCollectionEnabled()` | The same; the choice is kept on the device |
| Automatic network traces | `CrashlyticsHttpClient(http.Client())` passed to `Supabase.initialize(httpClient: ...)` measures every Dart request through `package:http`, which Firebase does not see ([HTTP metrics](performance.md#http-metrics)) |
| Automatic `_app_start` | `app_start` trace `cold_start`, from `markAppStart()` to the first frame. It starts later than Firebase's, so it is shorter ([app start](performance.md#app-start)) |
| Automatic screen traces of activities and view controllers | One `screen` trace per named route, with slow and frozen frames |
| Sampling set in the console | `CrashlyticsOptions(performanceSampleRate: ...)` |

## Not supported

| Firebase feature | Why, and what to do instead |
| --- | --- |
| BigQuery export | Not needed: the data is already in your Postgres. Query it with SQL ([dashboard SQL](dashboard-sql.md)). |
| Audiences, funnels, cohorts, explorations, predictive metrics | Out of scope for this package. They are SQL queries over `crashlytics_events`. |
| Remote Config and A/B Testing linking (audiences or analytics conditions in Remote Config) | No link between the two. supabase_remote_config has its own rollouts; join its exposures with `crashlytics_events` in SQL. |
| `setConsent` (Google consent mode), Google Ads conversions, on-device conversion measurement | Advertising features. Use the collection switches for consent. |
| `getAppInstanceId()`, `getSessionId()` | Not public in this version. The ids are on every row in the database. |
| Automatic tracing of `dart:io` `HttpClient`, Dio, and native network code (OkHttp, `URLSession`) | Only `package:http` through `CrashlyticsHttpClient` is automatic. Measure other requests with [`newHttpMetric`](performance.md#manual-with-newhttpmetric). |
| `_app_in_foreground` and `_app_in_background` traces | Sessions cover how often and how long the app is used. |
| iOS hangs (MetricKit) | Not in this version. Android ANRs are reported. |
| Analytics events attached to crashes as breadcrumbs | Not automatic. Use `log`, or join events and crashes on `session_id` ([SQL](analytics.md#sessions)). |
| Crashlytics alerts (new issue, regression, velocity) by email, Slack or Jira | [Alerts](dashboard.md#alerts) for new and regressed issues and crash velocity to Slack, Discord or any HTTPS endpoint, also for web apps; email through an Edge Function. No trending alerts, and no Jira. |
| Performance Monitoring threshold alerts | [Rules in SQL](dashboard.md#thresholds) on the p50, p90 or p95 of a trace over the last hour. |
| Automatic demographics and location | The [country](database.md#countries) of each install only: from the request's IP once you load a country database, from the device's locale before that. |
| Symbol upload at build time | Symbolication runs after the crash arrives ([symbolication](symbolication.md)). |

## Switching

Keep both for one release. You compare the numbers before you lose
anything, and users still on the old release keep reporting to Firebase.

1. **Set up the database.** Run `supabase/crashlytics.sql` and add yourself
   as an admin ([getting started](getting-started.md#database-setup)).

2. **Add the package next to Firebase.** Initialize both. Both want
   `FlutterError.onError` and `PlatformDispatcher.instance.onError`, so for
   this release turn `catchErrors` off and feed both from your own handlers:

   ```dart
   Future<void> main() async {
     SupabaseCrashlytics.markAppStart();
     WidgetsFlutterBinding.ensureInitialized();
     await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
     await Supabase.initialize(
       url: 'https://<project-ref>.supabase.co',
       publishableKey: '<publishable-key>',
       httpClient: CrashlyticsHttpClient(http.Client()),
     );
     await SupabaseCrashlytics.initialize(
       Supabase.instance.client,
       options: const CrashlyticsOptions(catchErrors: false),
     );

     FlutterError.onError = (details) {
       FirebaseCrashlytics.instance.recordFlutterFatalError(details);
       SupabaseCrashlytics.instance.recordFlutterError(details);
     };
     PlatformDispatcher.instance.onError = (error, stack) {
       FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
       SupabaseCrashlytics.instance.recordError(error, stack, fatal: true);
       return true;
     };

     runApp(const MyApp());
   }
   ```

   Put both observers in `navigatorObservers`. Native crash handlers of both
   packages pass each crash on to the handler installed before them, so both
   receive native crashes. Check that on a test build: crash it natively,
   open it again, and look in both consoles.

3. **Call both where you log.** A small wrapper of your own keeps this to one
   place:

   ```dart
   void logEvent(String name, [Map<String, Object>? parameters]) {
     FirebaseAnalytics.instance.logEvent(name: name, parameters: parameters);
     SupabaseAnalytics.instance.logEvent(name: name, parameters: parameters);
   }
   ```

   Check your event names against the [rules](analytics.md#events). Most
   Firebase names already pass.

4. **Ship it and compare.** After a few days, compare crash counts,
   crash-free users and event counts in both. Expect small differences:
   this package counts installs as users, and records Flutter errors as
   non-fatal.

5. **Remove Firebase.** In the next release:
   - Remove `firebase_core`, `firebase_crashlytics`, `firebase_analytics` and
     `firebase_performance` from `pubspec.yaml`, and `Firebase.initializeApp`
     and `firebase_options.dart`.
   - Remove `google-services.json`, `GoogleService-Info.plist`, and the
     `com.google.gms.google-services`, `com.google.firebase.crashlytics` and
     `com.google.firebase.firebase-perf` Gradle plugins.
   - Remove the Crashlytics run script from the Xcode build phases.
   - Remove your handlers from step 2 and the `catchErrors: false`, so the
     package installs its own.
   - Move symbol upload to the [symbolize command](symbolication.md) in your
     CI.

Data already in Firebase stays there. Nothing is copied: issues start
fresh, and the first days of the new dashboard show only what the new
release sent.
