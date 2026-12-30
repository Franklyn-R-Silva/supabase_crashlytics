# Analytics

`SupabaseAnalytics.instance` has the API of `FirebaseAnalytics`. It throws a
`StateError` until `SupabaseCrashlytics.initialize` has completed
([getting started](getting-started.md)).

## Events

```dart
await SupabaseAnalytics.instance.logEvent(
  name: 'purchase',
  parameters: {'value': 9.9, 'currency': 'BRL', 'first_order': true},
);
```

Each event is stored with the time, the install, the session, the user id,
the app version and the platform. The rules, the same on the device and in
the database:

| What | Rule |
| --- | --- |
| Event name | A letter, then letters, digits or `_`; at most 40 characters. |
| Parameters | At most 25. |
| Parameter name | As an event name. |
| Parameter value | A string of at most 100 characters, a number or a boolean. No `null`, lists or maps. |
| Reserved names | `first_open`, `session_start`, `screen_view` and `app_update` are logged by the package itself; `logEvent` refuses them. |

A bad event throws an `ArgumentError` in a debug build, so you see it while
writing the code. In a release build it is dropped and a line is printed
with `debugPrint`; your app keeps running. The same goes for
`setUserProperty`, `logScreenView` and `setDefaultEventParameters`. With
analytics collection off, nothing is recorded.

Names are case-sensitive: `Purchase` and `purchase` are two events. Pick one
style (`snake_case`, as Firebase) and keep it.

Counts of distinct values matter. A parameter with a few values
(`currency`, `plan`) is easy to report on; an id or a timestamp in a
parameter makes every event unique. Keep those out, and never put personal
data in an event ([privacy](privacy.md)).

## Automatic events

