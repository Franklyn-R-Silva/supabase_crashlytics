# supabase_crashlytics documentation

The [README](../README.md) is the tour. These pages are the reference: every
call, table, limit and number, and what can go wrong.

| Page | What it covers |
|---|---|
| [Getting started](getting-started.md) | Installing, running the SQL, `main()`, the options, the navigator observer, a test crash, where to see it, tests of your app with `FakeCrashlyticsBackend` |
| [Crash reporting](crash-reporting.md) | What is caught, `recordError`, logs, custom keys, the user, consent and unsent reports, how crashes group into issues, obfuscated builds |
| [Native crashes](native-crashes.md) | JVM exceptions, signals and ANRs on Android, NSExceptions and signals on iOS: how they are caught, where reports wait, what is not caught |
| [Symbolication](symbolication.md) | Readable traces for obfuscated Dart, R8 and native frames with `dart run supabase_crashlytics:symbolize` |
| [Analytics](analytics.md) | Events, automatic events, screen views, the user, user properties, default parameters, consent, sessions |
| [Performance](performance.md) | Custom traces, HTTP metrics, screen rendering, app start, sampling, consent |
| [Dashboard](dashboard.md) | The web app: connecting, admins, the pages, hosting it yourself, alerts |
| [Dashboard SQL](dashboard-sql.md) | Every `crashlytics_dash_*` function and Studio view, and what each number counts |
| [Database](database.md) | Installing, the tables, settings, retention, admins, upgrading, uninstalling |
| [Security model](security.md) | What the anon key can and cannot do, the rate limit, App Check, the service role key |
| [Privacy and consent](privacy.md) | What is collected and never collected, retention, deleting a user's data, store forms |
| [Limits](limits.md) | Every limit, where it is enforced, and what happens past it |
| [Coming from Firebase](migrating-from-firebase.md) | The API side by side, what is not supported, switching one release at a time |
| [Contract](contract.md) | How the client, the native handlers, the database and the dashboard talk to each other |
| [Example app](../example/README.md) | An app with a button for every kind of crash, and how to run it and the end-to-end tests |

Something missing or wrong? [Open an issue](https://github.com/Franklyn-R-Silva/supabase_crashlytics/issues)
— a page that says the wrong thing is a bug like any other.
