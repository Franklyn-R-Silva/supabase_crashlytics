# Dashboard

A Flutter web app that shows what the package collected: crashes and issues,
analytics and performance. It is hosted on GitHub Pages at
[franklyn-r-silva.github.io/supabase_crashlytics](https://franklyn-r-silva.github.io/supabase_crashlytics/)
and works with any Supabase project that ran `supabase/crashlytics.sql`. Its
source is [`example/dashboard/`](https://github.com/Franklyn-R-Silva/supabase_crashlytics/tree/main/example/dashboard).

It reads only through the `crashlytics_dash_*` functions
([Dashboard SQL](dashboard-sql.md)) and the topic of the
[live view](#live-view), which answer only the signed-in users in
`crashlytics_admins`. Anyone can open the page; nobody but your admins sees
your data.

## Open it

1. Run `supabase/crashlytics.sql` in the project
   ([Getting started](getting-started.md#database-setup)).
2. Open the dashboard and enter the project URL and the anon (publishable)
   key, from Project Settings, API. They are kept in this browser only. Never
   enter the service role key. Connect checks them at once: a wrong URL, or a
   paused project, shows "Could not reach a Supabase project at that URL…",
   and a wrong key "The project refused the key…", on the Connect page.
3. Sign in with an email and password, or with a link sent by email, or with
   Google or GitHub, whose buttons show when the project has them on. For the
   link and the providers, add the dashboard's address to Authentication,
   URL Configuration, Redirect URLs. There is no sign-up: the password and the
   link sign in existing users only (the link is sent with
   `shouldCreateUser: false`), so create the user in Authentication, Users
   first. Google and GitHub create the user when the project allows sign-ups.
4. The first time, the dashboard shows the SQL that makes you an admin. Run it
   in the SQL editor:

   ```sql
   insert into crashlytics_admins (user_id) values ('<your auth.users id>');
   ```

   More on admins in [Database](database.md#dashboard-admins).

## The pages

| Page | What it shows |
|---|---|
| Overview | Crash-free users and sessions, active users over 1, 7 and 30 days, the average [engagement time](analytics.md#sessions) per session and per user, crashes, new and regressed issues, the [key events](#key-events), charts per day, and users, sessions and crash-free users per [country](database.md#countries). |
| Crashes | Issues by crashes or by users, filtered by status and searched by title, exception type or file. An issue's versions, devices and OS versions; its crashes, each with its stack trace as frames, [linked to your source](#source-links), or as raw text (the symbolicated one when there is one), custom keys and logs; its status and notes. |
| Analytics | Events per day and by name, each event's parameters and their values, the star that marks a [key event](#key-events), and the user properties of the users with a session in the range. |
| Performance | App start, HTTP requests, screens and custom traces with their p50, p90 and p95, HTTP errors and slow and frozen frames; for each trace, per day, app version, attribute and metric. |
| Live | The items as they arrive, while the page is open: [Live view](#live-view). |
| Settings | Where the frames of a crash link to: [Source links](#source-links). Where [alerts](#alerts) are sent, and the latest ones. |

Every page but Live and Settings reads the same range, whole UTC days and at
most 400 of them, and the same platform and app version filters. What each number
counts exactly is in [Dashboard SQL](dashboard-sql.md). "Users" are installs,
and active users are installs with a session in the window, so installs with
analytics off are not counted ([Analytics](analytics.md#consent)).

Sessions of app versions that do not send the engagement time count as 0, so
its averages are too low until users update: filter by a version that sends
it. They show `—` when there is none at all.

Closing an issue in the Crashes page marks it fixed: a crash that happened
after that reopens it as `regressed`. Muting it keeps it quiet whatever
arrives.

## Source links

Set the address of a line in your repository on the Settings page, and each
frame of your app's own Dart code in a crash links to it, in a new tab. It is
shared by every admin, works with any host, and needs no token: your browser
opens the page, with the access it already has.

```
https://github.com/acme/shop/blob/v{version}/lib/{path}#L{line}
```

| Placeholder | What it is | Example |
|---|---|---|
| `{version}` | The version of the app that crashed | `1.4.0` |
| `{build}` | Its build number | `37` |
| `{revision}` | The commit it was built from, when the app sets [`sourceRevision`](crash-reporting.md#the-commit-of-a-build) | `9fceb02d…` |
| `{package}` | The frame's Dart package | `shop` |
| `{path}` | The frame's file inside `lib/` of its package. Required. | `src/cart_page.dart` |
| `{line}` | The frame's line. Required. | `58` |

- `{version}` points at the code that crashed only when every release has a
  tag. `{revision}` is always exact.
- A monorepo: `https://github.com/acme/apps/blob/v{version}/packages/{package}/lib/{path}#L{line}`.
- GitLab: `https://gitlab.com/acme/shop/-/blob/v{version}/lib/{path}#L{line}`.
  Bitbucket: `https://bitbucket.org/acme/shop/src/v{version}/lib/{path}#lines-{line}`.

The other frames stay plain text: Flutter's and other packages', native ones,
and those of an obfuscated crash until it is
[symbolicated](symbolication.md). So does every frame of a crash without a
value for a placeholder, such as `{revision}` for a version that did not set
it.

## Key events

A purchase or a sign-up matters more than a button tap. The star next to an
event on the Analytics page marks it as a key event, for every admin, and
**List key events only** lists just those. The Overview then shows each one:
its conversion rate (the share of the active users in the range who had it),
how many there were, and of how many users.

The mark only changes what the dashboard shows: it also counts the events sent
before it, and unmarking deletes nothing.

## Live view

The Live page shows what the database stores as it arrives, newest first: each
item's kind, its name (of the event, the exception type or the trace), an
event's parameters, the install, the platform, the app version and the time. It
is off until you turn it on in the SQL editor:

```sql
update public.crashlytics_settings set live_enabled = true;
```

To follow one test device, as with Firebase's DebugView:

1. Start the app with the debug view on:

   ```dart
   options: const CrashlyticsOptions(debugView: kDebugMode),
   ```

   It then sends every item right away, not within 30 seconds, and prints its
   install id: `supabase_crashlytics: install id 8f1c…`.
2. Open the Live page and paste the id into **Install id**.

**Pause** freezes the list to read it; what arrives meanwhile shows when you
resume. The page keeps the latest 500 items, or with an install id the latest
500 of that install, and starts empty each time you open it. What is sent while
the page is not connected does not show there, but it is stored.

What to know:

- **Turn it off when you are done**, with `live_enabled = false`. While it is on,
  every ingest call of every install sends a Supabase Realtime message, whether
  the page is open or not, and each counts against the
  [Realtime quota](https://supabase.com/docs/guides/realtime/limits) of your
  plan, as does each one an open page receives.
- Supabase keeps each message in `realtime.messages` for 3 days.
- Only admins can listen ([Security](security.md)). If Realtime was not there
  when you ran `supabase/crashlytics.sql`, run it again: it makes the policies
  that let them in.
- `debugView` is for test devices: an install may call the database 60 times a
  minute ([Limits](limits.md#per-call)), and past that its items wait.

## GitHub issues

Name your repository in the SQL editor, and an issue's page shows **New GitHub
issue**:

```sql
update public.crashlytics_settings set github_repo = 'acme/shop';
```

It opens GitHub's form for a new issue in a new tab, filled in with the
issue's title, versions, counts and the top of its latest trace. It needs no
token: you submit the form as yourself. User ids, install ids, keys and logs
are left out, but read it first: the repository may be public.

## Host it yourself

The hosted page has no backend of its own: it talks to the project you enter,
from your browser. To host a copy, or change it, build it from the
repository:

```sh
cd example/dashboard
flutter build web --release --base-href /supabase_crashlytics/
```

Set `--base-href` to the path you serve it under (`/` at a domain's root),
and serve `build/web/` from any static host. For magic links, add that
address to the Redirect URLs.

## Alerts

A new issue, and a closed one that gets a new crash, can be sent to Slack, to
Discord or to any HTTPS endpoint, for web apps as for mobile ones. So can an
issue that crashes many sessions, and a trace that gets slow:
[Thresholds](#thresholds).

1. Enable `pg_net` in the Supabase dashboard, under Database, Extensions: it
   makes the requests.
2. Create an incoming webhook in
   [Slack](https://docs.slack.dev/messaging/sending-messages-using-incoming-webhooks/)
   or in Discord (Server settings, Integrations, Webhooks).
3. On the Settings page, under Alerts, **Add a target** with its URL, then send
   it a test and look for it in the channel: the page does not say when the
   other side refuses a test.
4. For a link to the issue in each alert, tell the database where your
   dashboard is:

   ```sql
   update public.crashlytics_settings
      set dashboard_url = 'https://franklyn-r-silva.github.io/supabase_crashlytics/';
   ```

   The link opens the issue after sign-in, in the project that browser is
   connected to.

A target can get new issues, regressed ones, only the fatal of those, crash
velocity and slow traces, in any mix.
In SQL instead of the Settings page:

```sql
insert into public.crashlytics_alert_targets (name, kind, url, fatal_only)
values ('mobile team', 'slack', 'https://hooks.slack.com/services/...', true);
```

What to know:

- **Once per issue, not per crash.** The first crash of an issue alerts; the
  next ones do not, unless they reach a [threshold](#thresholds). A regression
  alerts again, at most once an hour per target.
  A target of only the fatal issues is alerted at the first fatal crash, also
  when the issue had others before.
- **At most 30 an hour**, to all targets together: anyone with your anon key can
  make new issues ([Security](security.md)). Change it with
  `update public.crashlytics_settings set max_alerts_per_hour = 100;`.
- **Obfuscated builds alert twice.** Once when the crash arrives, with a title
  nobody can read, and once when the symbolize command moves it to its readable
  issue, if that one is new. Each build has fingerprints of its own, so the same
  bug alerts again in the next release. The first alert's link stops working
  when all the crashes of its issue have moved, as that deletes the issue and
  its alerts in the log: open the readable one from the second alert, or from
  the Crashes page.
- **The exception message is in the alert**, and everyone in the channel reads
  it. User ids, install ids, custom keys and logs are not.
- **Sent once.** pg_net does not retry. The Settings page lists the latest
  alerts and what the other side answered; so does
  `select * from public.crashlytics_alerts;`, without the answer.
- **An alert never costs a crash.** When one fails, the crash is stored, and the
  log says `error`.

If you made the triggers that an earlier version of this page had, drop them,
or every issue alerts twice:

```sql
drop trigger if exists crashlytics_issue_new on public.crashlytics_issues;
drop trigger if exists crashlytics_issue_regressed on public.crashlytics_issues;
```

### Thresholds

Every 5 minutes, a pg_cron job looks at the last hour, per app version. If you
enabled pg_cron after running `supabase/crashlytics.sql`, run the file again;
without it, call `select public.crashlytics_threshold_alerts();` from a job of
your own.

**Crash velocity** is on for every new target: an open or regressed issue
alerts when its fatal crashes reach 1% of the sessions of a version that
started at least 100. Change both with:

```sql
update public.crashlytics_settings set velocity_percent = 0.5, velocity_min_sessions = 500;
```

Mute an issue to stop its alerts. Sessions follow analytics consent
([Analytics](analytics.md#consent)): a version with analytics off has too few to
alert.

**Slow traces** alert by your rules, one row each. App start with a p90 above
3 seconds, and an endpoint with a p95 above one:

```sql
insert into public.crashlytics_trace_alerts (kind, name, percentile, threshold_ms)
values ('app_start', 'cold_start', 90, 3000),
       ('http', 'GET api.example.com/items/*', 95, 1000);
```

`kind` (`app_start`, `http`, `screen` or `custom`) and `name` are those the
Performance page shows, and `percentile` is 50, 90 or 95. A version needs 20 of
the traces in the hour; the column `min_count` changes that for a rule. To
change or stop a rule, `update` or `delete` its row: deleting it deletes its
alerts from the log.

An issue or a rule that stays over its threshold alerts again every hour.

A target you added before these existed does not get them until you check them
on the Settings page, or in SQL:

```sql
update public.crashlytics_alert_targets set events = '{new,regressed,velocity,trace}' where kind <> 'webhook';
```

An endpoint of yours has to handle a `trace`, which has
[no issue](contract.md#32-threshold-alerts), first.

### By email

Send the alerts to an Edge Function, which sends the email. This one uses
[Resend](https://supabase.com/docs/guides/functions/examples/send-emails).
`supabase/functions/crashlytics-alert/index.ts`:

```ts
Deno.serve(async (req) => {
  if (req.headers.get("x-alert-secret") !== Deno.env.get("ALERT_SECRET")) {
    return new Response("forbidden", { status: 403 });
  }
  const { event, issue, crash, velocity, trace, url } = await req.json();
  const what = { new: "New issue", regressed: "Regressed issue", velocity: "Crash velocity" };
  // A trace over its threshold has no issue.
  const [subject, text] = trace
    ? [`Slow trace: ${trace.kind} ${trace.name}`,
      `p${trace.percentile} of ${trace.app_version ?? "?"}: ${trace.value_ms} ms, above ${trace.threshold_ms} ms`]
    : [`${what[event]}: ${issue.title}`,
      `${issue.subtitle ?? ""}\n${crash.platform} ${crash.app_version ?? "?"}, crashes: ${issue.crash_count}` +
      (velocity
        ? `\n${velocity.fatal_crashes} fatal crashes in ${velocity.sessions} sessions of the last hour: ` +
          `${velocity.percent}%, the alert is at ${velocity.threshold_percent}%`
        : "")];
  const res = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${Deno.env.get("RESEND_API_KEY")}`,
    },
    body: JSON.stringify({
      from: "Crashes <crashes@your-domain.com>",
      to: ["team@your-domain.com"],
      subject,
      // text, not html: what a crash says is not trusted.
      text: `${text}\n${url ?? ""}`,
    }),
  });
  return new Response(await res.text(), { status: res.status });
});
```

```sh
supabase secrets set ALERT_SECRET=<a long random string> RESEND_API_KEY=<your Resend key>
supabase functions deploy crashlytics-alert --no-verify-jwt
```

`--no-verify-jwt` because the database sends no user token; the secret header
keeps strangers out. Then add a target of the kind **Any HTTPS endpoint** with
the URL `https://<project-ref>.supabase.co/functions/v1/crashlytics-alert` and
the headers `{"x-alert-secret": "<the same random string>"}`. The whole body is
in the [contract](contract.md#31-alerts): the same function can post to Teams,
PagerDuty or Jira.

## What can go wrong

- **"You are not an admin yet".** The signed-in user is not in
  `crashlytics_admins`: run the SQL the page shows, then Check again.
- **"This project's SQL is older than this page".** The hosted page is newer
  than the project's SQL. [Upgrade](database.md#upgrade) it; until then,
  frames show without links, no event can be marked as a key event, the
  Overview has no engagement time, and there are no alerts and no live view.
- **Every page is empty.** The range is before your first data, or the
  platform or version filter matches nothing.
- **No alert arrives.** The Settings page says when `pg_net` is not enabled, and
  under Latest alerts why one was not sent or what the other side answered. A
  test is not listed: if none arrives, check the target's URL and headers.
  Nothing listed: no target is on for that event, or the issue is not new. For
  crash velocity and slow traces, the page also says when no pg_cron job looks
  for them, and this lists the job:
  `select * from cron.job where jobname = 'crashlytics_alerts';`.
- **Nothing arrives on the Live page.** Apps send in batches, within 30
  seconds, unless `debugView` is on. The page says when the live view is off, and
  when Realtime refuses it ("You do not have permissions to read from this
  Channel topic"): run `supabase/crashlytics.sql` again. Keep the page open
  before testing: Realtime can only take messages on a day someone connected.
- **The magic link opens the wrong site.** The dashboard's address is not in
  the project's Redirect URLs.
- **"This sign-in link can't be used here".** The link was opened in another
  browser than the one that asked for it (sent from a computer, opened on a
  phone), or a second time. Open it in the browser where you asked for it, or
  sign in again.
- **Connect fails.** "Could not reach a Supabase project at that URL…": the
  URL is not the Project URL (`https://<project-ref>.supabase.co`), or the
  project is paused. "The project refused the key…": the key is not the
  project's anon or publishable one.
- **The email link does not arrive or fails.** The address is not a user of
  the project: the link never creates one. Create it in Authentication,
  Users.
