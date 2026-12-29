import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../core/core.dart';
import '../core/module.dart';
import 'crash_item.dart';
import 'fingerprint.dart';
import 'isolate_errors_io.dart'
    if (dart.library.js_interop) 'isolate_errors_web.dart';
import 'native_report.dart';
import 'stack_trace_parser.dart';

/// Keeps a function's own frame in the VM's stack traces, as the frames of
/// the package are dropped by position (see [CrashModule.stackOrCaller]):
/// an inlined function has no frame of its own in an obfuscated trace.
const keepFrame = pragma('vm:never-inline');

/// [keepFrame] for dart2js.
const keepFrameJs = pragma('dart2js:noInline');

/// Crash reporting: Dart and Flutter errors, and the native crash reports
/// read at launch (docs/contract.md sections 2.2, 5.1 and 6).
///
/// `SupabaseCrashlytics` exposes it as the crash reporting API. Recording
/// never throws into the app: an error raised while recording is printed in
/// debug and dropped, and is never recorded itself.
class CrashModule extends CrashlyticsModule {
  /// A module whose default in-app package is the root package of [caller],
  /// the stack of the app's call to `SupabaseCrashlytics.initialize`.
  ///
  /// [caller] defaults to the stack where the module is created, which is
  /// that call: `initialize` creates the module before its first `await`.
  CrashModule({StackTrace? caller}) : _caller = caller ?? StackTrace.current;

  /// How many errors `SupabaseCrashlytics.runGuarded` keeps while
  /// `initialize` has not finished.
  static const maxEarlyErrors = 16;

  static final _early = <(Object, StackTrace)>[];
  static CrashModule? _attached;

  // Marks the zone that records, so that an error raised inside it is not
  // recorded in turn.
  static final _recordingKey = Object();

  static String get _crashedKey => CrashlyticsCore.prefsKey('crashed_last_run');

  /// What the fallback stack is read from instead of `StackTrace.current`,
  /// in tests: the frames it gives are dropped by position as those of the
  /// real one would be.
  @visibleForTesting
  static StackTrace Function()? debugCurrentStack;

  // How many frames StackTrace.current puts above the function that reads
  // it: none on the VM, the getter's own with dart2js.
  static final int _hiddenFrames = _measureHiddenFrames();

  /// [stack], or, when it is null or empty, the stack of the code that
  /// called the function that calls this one, without the frames above it.
  /// Those are the package's own: they are dropped by position, not by
  /// name, so that it holds in obfuscated builds, where frames have none.
  @keepFrame
  @keepFrameJs
  static StackTrace stackOrCaller(StackTrace? stack) =>
      _hasText(stack) ? stack! : _callerTrace();

  /// [details], or, when its stack is null or empty, a copy with the stack
  /// of the code that called the function that calls this one (see
  /// [stackOrCaller]).
  @keepFrame
  @keepFrameJs
  static FlutterErrorDetails detailsOrCaller(FlutterErrorDetails details) =>
      _hasText(details.stack)
      ? details
      : details.copyWith(stack: _callerTrace());

  // StackTrace.current without its frames down to the caller of the public
  // method: this one, [stackOrCaller] or [detailsOrCaller], and the method.
  @keepFrame
  @keepFrameJs
  static StackTrace _callerTrace() {
    final current = debugCurrentStack?.call() ?? StackTrace.current;
    return StackTrace.fromString(withoutTopFrames(current, _hiddenFrames + 3));
  }

  // Compares a trace read here with one read a call deeper: what they share
  // at the bottom is the callers of this function, so what sits above this
  // function's frame is the getter's own.
  @keepFrame
  @keepFrameJs
  static int _measureHiddenFrames() {
    final here = parseStackTrace(StackTrace.current).frames;
    final deeper = _framesOneCallDeeper();
    var shared = 0;
    while (shared < here.length &&
        shared < deeper.length &&
        '${here[here.length - 1 - shared]}' ==
            '${deeper[deeper.length - 1 - shared]}') {
      shared++;
    }
    return max(0, here.length - 1 - shared);
  }

