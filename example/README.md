# supabase_crashlytics example

Starts supabase_crashlytics against your project. Run
[`supabase/crashlytics.sql`](../supabase/crashlytics.sql) on it first, then:

```sh
flutter run \
  --dart-define=SUPABASE_URL=https://<project>.supabase.co \
  --dart-define=SUPABASE_ANON_KEY=<anon key>
```

Without the defines the app still starts, and what it records stays queued
on the device.
