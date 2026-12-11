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
with `debugPrint`; your app keeps running.

Names are case-sensitive: `Purchase` and `purchase` are two events. Pick one
style (`snake_case`, as Firebase) and keep it.

Counts of distinct values matter. A parameter with a few values
(`currency`, `plan`) is easy to report on; an id or a timestamp in a
parameter makes every event unique. Keep those out, and never put personal
data in an event ([privacy](privacy.md)).

## Automatic events

| Event | When | Parameters |
| --- | --- | --- |
| `first_open` | Once per install, at the first launch. | none |
| `session_start` | At the start of each [session](#sessions). | none |
| `app_update` | At the first launch of a new app version. | `previous_app_version` |
| `screen_view` | Each time a named route comes on screen, from the observer. | `screen_name`, `screen_class` |

## Screen views

`SupabaseCrashlyticsObserver` is a `NavigatorObserver`. Add it to
`MaterialApp.navigatorObservers`, or to `GoRouter(observers: ...)`
([getting started](getting-started.md#screen-views)). On push, pop and
replace it logs a `screen_view` for the route that is now on screen, with
the route's name as `screen_name`. It also tells the performance side which
screen is shown, for [screen rendering traces](performance.md#screen-rendering).

A route without a name is not recorded. That leaves out most dialogs and
bottom sheets, and any `MaterialPageRoute` pushed without
`settings: RouteSettings(name: ...)`. Name the routes you want to see.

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

## The user

```dart
final analytics = SupabaseAnalytics.instance;

// After sign-in:
await analytics.setUserId(Supabase.instance.client.auth.currentUser!.id);

// After sign-out:
await analytics.setUserId(null);
```

The user id goes on every event, crash and trace recorded from then on. It
is the same value as `SupabaseCrashlytics.instance.setUserIdentifier`, at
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
| Count | At most 25 properties per install. The database refuses the 26th. |

## Default parameters

Parameters added to every event logged after the call, such as an A/B
variant or a build flavor:

```dart
await SupabaseAnalytics.instance.setDefaultEventParameters({
  'flavor': 'beta',
  'variant': 'new_checkout',
});
```

A parameter of the same name passed to `logEvent` wins. Defaults count
toward the 25 parameters of each event. Set them again at every launch.

## Consent

```dart
await SupabaseAnalytics.instance.setAnalyticsCollectionEnabled(false);
```

With analytics off nothing of that kind is recorded: no events, no user
properties, no sessions. What was already queued of that kind is dropped.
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

It gives the install a new id and drops the analytics items still queued.
Everything recorded later, crashes and traces included, goes under the new
id. Data already sent stays in the database: deleting it is a SQL query,
see [privacy](privacy.md).

## Sessions

A session starts when the app starts cold, and when it comes back to the
foreground after at least 30 minutes in the background. Shorter trips to the
background continue the same session. `sessionTimeout` changes the 30
minutes:

```dart
const CrashlyticsOptions(sessionTimeout: Duration(minutes: 10))
```

Each session logs a `session_start` event and sends a `session` row, which is
refreshed at most once a minute while the app is in the foreground, so its
last-seen time stays close to the truth. Every event, crash and trace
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
parameter value, and the user properties. In Studio, the
`crashlytics_events` table has the rows, and the views `crashlytics_dau` and
`crashlytics_event_counts_daily` count them per day
([dashboard SQL](dashboard-sql.md)).

```sql
select name, count(*) as events, count(distinct install_id) as installs
from crashlytics_events
where occurred_at > now() - interval '7 days'
group by name
order by events desc;
```
