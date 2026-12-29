# Crash reporting

`SupabaseCrashlytics.instance` has the API of `FirebaseCrashlytics`. It throws
a `StateError` until `SupabaseCrashlytics.initialize` has completed
([getting started](getting-started.md)).

## What is caught automatically

With `catchErrors: true` (the default), `initialize` installs three Dart
handlers; `catchErrors: false` leaves them out and nothing else:

| Source | What it catches | Recorded as |
| --- | --- | --- |
| `FlutterError.onError` | Errors inside the framework: build, layout, paint, gestures. The handler that was there before still runs, so the console output stays. | `kind: flutter`, non-fatal |
| `PlatformDispatcher.instance.onError` | Every other uncaught Dart error: a `Future` nobody awaited, a timer, a stream without `onError`. | `kind: dart`, fatal |
| `Isolate.current.addErrorListener` | Uncaught errors of the main isolate (not on the web). The error's type does not cross the isolate port, so it is recorded as `IsolateError` with the error's text. | `kind: dart`, fatal |

Two more sources do not depend on `catchErrors`:

| Source | What it catches | Recorded as |
| --- | --- | --- |
| `runGuarded` | Errors of the zone you run your app in, if you use one ([below](#apps-that-run-in-a-zone)). | `kind: dart`, fatal |
| Native handlers (Android, iOS) | JVM exceptions, signals and ANRs on Android; NSExceptions and signals on iOS. Always installed by `initialize`, and sent at the next launch when crash collection is on ([consent](#consent-and-unsent-reports)). | `kind: jvm`, `signal`, `anr`, `nsexception`, fatal |

A Flutter framework error is non-fatal because the app keeps running: the
framework shows an error widget in place of the broken one. An error that
reaches `PlatformDispatcher` is fatal: nothing in the app caught it, even if
the app still runs.

Isolates you spawn yourself are not watched. `Isolate.run` and `compute`
rethrow the error where you await them, so it is caught there. For
`Isolate.spawn`, pass an `onError` port and call `recordError` with what
arrives.

Native crashes are covered in [native crashes](native-crashes.md).

### Your own handlers

To install the Dart handlers yourself, turn `catchErrors` off and record
from them (native crashes are still captured):

```dart
await SupabaseCrashlytics.initialize(
  Supabase.instance.client,
  options: const CrashlyticsOptions(catchErrors: false),
);

FlutterError.onError = (details) {
  // Presents the error with FlutterError.presentError, then records it.
  SupabaseCrashlytics.instance.recordFlutterError(details);
};
PlatformDispatcher.instance.onError = (error, stack) {
  SupabaseCrashlytics.instance.recordError(error, stack, fatal: true);
  return true;
};
```

To record Flutter errors as fatal instead, call
`SupabaseCrashlytics.instance.recordFlutterFatalError(details)` in place of
`recordFlutterError`.

### Apps that run in a zone

If your app already runs inside `runZonedGuarded`, errors of that zone never
reach `PlatformDispatcher`. Use `runGuarded` in its place, around everything
`main` does. An error raised before `initialize` has finished is printed and
kept in memory (the first 16), and recorded as soon as it has; if
`initialize` never runs, it is only printed. The future `runGuarded` returns
completes when the body does, also when it fails.

```dart
void main() {
  SupabaseCrashlytics.markAppStart();
  SupabaseCrashlytics.runGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(url: '...', publishableKey: '...');
    await SupabaseCrashlytics.initialize(Supabase.instance.client);
    runApp(const MyApp());
  });
}
```

Keep `WidgetsFlutterBinding.ensureInitialized()` and `runApp` inside the same
zone, or Flutter warns about a zone mismatch.

## Recording an error you caught

```dart
try {
  await loadCart();
} catch (error, stack) {
  await SupabaseCrashlytics.instance.recordError(
    error,
    stack,
    reason: 'while loading the cart',
    information: ['cart id: $cartId'],
  );
}
```

| Parameter | Default | |
| --- | --- | --- |
| `exception` | required | The error. Its type becomes the `exception_type`, its text the `message`. |
| `stack` | required, may be `null` | The stack trace from the `catch`. `null` or an empty one is replaced with the stack of the code that called `recordError`, without the package's own frames, so the crash groups by your code. |
| `reason` | `null` | What the app was doing. Shown under the message. |
| `information` | empty | More lines of context, each appended to the reason on its own line. |
| `printDetails` | `true` in debug builds | Whether the error is printed with `debugPrint` first. |
| `fatal` | `false` | Whether this error ended what the user was doing. Counts against crash-free users and sessions, and makes `didCrashOnPreviousExecution()` true at the next launch. |

A fatal crash is sent at once. A non-fatal one waits for the next batch, at
most `flushInterval` (30 seconds).

Recording never throws into your app. An error inside the reporter is
printed in debug builds and dropped, and an error raised while recording an
error is not recorded, so a bug in a handler cannot loop.

## Logs, custom keys and the user

Each crash carries what the app said before it:

```dart
final crashlytics = SupabaseCrashlytics.instance;

crashlytics.log('tapped checkout');
crashlytics.setCustomKey('screen', 'cart');
crashlytics.setCustomKey('items', 3);
crashlytics.setCustomKey('logged_in', true);
crashlytics.setUserIdentifier(Supabase.instance.client.auth.currentUser!.id);
```

- **`log(message)`** keeps the last 64 lines of this run, each with its time
  and cut to 1024 characters.
- **`setCustomKey(key, value)`** takes a string, a number or a boolean. At
  most 64 keys go with a crash: a new key past that is ignored. Strings are
  cut to 1024 characters; a number a double cannot hold is sent as its text.
  Setting a key again replaces its value. A name longer than 64 characters,
  or a value of another type, throws an `ArgumentError`.
- **`setUserIdentifier(id)`** sets the id copied onto every item from now
  on, crashes, events and sessions alike. It is the same value as
  `SupabaseAnalytics.instance.setUserId(id: ...)`, and it is kept across
  launches. An id longer than 256 characters throws an `ArgumentError`.

Logs and custom keys belong to this run: they are not kept after the app
closes (Android keeps the last copy its native side received, for the ANR
report of a run that hung). They are copied into native crash reports too, so
a native crash carries the values it had at that moment.

`setUserIdentifier` takes a string; to clear the user id after sign-out, call
`SupabaseAnalytics.instance.setUserId()` ([analytics](analytics.md#the-user)).

Use an id that means nothing outside your app, such as the Supabase user id,
not an email. The server stores it as a label and never trusts it for access;
see [privacy](privacy.md).

## Consent and unsent reports

To ask before sending crashes, start with collection off:

```dart
await SupabaseCrashlytics.initialize(
  Supabase.instance.client,
  options: const CrashlyticsOptions(crashCollectionEnabled: false),
);
```

Crashes are still recorded and kept on the device; they are only held back.
When the user answers:

```dart
final crashlytics = SupabaseCrashlytics.instance;

if (await crashlytics.checkForUnsentReports()) {
  if (userAgreed) {
    await crashlytics.sendUnsentReports(); // these, once
  } else {
    await crashlytics.deleteUnsentReports();
  }
}

// From now on:
await crashlytics.setCrashlyticsCollectionEnabled(userAgreed);
assert(crashlytics.isCrashlyticsCollectionEnabled == userAgreed);
```

| Member | Does |
| --- | --- |
| `setCrashlyticsCollectionEnabled(enabled)` | Turns sending on or off, and keeps the choice on the device. It wins over `crashCollectionEnabled` at every later launch. Turning it on sends the held crashes too. |
| `isCrashlyticsCollectionEnabled` | Whether sending is on now. |
| `checkForUnsentReports()` | Whether crashes are held on the device. |
| `sendUnsentReports()` | Sends the crashes held now, once. Crashes recorded later are held again. |
| `deleteUnsentReports()` | Drops the crashes held now. |

Turning crash collection off, or deleting the held crashes, also applies to a
send already running: its later calls leave those crashes out. Only a call
already on the wire can still deliver them.

Because the choice is kept, changing `crashCollectionEnabled` in a new
version of the app does not change it on devices where the user already
chose. The analytics and performance switches work the same way; see
[privacy and consent](privacy.md).

## Did the app crash last time?

```dart
if (await SupabaseCrashlytics.instance.didCrashOnPreviousExecution()) {
  showDialog(context: context, builder: (_) => const SorryDialog());
}
```

It is true when the previous run recorded a fatal Dart crash, or when
`initialize` found a fatal native crash or ANR of an earlier run.

## How crashes are grouped into issues

Each crash gets a fingerprint, and crashes with the same fingerprint are one
issue in the dashboard. The fingerprint is made of:

1. The kind: Dart and Flutter errors together, each native kind on its own.
2. The exception type, such as `StateError`.
3. The top 5 frames of your own code, each as its file and function. When
   no frame is yours, the top 5 frames.

Line and column numbers are left out. Adding a line at the top of a file
shifts every line below it, and the same bug in versions 1.4 and 1.5 would
otherwise become two issues. The message is left out too, because messages
often hold ids and values that change every time. The other side: two
different bugs with the same exception type in the same functions share an
issue.

The issue's title is the top frame (`cart.dart - CartPage.build`); its
subtitle is `<type>: <message>`, cut to 200 characters.

An issue is `open` when it appears. You can close or mute it in the
dashboard. A closed issue that gets a crash from after it was closed becomes
`regressed`; a crash from before (a report kept offline) is counted and
leaves it closed. A muted one stays muted.

### inAppPackages

"Your own code" is decided per frame:

- Dart frames whose package is in `inAppPackages`. By default, the package
  that calls `SupabaseCrashlytics.initialize`: your app's root package, found
  once from that call's stack.
- Android JVM and ANR frames whose class starts with the app's package name,
  or with an `inAppPackages` entry followed by a dot.
- Native frames from libraries inside the app, except the Flutter engine.

Set `inAppPackages` when the default guesses wrong:

```dart
const CrashlyticsOptions(
  inAppPackages: ['shop', 'shop_core', 'com.example.shop'],
)
```

- Your app is split into several packages (a melos workspace, a `core`
  package): list them all, or crashes in one of them group by framework
  frames.
- An error thrown inside a third-party package: by default that package can
  be taken as yours.
- Your Android classes live in a package other than the application id (a
  flavor with an `applicationIdSuffix`, a renamed namespace): add the class
  package.

Changing `inAppPackages` changes fingerprints, so crashes after the change
may open new issues. Pass the same packages to the symbolize command with
`--in-app-package`.

## The commit of a build

The dashboard can [link each frame](dashboard.md#source-links) of a crash to
its line in your repository. A link by version needs a tag per release; a
link by commit is always the code that crashed. Give the build its commit:

```sh
flutter build apk --dart-define=SUPABASE_CRASHLYTICS_REVISION=$(git rev-parse HEAD)
```

```dart
const CrashlyticsOptions(
  sourceRevision: String.fromEnvironment('SUPABASE_CRASHLYTICS_REVISION'),
)
```

and use `{revision}` in the address of the source links. A crash sent after an
update keeps the commit of the build that crashed. A build without the define
sends none, and so does one whose value is longer than 64 characters.

## Obfuscated builds

A build made with `--obfuscate --split-debug-info` reports a stack trace of
offsets in `libapp.so` (`App` on iOS), not of names. Those crashes are
marked obfuscated, grouped by offset, and titled like
`libapp.so - 0x1e26d7`. The offsets change with every build, so the same bug
in two releases is two issues until it is symbolicated. Android release
builds shrunk by R8 and native frames without symbols are marked obfuscated
too.

`dart run supabase_crashlytics:symbolize` turns them back into names with
your debug files and moves each crash to the issue of its readable
fingerprint. See [symbolication](symbolication.md).

Web release builds are minified JavaScript. Their traces name minified
functions, which change between builds, and the symbolize command does not
handle them.

## Limits

A crash keeps a stack trace of up to 128 KiB, a message and a reason of up
to 4 KiB each, an exception type of up to 1024 characters, a title and a
subtitle of up to 200, and the top 256 frames. Longer values are cut on the
device, not refused. All the limits are in [limits](limits.md).
