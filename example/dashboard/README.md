# supabase_crashlytics dashboard

A Flutter web app that shows what supabase_crashlytics collected, through the
`crashlytics_dash_*` functions of `supabase/crashlytics.sql`
([contract](../../docs/contract.md#9-dashboard)). It is deployed to GitHub
Pages from `main`: https://franklyn-r-silva.github.io/supabase_crashlytics/.

- **Overview**: crash-free users and sessions, active users (1, 7 and 30 days),
  the average engagement time per session and per user, crashes, new and
  regressed issues, each key event with its conversion rate, charts per day,
  and users, sessions and crash-free users per country.
- **Crashes**: issues by crashes or users, by status, searched by title,
  exception type or file; an issue's versions, devices and OS versions, its
  crashes with the symbolicated trace when there is one, its frames linked to
  the source, keys and logs, and its status and notes. With a repository set
  (`update crashlytics_settings set github_repo = 'owner/name';`), an issue
  opens a GitHub issue prefilled with its title, versions, counts and the top
  of its trace; review it before you submit, the repository may be public.
- **Analytics**: events per day and by name, each event's parameters, the star
  that marks one as a [key event](../../docs/dashboard.md#key-events), and the
  user properties of the users with a session in the range.
- **Performance**: app start, HTTP requests, screens and custom traces with
  p50, p90 and p95, HTTP errors and slow frames; per trace, per day, version,
  attribute and metric.
- **Live**: the items as they arrive while the page is open, all or of one
  install, through Supabase Realtime
  ([live view](../../docs/dashboard.md#live-view)).
- **Settings**: the address in your repository that frames link to
  ([source links](../../docs/dashboard.md#source-links)), and where new and
  regressed issues, crash velocity and slow traces are sent
  ([alerts](../../docs/dashboard.md#alerts)).

Every page but Live and Settings reads the same range (whole UTC days, at most
400) and the same platform and app version filters. Long ranges are slower on
big projects.

## Using it

1. Run `supabase/crashlytics.sql` in the project.
2. Open the dashboard and enter the project URL (`https://<project-ref>.supabase.co`,
   not the address of the Supabase dashboard) and anon key (Project Settings
   › API). They are kept in this browser only.
3. Sign in with e-mail and password, with a link sent by e-mail, or with
   Google or GitHub when the project has them on (Authentication › Sign In /
   Providers; the dashboard shows only the ones on). For the link and the
   providers, add the dashboard's address to Authentication › URL
   Configuration › Redirect URLs. The link signs in existing users only; a
   provider creates the user when the project allows sign-ups, and that user
   sees nothing until added as an admin.
4. The first time, the dashboard shows the SQL that makes you an admin:

   ```sql
   insert into crashlytics_admins (user_id) values ('<your auth.users id>');
   ```

Only the users in `crashlytics_admins` see any data; the functions refuse
everyone else.

## Working on it

```sh
flutter test
flutter run -d chrome
flutter build web --release --base-href /supabase_crashlytics/
```

The widget tests run every page against a fake backend (`test/fake_backend.dart`)
that answers in the shapes the SQL functions return.
