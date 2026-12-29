# Performance

`SupabasePerformance.instance` has the API of `FirebasePerformance`. It
throws a `StateError` until `SupabaseCrashlytics.initialize` has completed
([getting started](getting-started.md)).

Four kinds of traces are recorded, each with a duration in milliseconds:

| Kind | Name | Recorded |
| --- | --- | --- |
| `custom` | The name you give | By your code, with `newTrace`. |
| `http` | `GET api.example.com/items/*` | For each request through `CrashlyticsHttpClient`, or with `newHttpMetric`. |
| `screen` | The route name | For each visit to a named route, with `SupabaseCrashlyticsObserver` in your navigator. |
| `app_start` | `cold_start` | At most once per cold start, from `SupabaseCrashlytics.markAppStart()` to the first frame; none when the launch went to the background before that frame, when the frame was drawn before `initialize`, or when the session is not sampled ([app start](#app-start)). |

## Custom traces

```dart
final trace = SupabasePerformance.instance.newTrace('load_cart');
await trace.start();

final cart = await loadCart();
trace.putAttribute('source', 'home');
trace.setMetric('items', cart.items.length);
trace.incrementMetric('cache_misses', 1);

await trace.stop();
```

The duration is the time from `start()` to `stop()`. A trace is recorded
when it stops, so a trace that never stops is never recorded.

| Member | Does |
| --- | --- |
| `start()` | Starts the clock. |
| `stop()` | Stops it and records the trace. |
| `putAttribute(name, value)` | Sets a string attribute, such as a variant or a source. |
| `removeAttribute(name)` | Removes it. |
| `getAttribute(name)` | Its value, or `null`. |
| `getAttributes()` | A copy of every attribute. |
| `setMetric(name, value)` | Sets an integer. |
| `incrementMetric(name, value)` | Adds `value` to an integer, which starts at 0. |
| `getMetric(name)` | Its value, 0 when it was never set. |

```dart
if (trace.getAttribute('source') == 'debug') trace.removeAttribute('source');
final items = trace.getMetric('items');
print(trace.getAttributes()); // {source: home}
```

A trace name has at most 100 characters (a longer one is cut). A trace has
at most 16 attributes, with values of at most 100 characters, and at most 32
metrics. Use attributes for values with few possibilities (`home`, `search`)
and metrics for counts and sizes.

Nothing on a trace throws. A call out of order (a second `start()`, `stop()`
before `start()` or twice, a change after `stop()`) and a value over a limit
(a 17th attribute, a value over 100 characters, a 33rd metric) are ignored,
with a `debugPrint` in debug builds.

## HTTP metrics

### Automatic, with CrashlyticsHttpClient

`CrashlyticsHttpClient` wraps any `package:http` client and records one
`http` trace per request. Pass it to Supabase so every call of the Supabase
client is measured: the database, Auth, Storage and Edge Functions.

```dart
import 'package:http/http.dart' as http;

await Supabase.initialize(
  url: 'https://<project-ref>.supabase.co',
  publishableKey: '<publishable-key>',
  httpClient: CrashlyticsHttpClient(http.Client()),
);
```

Or use it on its own, for your other APIs:

```dart
final client = CrashlyticsHttpClient(http.Client());
final response = await client.get(Uri.parse('https://api.example.com/items/42'));
```

Each trace has:

| Field | Example |
| --- | --- |
| name | `GET api.example.com/items/*` |
| duration | From sending the request until its response body was read, in milliseconds. |
| `method` attribute | `GET` |
| `status` attribute | `200`; `0` when no response arrived. |
| `error` attribute | The exception type, when no response arrived, such as `ClientException`. |
| `host`, `path` attributes | `api.example.com`, `/items/*` |
| `content_type` attribute | `application/json` |
| `request_bytes`, `response_bytes` metrics | `0`, `5120` |

The calls that send the package's own data (`crashlytics_ingest`) are never
measured, so sending cannot feed itself. A request that gets no response is
recorded with status `0`, and its error is rethrown unchanged. A response
whose body is never read is not recorded. While performance is off, or the
session is not [sampled](#sampling), the client only forwards.

### The URL is reduced

Only the host and the path are kept. In the path, every segment that is all
digits, a UUID, or 16 or more hex characters becomes `*`:

| Request | Recorded as |
| --- | --- |
| `https://api.example.com/items/42` | `api.example.com/items/*` |
| `https://api.example.com/users/8f1c3b0e-6d2a-4c1e-9b7a-2f4e5d6c7b8a/orders` | `api.example.com/users/*/orders` |
| `https://api.example.com/blobs/9f86d081884c7d65` | `api.example.com/blobs/*` |
| `https://<ref>.supabase.co/rest/v1/items?select=*&id=eq.42` | `<ref>.supabase.co/rest/v1/items` |
| `https://api.example.com/search?q=shoes#top` | `api.example.com/search` |

The query and the fragment are never stored. They often carry tokens,
emails, search terms and filters (`email=eq.ana@example.com`), which do not
belong in performance data, and they make every URL different, so no two
requests would ever group into one line of the report.

Other path segments stay as they are. If your paths hold names or emails
(`/users/ana@example.com`), change the API or do not send those requests
through `CrashlyticsHttpClient`.

### Manual, with newHttpMetric

For requests that do not go through `package:http`, such as `dart:io`'s
`HttpClient` or Dio, measure them yourself:

```dart
import 'dart:io';

final url = Uri.parse('https://api.example.com/items/42');
final metric = SupabasePerformance.instance.newHttpMetric(url.toString(), 'GET');
await metric.start();

final request = await HttpClient().getUrl(url);
final response = await request.close();
final body = await response.fold<List<int>>([], (all, chunk) => all..addAll(chunk));

metric
  ..requestPayloadSize = 0
  ..httpResponseCode = response.statusCode
  ..responseContentType = response.headers.contentType?.mimeType
  ..responsePayloadSize = body.length;
await metric.stop();
```

The URL is reduced the same way. `method` is a string such as `'GET'`, not
FlutterFire's `HttpMethod` enum, so an app can keep both packages for a while.
A `url` that is not a URL throws a `FormatException`.

`putAttribute`, `removeAttribute`, `getAttribute` and `getAttributes` work as
on a custom trace, with room for 10 attributes of yours: the other 6 of the
16 are the metric's own (`method`, `status`, `host`, `path`, `content_type`,
`error`), which replace one of yours with the same name.

| Member | Sets |
| --- | --- |
| `httpResponseCode` | The `status` attribute; `null` is recorded as `0`, no response. |
| `requestPayloadSize` | The `request_bytes` metric. |
| `responsePayloadSize` | The `response_bytes` metric. |
| `responseContentType` | The `content_type` attribute. |

## Screen rendering

With `SupabaseCrashlyticsObserver` in your navigator
([getting started](getting-started.md#screen-views)), each visit to a named
route records a `screen` trace when the route is left or the app goes to the
background:

| Field | What |
| --- | --- |
| name | The route name. |
| duration | The time on screen. |
| `frames_total` | Frames drawn while it was on screen. |
| `frames_slow` | Frames whose build and raster time together took longer than one refresh of the display: 16.7 ms at 60 Hz, 8.3 ms at 120 Hz. |
| `frames_frozen` | Frames that took longer than 700 ms. |

The budget follows the refresh rate of the display, so a 120 Hz phone is
held to 8.3 ms. A screen with many slow frames feels janky; a frozen frame
is a visible freeze.

Measure in profile or release builds. A debug build runs unoptimized code
and its frames are slow everywhere. Routes without a name are not recorded,
and neither is time spent under a dialog: only page routes are screens
([screen views](analytics.md#screen-views)).

## App start

At most one `app_start` trace named `cold_start` per cold start: from
`SupabaseCrashlytics.markAppStart()` to the first frame drawn on screen.
Without `markAppStart()`, it starts at `initialize`, and the work before
that is missing. Only the first call of `markAppStart()` counts.

So the count of `cold_start` traces is lower than the count of launches.
There is none:

- when the app was hidden or paused before its first frame: a launch in the
  background (a push notification, a background fetch), or the user leaving
  during the splash screen. That time is no cold start;
- when the first frame was drawn before `initialize` (`runApp` called
  first): initialize before `runApp`;
- in a session that is not [sampled](#sampling), or with performance
  collection [off](#consent).

In a debug build the first two print why.

```dart
Future<void> main() async {
  SupabaseCrashlytics.markAppStart(); // first line
  WidgetsFlutterBinding.ensureInitialized();
  // ... Supabase.initialize, SupabaseCrashlytics.initialize, runApp
}
```

What it measures is your part of the start: everything `main()` awaits
before `runApp`, and building the first frame. What it cannot measure is the
time before Dart starts: the operating system starting the process, loading
the Flutter engine and the Dart VM, and the native splash screen. Firebase's
app start begins at the process start, so its numbers are larger than these
for the same app. A warm start, when the app comes back from the
background, is not measured.

## Sampling

```dart
const CrashlyticsOptions(performanceSampleRate: 0.1)
```

The fraction of sessions, from 0 to 1, whose traces are recorded. It is
decided once per session: a session is either measured whole or not at all,
so its traces stay comparable. In a session that is not sampled, no trace of
any kind is recorded. The default, `1.0`, records every session. Lower it
when a popular app sends more traces than you need for good percentiles.

## Consent

```dart
await SupabasePerformance.instance.setPerformanceCollectionEnabled(false);
```

With performance off no trace is recorded and the traces still queued are
dropped. A send already running leaves them out of its later calls; only a call
already on the wire can still deliver them. The choice is kept on the device and wins over the
`performanceCollectionEnabled` option at every later launch.

```dart
final on = await SupabasePerformance.instance.isPerformanceCollectionEnabled();
```

## Where to see it

The Performance page of the dashboard lists each trace with its count and
its 50th, 90th and 95th percentiles, the errors of HTTP traces and the frame
counts of screens. In Studio, the `crashlytics_traces` table has the rows and
the view `crashlytics_trace_percentiles_daily` has the percentiles per day
([dashboard SQL](dashboard-sql.md)).

```sql
select name,
       count(*) as requests,
       percentile_cont(0.9) within group (order by duration_ms) as p90_ms
from crashlytics_traces
where kind = 'http' and occurred_at > now() - interval '7 days'
group by name
order by p90_ms desc;
```
