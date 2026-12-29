# Native crashes

A Dart error leaves the app running long enough to queue it. A crash in Java,
Kotlin, Objective-C, Swift or C kills the process first. So on Android and iOS
the package installs native handlers that write the crash to a file the
moment it happens, and the next launch sends it. This page says what they
catch, how, and what they cannot.

## What is captured

| Platform | `kind` | Caught by | `exception_type` | `message` |
|---|---|---|---|---|
| Android | `jvm` | The default uncaught exception handler of the Java runtime | The class of the root cause, such as `java.lang.IllegalStateException` | The root cause's message |
| Android | `signal` | A C signal handler | `SIGSEGV`, `SIGBUS`, `SIGABRT`, `SIGILL`, `SIGFPE` or `SIGTRAP` | The signal code and, for a fault, the address: `SEGV_MAPERR at 0x0000000000000010`; the code alone for a signal sent with `kill`, `raise` or `abort` (`SI_TKILL`) |
| Android 11+ | `anr` | The system's record of how earlier processes ended (`ApplicationExitInfo`, `REASON_ANR`) | `ANR` | The system's description of the ANR |
| iOS | `nsexception` | `NSSetUncaughtExceptionHandler` | The exception's name, such as `NSInvalidArgumentException` | The exception's reason |
| iOS | `signal` | The same C signal handler | As on Android | As on Android |