  @keepFrame
  @keepFrameJs
  static List<CrashFrame> _framesOneCallDeeper() =>
      parseStackTrace(StackTrace.current).frames;

  static bool _hasText(StackTrace? stack) =>
      stack != null && _text(stack).isNotEmpty;

  final StackTrace _caller;
  late final CrashlyticsCore _core;
  late final Set<String> _inAppPackages;
  bool _crashedLastRun = false;
  bool _nativeCrash = false;
  FlutterExceptionHandler? _previousFlutterError;
  bool Function(Object, StackTrace)? _previousPlatformError;
  void Function()? _stopIsolateErrors;

  /// The Dart packages whose frames are the app's own code:
  /// `CrashlyticsOptions.inAppPackages`, or else the [rootPackage] of the
  /// stack of the call to `initialize` (empty when it has none).
  Set<String> get inAppPackages => _inAppPackages;

  /// Handles an error that reached the zone of
  /// `SupabaseCrashlytics.runGuarded`: records it as fatal, or, while no
  /// module is attached, prints it and keeps the first [maxEarlyErrors] for
  /// the module that attaches next.
  static void onZoneError(Object error, StackTrace stack) {
    final module = _attached;
    if (module != null) {
      // No caller to stand in for a missing stack: the zone has none.
      unawaited(module._recordError(error, stack, fatal: true));
      return;
    }
    debugPrint(
      'supabase_crashlytics: uncaught error before initialize: '
      '$error\n$stack',
    );
    if (_early.length < maxEarlyErrors) _early.add((error, stack));
  }

  @override
  Future<void> attach(CrashlyticsCore core) async {
    _core = core;
    _inAppPackages =
        core.options.inAppPackages?.toSet() ??
        {?rootPackage(parseStackTrace(_caller).frames)};
    _crashedLastRun = core.prefs.getBool(_crashedKey) ?? false;
    await core.prefs.remove(_crashedKey);
    _attached = this;
    if (core.options.catchErrors) {
      _previousFlutterError = FlutterError.onError;
      FlutterError.onError = _onFlutterError;
      final dispatcher = PlatformDispatcher.instance;
      _previousPlatformError = dispatcher.onError;
      dispatcher.onError = _onPlatformError;
      _stopIsolateErrors = listenToIsolateErrors(onIsolateError);
    }
    final early = List.of(_early);
    _early.clear();
    for (final (error, stack) in early) {
      await _recordError(error, stack, fatal: true, printDetails: false);
    }
    await _readNativeReports();
  }

  @override
  Future<void> dispose() async {
    if (FlutterError.onError == _onFlutterError) {
      FlutterError.onError = _previousFlutterError;
    }
    final dispatcher = PlatformDispatcher.instance;
    if (dispatcher.onError == _onPlatformError) {
      dispatcher.onError = _previousPlatformError;
    }
    _stopIsolateErrors?.call();
    _stopIsolateErrors = null;
    if (identical(_attached, this)) _attached = null;
  }

  /// Records [exception] with [stack] as a `dart` crash; a null or empty
  /// [stack] is replaced with the stack of the caller (see
  /// [stackOrCaller]). [information] is appended to [reason], one item per
  /// line. [printDetails], by default in debug builds, prints the error
  /// first. A [fatal] crash also sets `crashed_last_run` and starts a flush.
  /// Never throws.
  @keepFrame
  @keepFrameJs
  Future<void> recordError(
    Object? exception,
    StackTrace? stack, {
    Object? reason,
    Iterable<Object> information = const [],
    bool? printDetails,
    bool fatal = false,
  }) => _recordError(
    exception,
    stackOrCaller(stack),
    reason: reason,
    information: information,
    printDetails: printDetails,
    fatal: fatal,
  );

