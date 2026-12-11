# supabase_crashlytics example

Starts supabase_crashlytics against your project, with a button for each
crash kind the platform has: a Dart error, a Flutter error, a non-fatal
error, and the native ones (a JVM exception and an ANR on Android, an
NSException on iOS, a signal on both). Its two named routes give the screen
views and screen traces names.

Run [`supabase/crashlytics.sql`](../supabase/crashlytics.sql) on your project
first, then:

```sh
flutter run \
  --dart-define=SUPABASE_URL=https://<project>.supabase.co \
  --dart-define=SUPABASE_ANON_KEY=<anon key>
```

Without the defines the app still starts, and what it records stays queued
on the device. A native crash is sent at the next launch.

[`tool/e2e_android.sh`](../tool/e2e_android.sh) crashes this app on an
Android emulator with each native kind and checks that the crash was queued
at the next launch; CI runs it in
[`e2e-android.yaml`](../.github/workflows/e2e-android.yaml).