Every native crash is fatal. Each report also has the thread (`main` for the
main thread), the stack trace as text, its frames, and a copy of what the app
last told the native side: install, session, user, custom keys, logs and app
version ([contract](contract.md#51-native-report-file), section 5.1).

- **`jvm`**: the exception type, message and frames come from the root cause,
  the innermost `Caused by`, so crashes group by what went wrong rather than
  by a wrapper such as `RuntimeException("Unable to start activity", cause)`.
  `stack_trace` keeps the whole chain. Each frame is `class.method` with its
  file and line.
- **`anr`**: `stack_trace` is the trace the system saved, up to 128 KiB;
  `frames` are the `at` lines of the `main` thread, so ANRs group by where the
  app hung.
- **`nsexception`**: `stack_trace` is the exception's `callStackSymbols`;
  `frames` come from its `callStackReturnAddresses`, each with its module
  path, address and offset, and `images` gives each module's load address and
  Mach-O UUID.
- **`signal`**: frames are addresses, like an Android tombstone:
  `#00 pc 0x00000000001e26d7  /data/app/…/libapp.so (BuildId: c0ffee…)`.
  `images` gives each module's load address and GNU build ID (Android) or
  Mach-O UUID (iOS).

Native frames have no symbols, and a release build's JVM frames may have
names R8 shortened. Turning them back into names and lines is
[Symbolication](symbolication.md).

## When the handlers are installed

When the app initializes the package: its first call to the native side
(contract, section 5) installs them. A crash before that is not caught.

A later call (a hot restart, a second Flutter engine) keeps the first
installation: the JVM handler is wrapped once per process, even if another
SDK wrapped it since, and the C handler is installed once.

## Android

**JVM exceptions.** The handler wraps the default uncaught exception handler
that was there before. On an uncaught exception, on any thread, it writes the
report synchronously, because the process dies right after, then calls the
previous handler. On Android that one is the runtime's own, which logs the
crash and kills the process. If writing fails, even with an
`OutOfMemoryError`, the previous handler still runs.

**Signals.** The C handler of `src/sbc_crash.c`, built into
`libsupabase_crashlytics.so`. [The signal handler](#the-signal-handler) below.
If the library cannot load (an ABI the app was not built for), JVM crashes and
ANRs are still reported.

**ANRs.** Android 11 (API 30) and later keep, for each app, why its earlier
processes ended. At initialize, the package reads those with `REASON_ANR`,
turns each one it has not read yet into a report, and remembers the timestamp
of the newest it read (in the plugin's SharedPreferences file
`dev.devfrs.supabase_crashlytics`), so each ANR is reported once. ANRs from
before the app was installed or last updated are skipped: they belong to
another version. Below Android 11 there is nothing to read, and ANRs are not
reported.

The process that hung is gone, so the plugin keeps the last metadata it
received, with the process id, in the same SharedPreferences file. An ANR of
that process carries it: its user, session, custom keys, logs and app
version. An ANR of an older process gets `{}`. The report's id comes from the
install time, the process id and the exit time, so an ANR read twice (the app
died before it saved what it read) is still one crash on the server.

## iOS

**NSExceptions.** The handler is installed with
`NSSetUncaughtExceptionHandler`, keeping the one that was there before. On an
uncaught exception it writes the report, then calls the previous handler.
The runtime then aborts the process with `SIGABRT`. Before that, the handler
puts back the `SIGABRT` action from before the signal handler was installed,
so the same crash does not get a second, `signal`, report.

**Signals.** The same C handler as Android, compiled from `src/` into the
plugin.

## The signal handler

Installed for `SIGSEGV`, `SIGBUS`, `SIGABRT`, `SIGILL`, `SIGFPE` and `SIGTRAP`
with `SA_SIGINFO | SA_ONSTACK`, keeping the handlers that were there before.
The thread that installs it gets an alternate signal stack of at least 64 KiB
when it has none or a smaller one, so a stack overflow on that thread can
still be reported. On iOS, every thread started after that gets its own
64 KiB alternate stack too, freed when the thread exits.

A crashed process cannot safely allocate memory or take locks, so everything
the handler needs is prepared beforehand:

- the reports directory and a random seed for the report id;
- a copy of the metadata, replaced each time the app sends a new one;
- a table of the loaded modules (path, load address, end, build ID), taken at
  install and again each time the metadata changes, so libraries loaded later
  are mapped too;
- three spare file descriptors, closed first thing in the handler, so a
  process that ran out of descriptors can still write its report.

In the handler: unwind the stack into a fixed array of at most 128 frames,
format the report into a stack buffer, and write it with `open`, `write`,
`close` and `rename`: `<id>.tmp`, then renamed to `<id>.json`. No `malloc`, no
`printf`, no locks.

Then it puts back the previous action of that signal and hands the signal on
with its original siginfo, so the previous handler sees the real fault
address and code. On Android it sends the signal again to the same thread
with `rt_tgsigqueueinfo`. On iOS, which cannot send a siginfo, a fault returns
and faults again on the same instruction, and any other signal is raised
again.

A second signal, on any thread, while the handler runs goes straight to the
previous handler. If the previous handler recovers (few do), the process goes
on with the other signals still handled.

### Unwinding

How the stack is walked depends on the CPU:

- **arm64 (Android and iOS).** It follows the chain of frame records from the
  registers at the crash (`x29`, the frame pointer). Apple's ABI always keeps
  them, and clang keeps them by default on Android. This walk crosses Dart AOT
  frames, which have no unwind tables, and takes no lock. Each read goes
  through a pipe, so a corrupt frame pointer ends the walk instead of crashing
  inside the handler. Return addresses are stripped of pointer authentication
  bits.
- **arm (32-bit), x86 and x86_64** (Android, and the iOS simulator on Intel
  Macs). These omit the frame pointer by default, so the handler uses
  `_Unwind_Backtrace`, which reads the unwind tables (`.ARM.exidx`,
  `.eh_frame`) and crosses the signal frame. It is not formally
  async-signal-safe: it can take the loader's lock. That is the price of
  getting frames at all on these CPUs, which on Android are mostly emulators
  and old devices. When it cannot cross the signal frame, or the crash was a
  call through a null pointer, only the crashing frame is kept, and it does
  not cross Dart AOT code (`libapp.so` has no unwind tables).

## Where reports are stored

| Platform | Directory |
|---|---|
| Android | `context.filesDir/supabase_crashlytics/reports/` |
| iOS | `Library/Application Support/supabase_crashlytics/reports/`, excluded from iCloud and Finder backups |

One `<id>.json` per report, written as `<id>.tmp` and renamed, so a report cut
short by the process dying is never read. Files older than 30 days,
half-written ones included, are deleted at initialize.

## When they are sent

At the next launch. When the app initializes the package, the Dart side lists
the pending reports, oldest first, turns each into a `crash` item (contract,
section 5.1), cuts it to the [limits](limits.md) of a crash, queues it with
the rest, and deletes the files. From there it is sent like any other item.
The item keeps the app version of the process that crashed, not of the one
that sends it. `didCrashOnPreviousExecution()` is true on that launch.

If the app has crash collection off, the crashes are still kept on the
device, but not sent until it allows it ([Crash
reporting](crash-reporting.md#consent-and-unsent-reports)).

A user who never opens the app again never sends the crash.

## What the system still sees

The handlers add a report; they take nothing away.

- **Android.** After the JVM handler, the runtime's own handler logs the crash
  and kills the process, as without the package. After the signal handler,
  the signal reaches the previous handler with its original siginfo, so the
  tombstone is still written, with the real fault address. Reading the ANR
  history changes nothing in it. Google Play's Android vitals still sees all
  three.
- **iOS.** After the NSException handler, the previous handler runs and the
  runtime aborts. After the signal handler, the signal reaches the previous
  handler. The system's crash log is still written, and App Store Connect and
  Xcode's Organizer still show the crash.

Another crash reporter in the same app works the same way: whichever installs
its handlers last runs first and decides whether the earlier one runs. This
package always calls the handler it found.

## Known limits

- **Not caught at all:**
  - out-of-memory kills (Android's low memory killer, iOS's jetsam) and any
    other `SIGKILL`: they cannot be handled;
  - iOS watchdog terminations (an app that took too long to launch or
    resume), which end the process the same way;
  - iOS hangs: hang reports (MetricKit) are not in 0.1.0;
  - ANRs below Android 11;
  - crashes before the package is initialized, and native crashes on
    platforms other than Android and iOS;
  - a second signal while the report of the first is written.
- **Recent metadata may be missing.** The Dart side sends keys, logs, user and
  session to the native side at most every 250 ms, so a native crash right
  after a change can miss it.
- **Metadata of 1 MiB or more** is replaced by `{"truncated": true}`: that
  report has no user, session, custom keys or logs. The item limits keep the
  real payload far below it.
- **Stack overflows on threads without an alternate stack.** The alternate
  signal stack is per thread. A stack overflow on a thread that has none (on
  iOS, a thread that was already running at initialize) can end the process
  before the report is written.
- **Frames.** At most 128 for signals, 256 for JVM exceptions and ANRs. A
  frame in a module loaded after the last module snapshot has no module
  (`<unknown>` in the text). The module table holds up to 1024 modules.
- **Android caps JVM and ANR reports** at 131072 characters of stack trace,
  4096 of message and 256 frames, so a report file stays bounded. iOS reports
  are not cut on the device; the Dart side applies the item limits to both.

## Trying it

The native side has a `crash` method for the example app and the end-to-end
tests (contract, section 5): `jvm`, `signal` and `anr` on Android,
`nsexception` and `signal` on iOS. `anr` blocks the main thread for 10
seconds. It is not part of the package's Dart API; the example app calls it
through the plugin's channel:

```dart
import 'package:flutter/services.dart';

Future<void> crashNatively(String kind) => const MethodChannel(
  'supabase_crashlytics',
).invokeMethod<void>('crash', {'kind': kind});
```

The [example app's README](https://github.com/Franklyn-R-Silva/supabase_crashlytics/blob/main/example/README.md)
says how to run the app and its end-to-end tests.

Run the app without a debugger attached: a debugger stops on the signal or
exception first, and the handlers never run. On iOS, start the app from the
home screen, not from Xcode. Then open the app again: the report is sent on
that launch.