  // recordError as is: an empty stack stays empty, and the crash has no
  // frames.
  Future<void> _recordError(
    Object? exception,
    StackTrace? stack, {
    Object? reason,
    Iterable<Object> information = const [],
    bool? printDetails,
    bool fatal = false,
  }) => _guarded(() async {
    final why = [
      if (reason != null) _text(reason),
      for (final item in information) _text(item),
    ].join('\n');
    if (printDetails ?? kDebugMode) {
      debugPrint(
        'supabase_crashlytics: ${fatal ? 'fatal' : 'non-fatal'} error'
        '${reason == null ? '' : ' $reason'}:\n${_text(exception)}'
        '${information.isEmpty ? '' : '\n$why'}\n${stack ?? ''}',
      );
    }
    await _record(
      kind: 'dart',
      exceptionType: exception.runtimeType.toString(),
      message: _text(exception),
      stack: stack,
      reason: why.isEmpty ? null : why,
      fatal: fatal,
    );
  });

  /// Presents [details] with `FlutterError.presentError`, as Firebase
  /// Crashlytics does, and records it as a `flutter` crash: the exception
  /// as text, the context as `reason`, and the framework's information
  /// appended to it. Without a stack, the caller's stands in (see
  /// [detailsOrCaller]). Never throws.
  @keepFrame
  @keepFrameJs
  Future<void> recordFlutterError(
    FlutterErrorDetails details, {
    bool fatal = false,
  }) {
    final recorded = detailsOrCaller(details);
    return _guarded(() async {
      FlutterError.presentError(details);
      await _recordFlutter(recorded, fatal: fatal);
    });
  }

  /// Handles a message of the isolate error listener, `[error, stack]` as
  /// texts: records it as a fatal `dart` crash of type `IsolateError`, as
  /// the error's own type does not cross the port. An empty stack stays
  /// empty: the crash has no frames.
  @visibleForTesting
  void onIsolateError(Object? message) {
    if (message case [final Object? error, final Object? stack]) {
      unawaited(
        _guarded(
          () => _record(
            kind: 'dart',
            exceptionType: 'IsolateError',
            message: '$error',
            stack: StackTrace.fromString('${stack ?? ''}'),
            fatal: true,
          ),
        ),
      );
    }
  }

  /// Adds [message], cut to 1024 characters, to the last 64 log lines that
  /// go with every crash.
  void log(String message) =>
      _core.addLog(cutCharacters(message, CrashLimits.logLength));

  /// Sets the custom key [key] to [value], which goes with every crash: a
  /// string (cut to 1024 characters), a number or a boolean. A number the
  /// server cannot store as a double is kept as its text. Past 64 keys a
  /// new one is ignored, as in Firebase Crashlytics.
  ///
  /// Throws an [ArgumentError] when [key] is longer than 64 characters or
  /// [value] is of another type.
  void setCustomKey(String key, Object value) {
    if (key.runes.length > CrashLimits.keyLength) {
      throw ArgumentError.value(
        key,
        'key',
        'longer than ${CrashLimits.keyLength} characters',
      );
    }
    final stored =
        crashKeyValue(value) ??
        (throw ArgumentError.value(
          value,
          'value',
          'not a String, num or bool',
        ));
    final keys = _core.customKeys;
    if (!keys.containsKey(key) && keys.length >= CrashLimits.keys) {
      _print('custom key $key ignored: ${CrashLimits.keys} keys already set');
      return;
    }
    _core.setCustomKey(key, stored);
  }

  /// Whether crashes are sent (see `CrashlyticsCore.isEnabled`).
  bool get collectionEnabled => _core.isEnabled(CollectionKind.crash);

  /// Turns sending crashes on or off, for this and later launches.
  Future<void> setCollectionEnabled(bool enabled) =>
      _core.setEnabled(CollectionKind.crash, enabled);

  /// Whether crashes are queued and not sent yet.
  bool get hasUnsentReports =>
      _core.queuedItems.any((item) => item['type'] == 'crash');

  /// Sends the queued crashes once, even with collection off.
  Future<void> sendUnsentReports() => _core.sendHeldCrashes();

  /// Drops the queued crashes.
  Future<void> deleteUnsentReports() =>
      _core.removeQueued((item) => item['type'] == 'crash');

  /// Whether the previous run queued a fatal Dart crash, or a fatal native
  /// report from an earlier run was read at this launch.
  bool get crashedLastRun => _crashedLastRun || _nativeCrash;