| Event | When | Parameters |
| --- | --- | --- |
| `first_open` | Once per app install, at its first session. `resetAnalyticsData()` does not log it again. | none |
| `session_start` | At the start of each [session](#sessions). | none |
| `app_update` | At the first session after the app's version changed. Not on the first launch, and not when the version cannot be read. | `previous_app_version` |
| `screen_view` | Each time a named screen comes on top, from the observer, or from `logScreenView`. | `screen_name`, `screen_class` |

The automatic events of the session that `initialize` starts (at a cold
start: `first_open`, `app_update` and `session_start`) are recorded before
`initialize` returns, so before the app can set
[default parameters](#default-parameters): they carry none. Those recorded
later carry them: `screen_view`, and the events of a session started after
`sessionTimeout` or when analytics is turned on. With analytics off they
wait: turning it on records the session and the automatic events that are
due at once, so an app that asks for consent first still gets them.

## Screen views

`SupabaseCrashlyticsObserver` is a `NavigatorObserver`. Add it to
`MaterialApp.navigatorObservers`, or to `GoRouter(observers: ...)`
([getting started](getting-started.md#screen-views)). On push, pop, replace
and remove it logs a `screen_view` for the screen that is now on top, with
the route's name as `screen_name` and its runtime type as `screen_class`
(the obfuscated name in an obfuscated build), each cut to 100 characters. It
also tells the performance side which screen is shown, for [screen rendering
traces](performance.md#screen-rendering). Before `initialize` has completed
it records nothing.

Only page routes are screens: opening a dialog, a bottom sheet or a popup
menu changes nothing, and neither does closing it, unless a page opened from
it came and went: then the screen underneath is on top again and is
recorded again. A screen without a name is not recorded, and no
screen is on top while it shows. A `MaterialPageRoute` pushed without
`settings: RouteSettings(name: ...)` has no name. Name the routes you want to
see.

Two parameters change what counts:

```dart
SupabaseCrashlyticsObserver(
  // Which routes are screens. Default: defaultRouteFilter, page routes only.
  routeFilter: (route) => route is PageRoute || route is PopupRoute,
  // A screen's name. Default: defaultNameExtractor, the route's name.
  nameExtractor: (settings) => settings.name?.split('?').first,
)
```

One observer watches one navigator. Observe the one navigator whose routes
are your screens when you can. With nested navigators, such as a go_router
`ShellRoute` inside a `GoRouter`, an observer on each records the screens of
both, but each sees only its own navigator: when a route of the outer one
closes, the screen recorded is the outer route that holds the inner
navigator (the shell), not the screen shown inside it. Log that screen with
`logScreenView` (below) where it matters.

Route names are what reports group by, so keep ids out of them: `/items/:id`,
not `/items/42`. go_router uses the route's `name`, or else its path pattern,
which already does this.

For screens that are not routes, such as tabs or the pages of a `PageView`,
log the view yourself:

```dart
SupabaseAnalytics.instance.logScreenView(
  screenName: 'profile_tab',
  screenClass: 'ProfileTab',
);
```

Each is at most 100 characters and left out when `null`.

## The user

```dart
final analytics = SupabaseAnalytics.instance;

// After sign-in:
await analytics.setUserId(id: Supabase.instance.client.auth.currentUser!.id);

// After sign-out:
await analytics.setUserId();
```

The user id goes on every item recorded from then on; the database keeps it
on sessions, events and crashes. It is the same value as `SupabaseCrashlytics.instance.setUserIdentifier`, at
most 256 characters, and it is kept across launches. Use an id that means
nothing outside your app, not an email. The server stores it as a label and
never trusts it for access; when the app calls signed in, it also stores the
Supabase user of the call ([security](security.md)).

"Users" in the dashboard counts installs: one person on a phone and a tablet
is two.

## User properties

```dart
await SupabaseAnalytics.instance.setUserProperty(name: 'plan', value: 'pro');

// Remove it:
await SupabaseAnalytics.instance.setUserProperty(name: 'plan', value: null);
```

Properties describe the install, not an event: the database keeps the last
value of each one per install. The dashboard shows how many installs have
each value.

| What | Rule |
| --- | --- |
| Name | A letter, then letters, digits or `_`; at most 24 characters. |
| Value | A string of at most 36 characters, or `null` to remove it. |
| Count | At most 25 properties per install. The database skips a 26th name; changing or removing one is always allowed. |

## Default parameters

Parameters added to every event logged after the call, such as an A/B
variant or a build flavor:

```dart
await SupabaseAnalytics.instance.setDefaultEventParameters({
  'flavor': 'beta',
  'variant': 'new_checkout',
});
```

They go on the automatic events recorded after the call too, which leaves
out those of the first session of a launch
([automatic events](#automatic-events)). A parameter of the same name passed
to `logEvent` wins. Defaults count toward the 25 parameters of each event, and there
can be at most 23 of them, so that the automatic events, which add up to 2
parameters of their own, always fit: a 24th throws an `ArgumentError` in a
debug build, and in a release build the call is dropped and the defaults
stay as they were. They last for this run: set them again at every launch.

```dart
// Remove one:
await SupabaseAnalytics.instance.setDefaultEventParameters({'variant': null});
// Remove them all:
await SupabaseAnalytics.instance.setDefaultEventParameters(null);
```

## Consent

```dart
await SupabaseAnalytics.instance.setAnalyticsCollectionEnabled(false);
```

With analytics off nothing of that kind is recorded: no events, no user
properties, no sessions. What was already queued of that kind is dropped.
A send already running leaves them out of its later calls; only a call
already on the wire can still deliver them.
The choice is kept on the device and wins over the
`analyticsCollectionEnabled` option at every later launch. To ask before
collecting anything, start with
`CrashlyticsOptions(analyticsCollectionEnabled: false)` and turn it on when
the user agrees.

Sessions are analytics. With analytics off, the crash-free sessions and
crash-free users of the dashboard leave that install out, even though its
crashes still arrive.

To start over, as when a user asks to be forgotten on this device:

```dart
await SupabaseAnalytics.instance.resetAnalyticsData();
```

It gives the install a new id, starts a new session, and drops the analytics
items still queued (a send already running leaves them out of its later
calls; only a call already on the wire can still deliver them). Crashes and traces already queued stay, and everything is
sent under the new id from then on, so what comes next is not linked to what
came before through the install id. The user id is not reset: one set with
`setUserId` stays on analytics and crashes alike until `setUserId(id: null)`,
so call that too to unlink the user:

```dart
await SupabaseAnalytics.instance.setUserId(id: null);
await SupabaseAnalytics.instance.resetAnalyticsData();
```

Data already sent stays in the database: deleting it is a SQL query, see
[privacy](privacy.md).

## Sessions

A session starts when the app starts cold, and when it comes back to the
foreground after at least 30 minutes in the background. Shorter trips to the
background continue the same session. `sessionTimeout` changes the 30
minutes:

```dart
const CrashlyticsOptions(sessionTimeout: Duration(minutes: 10))
```

Each session logs a `session_start` event and records a `session` item when
it starts and again before every flush, so the item rides along with sends
that happen anyway and never makes a call of its own. Its `last_seen_at` is
the time of the last flush; going to the background flushes, so it ends as
the time the user left the app. Its `engagement_ms` is how long the app was
in the foreground until then: the time in the background does not count,
nor does the time the app is `inactive` (behind a system dialog, or in a
window without focus) or analytics is [off](#consent). The dashboard shows
its average per session and per user. Every event, crash and trace
carries the id of its session, so you can see in SQL what a user did before a
crash:

```sql
select e.occurred_at, e.name, e.params
from crashlytics_events e
join crashlytics_crashes c on c.session_id = e.session_id
where c.id = '<crash id>' and e.occurred_at <= c.occurred_at
order by e.occurred_at;
```

## Where to see it

The Analytics page of the dashboard shows events per day, per name and per
parameter value, and the user properties of the installs with a session in
the range. In Studio, the `crashlytics_events` table has the rows; the view
`crashlytics_event_counts_daily` counts them per day, and `crashlytics_dau`
counts the installs with a session per day
([dashboard SQL](dashboard-sql.md)).

```sql
select name, count(*) as events, count(distinct install_id) as installs
from crashlytics_events
where occurred_at > now() - interval '7 days'
group by name
order by events desc;
```

Mark the events that count as a conversion, such as `purchase`, as
[key events](dashboard.md#key-events) on the dashboard's Analytics page: the
Overview then shows how many of the active users had each one.