  // Without a stack, the stack of the code that reported the error stands
  // in: FlutterError.reportError and the framework below it.
  @keepFrame
  @keepFrameJs
  void _onFlutterError(FlutterErrorDetails details) {
    final recorded = detailsOrCaller(details);
    // The previous handler (by default the console dump) presents it.
    unawaited(_guarded(() => _recordFlutter(recorded, fatal: false)));
    _previousFlutterError?.call(details);
  }

  bool _onPlatformError(Object error, StackTrace stack) {
    unawaited(_recordError(error, stack, fatal: true));
    _previousPlatformError?.call(error, stack);
    return true;
  }

  Future<void> _recordFlutter(
    FlutterErrorDetails details, {
    required bool fatal,
  }) {
    final why = [
      ?details.context?.toStringDeep(minLevel: DiagnosticLevel.info).trim(),
      for (final node in details.informationCollector?.call() ?? const [])
        _text(node),
    ].where((line) => line.isNotEmpty).join('\n');
    return _record(
      kind: 'flutter',
      exceptionType: details.exception.runtimeType.toString(),
      message: details.exceptionAsString(),
      stack: details.stack,
      reason: why.isEmpty ? null : why,
      fatal: fatal,
    );
  }

  Future<void> _record({
    required String kind,
    required String exceptionType,
    required String message,
    required StackTrace? stack,
    String? reason,
    required bool fatal,
  }) async {
    // Frames come from the text that is kept, so the item fits in one call.
    final text = cutUtf8(
      stack == null ? '' : '$stack',
      CrashLimits.stackTraceBytes,
    );
    final parsed = parseStackTrace(text);
    final item = await _core.record(
      'crash',
      crashFields(
        kind: kind,
        fatal: fatal,
        exceptionType: exceptionType,
        message: message,
        reason: reason,
        stackTrace: text.isEmpty ? null : text,
        frames: parsed.frames,
        inAppPackages: _inAppPackages,
        appPackage: _core.app.package,
        obfuscated: parsed.obfuscated,
        buildId: parsed.buildId,
        keys: _core.customKeys,
        logs: _core.logs,
        // An update may send it: the version and commit stay this build's.
        app: _core.appJson,
      ),
    );
    if (item == null || !fatal) return;
    await _core.prefs.setBool(_crashedKey, true);
    unawaited(_core.flush());
  }

  Future<void> _readNativeReports() async {
    final reports = await _core.native.pendingReports();
    final handled = <String>[];
    for (final report in reports) {
      final result = convertNativeReport(
        report.json,
        inAppPackages: _inAppPackages,
        releaseBuild: kReleaseMode,
        appPackage: _core.app.package,
      );
      final item = result.item;
      if (item == null) {
        _print('dropped native report ${report.id}: ${result.error}');
      } else {
        if (item['fatal'] == true) _nativeCrash = true;
        try {
          // Null: the core is gone; the report stays for the next launch.
          if (await _core.record('crash', item) == null) continue;
        } catch (error) {
          // An item the queue refuses now will be refused at every launch.
          _print('dropped native report ${report.id}: $error');
        }
      }
      handled.add(report.id);
    }
    if (handled.isNotEmpty) await _core.native.deleteReports(handled);
  }

  // Runs [body] in a zone where an error, thrown or asynchronous, is printed
  // and dropped, and where a nested call records nothing.
  Future<void> _guarded(Future<void> Function() body) {
    if (Zone.current[_recordingKey] == true) return Future.value();
    final done = Completer<void>();
    runZonedGuarded(
      () async {
        try {
          await body();
        } finally {
          done.complete();
        }
      },
      (error, stack) {
        if (kDebugMode) {
          debugPrint('supabase_crashlytics: recording failed: $error\n$stack');
        }
      },
      zoneValues: {_recordingKey: true},
    );
    return done.future;
  }

  void _print(String message) {
    if (kDebugMode || _core.options.debugPrintReports) {
      debugPrint('supabase_crashlytics: $message');
    }
  }

  // An object's text, even when its toString throws.
  static String _text(Object? object) {
    try {
      return '$object';
    } catch (_) {
      return Error.safeToString(object);
    }
  }
}
