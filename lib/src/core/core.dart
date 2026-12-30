import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart';

import 'device.dart';
import 'ids.dart';
import 'module.dart';
import 'native_bridge.dart';
import 'options.dart';
import 'queue.dart';
import 'uploader.dart';

/// Sends one batch (docs/contract.md section 2.1) to `crashlytics_ingest`
/// and returns the function's answer.
typedef Ingest = Future<Object?> Function(Map<String, Object?> batch);

/// The [Ingest] that calls `crashlytics_ingest` through [client].
Ingest supabaseIngest(SupabaseClient client) =>
    (batch) async => await client.rpc<Object?>(
      'crashlytics_ingest',
      params: {'p_batch': batch},
    );

/// The three kinds of data, each with its own consent switch.
enum CollectionKind {
  /// `crash` items.
  crash,

  /// `event`, `user_property` and `session` items.
  analytics,

  /// `trace` items.
  performance;

  /// The item types of docs/contract.md section 2.2, and their kind.
  static const ofType = {
    'session': analytics,
    'event': analytics,
    'user_property': analytics,
    'crash': crash,
    'trace': performance,
  };

  /// The kind of an item of [type]. Throws an [ArgumentError] for a type
  /// that is not in [ofType].
  static CollectionKind of(String type) =>
      ofType[type] ??
      (throw ArgumentError.value(type, 'type', 'not an item type'));
}

/// A session: from a cold start, or from coming back after
/// `CrashlyticsOptions.sessionTimeout` in the background, until the next.
@immutable
class CrashlyticsSession {
  /// The session [id], started at [startedAt].
  const CrashlyticsSession({required this.id, required this.startedAt});

  /// A UUID v4: the `session_id` of every item recorded in the session.
  final String id;

  /// When it started, by [CrashlyticsCore.now].
  final DateTime startedAt;
}

/// The plumbing every module shares: the install and session ids, the queue
/// and its uploader, consent, device and app info, the state copied into
/// native reports, and the native bridge (docs/contract.md sections 1, 2.4,
/// 4 and 5).
///
/// `SupabaseCrashlytics.initialize` creates one with [supabaseIngest] and
/// [start]s it; tests create one with a fake [Ingest], [now] and [random].
/// The members a module uses are documented as callable only after [start]
/// has attached it, that is from [CrashlyticsModule.attach] on.
class CrashlyticsCore {
  /// A core that sends through [ingest].
  ///
  /// The rest is for tests: [native] defaults to the method channel,
  /// [appInfo] to `package_info_plus`, [deviceInfo] to
  /// [DeviceInfo.fromDart] completed by the native `initialize`, [now] to
  /// `DateTime.now`, [random] to `Random.secure()`, and [appStartedAt] to
  /// the time this core is created.
  CrashlyticsCore({
    required Ingest ingest,
    this.options = const CrashlyticsOptions(),
    NativeBridge? native,
    AppInfo? appInfo,
    DeviceInfo? deviceInfo,
    DateTime Function()? now,
    Random? random,
    DateTime? appStartedAt,
  }) : _ingest = ingest,
       native = native ?? NativeBridge(),
       _appInfo = appInfo,
       _deviceInfo = deviceInfo,
       now = now ?? DateTime.now,
       random = random ?? Random.secure() {
    this.appStartedAt = appStartedAt ?? this.now();
  }

  /// The prefix of every shared_preferences key of the package.
  static const prefsPrefix = 'supabase_crashlytics.';

  /// The path of the ingest call, which the HTTP metrics never record
  /// (docs/contract.md section 7).
  static const ingestPath = '/rest/v1/rpc/crashlytics_ingest';

  /// The version of the contract sent as `v`.
  static const contractVersion = 1;

  /// How many sendable items make a flush start at once.
  static const flushAtCount = 50;

  /// How long one ingest call may take before it counts as failed.
  static const callTimeout = Duration(seconds: 10);

  /// The longest user id.
  static const maxUserIdLength = 256;

  /// How many log lines [logs] keeps.
  static const maxLogs = 64;

  static CrashlyticsCore? _current;

  /// The core that finished [start] last, or null before that and after its
  /// [dispose].
  static CrashlyticsCore? get current => _current;

  /// [current], or a [StateError] that tells the app to initialize first.
  static CrashlyticsCore get instance =>
      _current ??
      (throw StateError(
        'supabase_crashlytics is not initialized: await '
        'SupabaseCrashlytics.initialize(client) before using it.',
      ));

  /// The options `SupabaseCrashlytics.initialize` was given.
  final CrashlyticsOptions options;

  /// The method channel: `pendingReports`, `deleteReports` and `crash` are
  /// for the modules; the core sends `initialize` and `setMetadata` itself.
  final NativeBridge native;

  /// The clock of every timestamp and timeout decision.
  final DateTime Function() now;

  /// The source of ids, backoff jitter and sampling.
  final Random random;

  /// When `main()` started: when `SupabaseCrashlytics.markAppStart()` was
  /// called, or when initialization began if it was not.
  late final DateTime appStartedAt;

  final Ingest _ingest;
  final AppInfo? _appInfo;
  final DeviceInfo? _deviceInfo;

  late final SharedPreferences _prefs;
  late final ItemQueue _queue;
  late final AppInfo _app;
  late final DeviceInfo _device;
  late String _installId;
  String? _userId;
  late CrashlyticsSession _session;
  late int _envelopeBytes;
  final _keys = <String, Object>{};
  final _logs = ListQueue<Map<String, Object?>>();
  String? _route;
  final _routes = StreamController<String?>.broadcast();
  List<CrashlyticsModule> _modules = const [];
  AppLifecycleListener? _lifecycle;
  AppLifecycleState? _lastState;
  DateTime? _backgroundSince;
  Timer? _flushTimer;
  Timer? _waitTimer;
  int _failures = 0;
  Future<void>? _flushing;
  bool _flushAgain = false;
  final _released = Set<QueuedItem>.identity();
  bool _started = false;
  bool _loaded = false;
  bool _ready = false;
  bool _disposed = false;

  /// The shared_preferences instance; keys are [prefsPrefix] + name, see
  /// [prefsKey].
  SharedPreferences get prefs => _prefs;

  /// The full shared_preferences key of [name], such as
  /// `supabase_crashlytics.crashed_last_run`.
  static String prefsKey(String name) => '$prefsPrefix$name';

  /// The app that runs: version, build and package.
  AppInfo get app => _app;

  /// The device it runs on.
  DeviceInfo get device => _device;

  /// The install id, a UUID v4 made on first launch.
  String get installId => _installId;

  /// The current session.
  CrashlyticsSession get session => _session;

  /// The modules [start] attached, in order.
  List<CrashlyticsModule> get modules => _modules;

  /// The attached module of type [T]. Throws a [StateError] if there is none.
  T module<T extends CrashlyticsModule>() => _modules.whereType<T>().first;

  /// Reads the stored state, the app and device info, starts the first
  /// session, attaches [modules] in order, and then sends what an earlier
  /// run left in the queue.
  Future<void> start(List<CrashlyticsModule> modules) async {
    if (_started) throw StateError('This CrashlyticsCore was started already.');
    _started = true;
    _prefs = await SharedPreferences.getInstance();
    _queue = ItemQueue(_prefs, key: prefsKey('queue'))..load();
    _loaded = true;
    // A type from another version of the package, and what consent turned
    // off since, is not sent.
    var dropped = _queue.removeWhere(
      (item) => !CollectionKind.ofType.containsKey(item['type']),
    );
    for (final kind in [CollectionKind.analytics, CollectionKind.performance]) {
      if (!isEnabled(kind)) dropped += _dropKind(kind);
    }
    _userId = _prefs.getString(prefsKey('user_id'));
    final storedId = _prefs.getString(prefsKey('install_id'));
    _installId = storedId ?? uuidV4(random);
    if (storedId == null) {
      await _prefs.setString(prefsKey('install_id'), _installId);
    }
    _printInstallId();
    _app = _appInfo ?? await AppInfo.load();
    final nativeInfo = await native.initialize();
    _device = (_deviceInfo ?? DeviceInfo.fromDart()).withNative(nativeInfo);
    _envelopeBytes = utf8.encode(jsonEncode(_batch(const []))).length;
    await _newSession();
    if (dropped > 0) await _queue.save();
    _modules = List.unmodifiable(modules);
    _ready = true;
    for (final module in _modules) {
      await _guard('attach', () => module.attach(this));
    }
    _lifecycle = AppLifecycleListener(onStateChange: _onLifecycle);
    _current = this;
    _each('onSessionStart', (module) => module.onSessionStart(_session));
    await native.setMetadata(metadata);
    if (_sendable().isNotEmpty) unawaited(flush());
  }

  /// Queues an item of [type] (`session`, `event`, `user_property`, `crash`
  /// or `trace`) with [fields], stores the queue, and returns the item as
  /// queued; null when collection of its kind is off or the core is
  /// disposed.
  ///
  /// `id` (a new UUID), `session_id` (the current session), `at` (now) and
  /// `user_id` ([userId]) are added unless [fields] has them; `session_id`
  /// and `user_id` may be given as null. `type` always comes from [type].
  /// A `session` item's `id` and `session_id` are the same: either one
  /// given sets both, and neither means the current session. An item with
  /// the `id` of a queued one replaces it.
  ///
  /// Crashes are recorded even with crash collection off, and kept unsent
  /// until [sendHeldCrashes] or collection is turned on. When the queue is
  /// full, older items are dropped (see `ItemQueue.dropOrder`). The flush
  /// triggers then apply: [flushAtCount] sendable items start a flush, or any
  /// with `CrashlyticsOptions.debugView`, and otherwise the first unsent item
  /// starts the `flushInterval` timer.
  ///
  /// Throws an [ArgumentError] for an unknown [type], an `id` that is not a
  /// string, a `session` whose `id` and `session_id` differ, [fields] that
  /// are not JSON, or an item too large to fit in one ingest call, and a
  /// [StateError] before [start].
  Future<Map<String, Object?>?> record(
    String type,
    Map<String, Object?> fields,
  ) async {
    final kind = CollectionKind.of(type);
    if (_disposed) return null;
    if (!_ready) throw StateError('CrashlyticsCore.record before start.');
    if (kind != CollectionKind.crash && !isEnabled(kind)) return null;
    if (type == 'session') {
      final id = fields['id'] ?? fields['session_id'] ?? _session.id;
      if ((fields['session_id'] ?? id) != id) {
        throw ArgumentError.value(fields, 'fields', 'id != session_id');
      }
      fields = {...fields, 'id': id, 'session_id': id};
    }
    final item = <String, Object?>{
      'type': type,
      'id': fields['id'] ?? uuidV4(random),
      'session_id': fields.containsKey('session_id')
          ? fields['session_id']
          : _session.id,
      'at': fields['at'] ?? isoTimestamp(now()),
      'user_id': fields.containsKey('user_id') ? fields['user_id'] : _userId,
    };
    for (final MapEntry(:key, :value) in fields.entries) {
      if (key == 'type' || (value == null && item.containsKey(key))) continue;
      item[key] = value;
    }
    if (item['id'] is! String) {
      throw ArgumentError.value(item['id'], 'fields', 'id is not a string');
    }
    final String json;
    try {
      json = jsonEncode(item);
    } on JsonUnsupportedObjectError catch (error) {
      throw ArgumentError.value(
        fields,
        'fields',
        'holds ${error.unsupportedObject.runtimeType}, which is not JSON',
      );
    }
    final bytes = utf8.encode(json).length;
    if (_envelopeBytes + bytes > maxBytesPerCall) {
      throw ArgumentError.value(
        type,
        'type',
        'item of $bytes bytes does not fit in one ingest call',
      );
    }
    final entry = _queue.add(item, json, bytes);
    if (options.debugPrintReports) {
      debugPrint('supabase_crashlytics: queued $json');
    }
    await _queue.save();
    _scheduleFlush();
    return entry.item;
  }

  /// Sends the sendable queue now, in calls of at most 500 items and 900
  /// KiB, after every module's [CrashlyticsModule.onFlush].
  ///
  /// One flush runs at a time: a call during a flush gets the running one,
  /// which then runs once more for what was recorded meanwhile. While a
  /// backoff or a `retry_after_s` wait is pending this does nothing: the
  /// timer of that wait sends, unless [now] ends the wait first: only
  /// `FakeCrashlyticsBackend.flush` does, for a test that goes back online.
  /// Never throws: a failed call keeps its items.
  Future<void> flush({bool now = false}) {
    if (now) {
      _waitTimer?.cancel();
      _waitTimer = null;
    }
    if (!_ready || _disposed || _waitTimer != null) return Future.value();
    final running = _flushing;
    if (running != null) {
      _flushAgain = true;
      return running;
    }
    _flushTimer?.cancel();
    _flushTimer = null;
    // A microtask, so that a module calling flush from onFlush joins this
    // one instead of starting a second.
    return _flushing = Future.microtask(_flushLoop)
        .catchError(_printError)
        .whenComplete(() {
          _flushing = null;
          _scheduleFlush();
        });
  }

  /// Makes the crashes queued now sendable once, even with crash collection
  /// off, and flushes. Crashes recorded later are held again.
  Future<void> sendHeldCrashes() {
    _released.addAll(_queue.entries.where((entry) => entry.type == 'crash'));
    return flush();
  }

  /// The queued items, oldest first, held crashes included.
  List<Map<String, Object?>> get queuedItems => [
    for (final entry in _queue.entries) entry.item,
  ];

  /// Removes the queued items [test] is true for, stores the queue, and
  /// returns how many were removed. An item in a call already on the wire
  /// may still arrive; the calls a running flush has not started leave it
  /// out.
  Future<int> removeQueued(
    bool Function(Map<String, Object?> item) test,
  ) async {
    final removed = _queue.removeWhere(test);
    if (removed > 0) await _queue.save();
    return removed;
  }

  /// Whether collection of [kind] is on: the value last given to
  /// [setEnabled] on this device, or else the option of `initialize`.
  bool isEnabled(CollectionKind kind) =>
      _prefs.getBool(prefsKey('consent.${kind.name}')) ??
      switch (kind) {
        CollectionKind.crash => options.crashCollectionEnabled,
        CollectionKind.analytics => options.analyticsCollectionEnabled,
        CollectionKind.performance => options.performanceCollectionEnabled,
      };

  /// Turns collection of [kind] on or off and stores the choice.
  ///
  /// Turning analytics or performance off drops the queued items of that
  /// kind; turning crashes on makes the held crashes sendable. Modules hear
  /// of a change through [CrashlyticsModule.onConsentChange].
  Future<void> setEnabled(CollectionKind kind, bool enabled) async {
    final changed = isEnabled(kind) != enabled;
    await _prefs.setBool(prefsKey('consent.${kind.name}'), enabled);
    if (!enabled && kind != CollectionKind.crash && _dropKind(kind) > 0) {
      await _queue.save();
    }
    if (changed) {
      _each(
        'onConsentChange',
        (module) => module.onConsentChange(kind, enabled),
      );
    }
    _scheduleFlush();
  }

  /// The user id set last, kept across launches, or null.
  String? get userId => _userId;

  /// Sets the user id copied onto every item recorded from now on, and into
  /// native reports; null clears it. Throws an [ArgumentError] when [id] is
  /// longer than [maxUserIdLength].
  Future<void> setUserId(String? id) async {
    if (id != null && id.length > maxUserIdLength) {
      throw ArgumentError.value(
        id,
        'id',
        'longer than $maxUserIdLength characters',
      );
    }
    _userId = id;
    _metadataChanged();
    if (id == null) {
      await _prefs.remove(prefsKey('user_id'));
    } else {
      await _prefs.setString(prefsKey('user_id'), id);
    }
  }

  /// Replaces the install id with a new one, kept from now on, and starts a
  /// new session for it ([CrashlyticsModule.onSessionStart]): the server
  /// ignores a session sent again from another install. Items already
  /// queued are sent under the new id.
  Future<void> resetInstallId() async {
    _installId = uuidV4(random);
    _printInstallId();
    final stored = _newSession();
    _metadataChanged();
    _each('onSessionStart', (module) => module.onSessionStart(_session));
    await _prefs.setString(prefsKey('install_id'), _installId);
    await stored;
  }

  /// The custom keys of this run, for crash items and native reports. Not
  /// kept across launches.
  Map<String, Object> get customKeys => UnmodifiableMapView(_keys);

  /// Sets the custom key [key] to [value]. The core stores it as given: the
  /// caller checks it against the contract's limits.
  void setCustomKey(String key, Object value) {
    _keys[key] = value;
    _metadataChanged();
  }

  /// The last [maxLogs] log lines of this run, oldest first, each
  /// `{"at", "message"}`.
  List<Map<String, Object?>> get logs => List.unmodifiable(_logs);

  /// Adds a log line with [message] stamped now, dropping the oldest beyond
  /// [maxLogs]. The caller cuts [message] to the contract's length.
  void addLog(String message) {
    _logs.add({'at': isoTimestamp(now()), 'message': message});
    if (_logs.length > maxLogs) _logs.removeFirst();
    _metadataChanged();
  }

  /// The payload of the native `setMetadata`: what a native report written
  /// now copies.
  Map<String, Object?> get metadata => {
    'install_id': _installId,
    'session_id': _session.id,
    'user_id': _userId,
    'keys': Map.of(_keys),
    'logs': List.of(_logs),
    'app': appJson,
  };

  /// [app] with the revision it was built from: the contract's `app`.
  Map<String, Object?> get appJson => {
    ..._app.toJson(),
    'revision': ?appRevision(options.sourceRevision),
  };

  /// The name of the route on screen, as the navigator observer reported
  /// it; null for an unnamed route or before the first report.
  String? get currentRoute => _route;

  /// Reports the route on screen: the navigator observer calls it on push,
  /// pop and replace, with null for an unnamed route. [routeChanges] emits
  /// when [name] differs from [currentRoute].
  void setCurrentRoute(String? name) {
    if (name == _route) return;
    _route = name;
    if (!_routes.isClosed) _routes.add(name);
  }

  /// Every change of [currentRoute], as it happens. A broadcast stream,
  /// closed by [dispose].
  Stream<String?> get routeChanges => _routes.stream;

  /// Stops every timer, the lifecycle listener and the modules (in reverse
  /// order), waits for a flush or a write in progress, and clears [current].
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _flushTimer?.cancel();
    _waitTimer?.cancel();
    _flushTimer = _waitTimer = null;
    _lifecycle?.dispose();
    native.dispose();
    await _flushing;
    for (final module in _modules.reversed) {
      await _guard('dispose', module.dispose);
    }
    if (_loaded) await _queue.save().catchError(_printError);
    await _routes.close();
    if (identical(_current, this)) _current = null;
  }

  Map<String, Object?> _batch(List<Map<String, Object?>> items) => {
    'v': contractVersion,
    'install_id': _installId,
    'app': appJson,
    'device': _device.toJson(),
    'items': items,
  };

  int _dropKind(CollectionKind kind) => _queue.removeWhere(
    (item) => CollectionKind.of(item['type'] as String) == kind,
  );

  Future<void> _newSession() {
    final started = now();
    _session = CrashlyticsSession(id: uuidV4(random), startedAt: started);
    return _touchSession();
  }

  Future<void> _touchSession() => _prefs.setString(
    prefsKey('session'),
    jsonEncode({'id': _session.id, 'last_seen': isoTimestamp(now())}),
  );

  void _onLifecycle(AppLifecycleState state) {
    if (_disposed) return;
    // hidden also comes after paused, on the way back to the foreground.
    final background =
        state == AppLifecycleState.paused ||
        (state == AppLifecycleState.hidden &&
            _lastState != AppLifecycleState.paused);
    _lastState = state;
    if (background) {
      _backgroundSince ??= now();
      unawaited(_touchSession().catchError(_printError));
    } else if (state == AppLifecycleState.resumed) {
      final since = _backgroundSince;
      _backgroundSince = null;
      if (since != null && now().difference(since) >= options.sessionTimeout) {
        unawaited(_newSession().catchError(_printError));
        _metadataChanged();
        _each('onSessionStart', (module) => module.onSessionStart(_session));
      }
    }
    _each('onLifecycleChange', (module) => module.onLifecycleChange(state));
    if (background) unawaited(flush());
  }

  void _metadataChanged() {
    if (_ready && !_disposed) native.scheduleMetadata(() => metadata);
  }

  bool _isSendable(QueuedItem entry) =>
      entry.type != 'crash' ||
      _released.contains(entry) ||
      isEnabled(CollectionKind.crash);

  List<QueuedItem> _sendable() => _queue.entries.where(_isSendable).toList();

  void _scheduleFlush() {
    if (!_ready || _disposed || _waitTimer != null || _flushing != null) {
      return;
    }
    final sendable = _sendable().length;
    if (sendable >= (options.debugView ? 1 : flushAtCount)) {
      unawaited(flush());
    } else if (sendable > 0) {
      _flushTimer ??= Timer(options.flushInterval, () {
        _flushTimer = null;
        unawaited(flush());
      });
    }
  }

  Future<void> _flushLoop() async {
    do {
      _flushAgain = false;
      for (final module in _modules) {
        await _guard('onFlush', module.onFlush);
      }
      for (final call in splitIntoCalls(_sendable(), _envelopeBytes)) {
        if (_disposed || !await _send(call)) return;
      }
    } while (_flushAgain && !_disposed);
  }

  /// Sends one call of the [planned] entries still queued and sendable;
  /// false when the flush must stop and wait.
  Future<bool> _send(List<QueuedItem> planned) async {
    // The app may have dropped or held items (consent off, a reset) since
    // the flush planned its calls.
    final queued = _queue.entries.toSet();
    final entries = [
      for (final entry in planned)
        if (queued.contains(entry) && _isSendable(entry)) entry,
    ];
    if (entries.isEmpty) return true;
    final Object? answer;
    try {
      answer = await _ingest(
        sanitizeJson(_batch([for (final entry in entries) entry.item]))!
            as Map<String, Object?>,
      ).timeout(callTimeout);
    } on TimeoutException catch (error) {
      // A call too big for a slow link times out on every retry; smaller
      // ones can fit.
      return _sendHalves(entries, error);
    } on PostgrestException catch (error) {
      // A statement timeout: the same batch would time out again.
      if (error.code == '57014') return _sendHalves(entries, error);
      if (!_refusedForGood.contains(error.code)) return _backOff(error);
      // Retrying the same batch can only fail again.
      _print('ingest refused ${entries.length} items: ${error.message}');
      await _sent(entries);
      return true;
    } catch (error) {
      return _backOff(error);
    }
    if (answer is! Map) return _backOff('unexpected answer $answer');
    _failures = 0;
    if (answer['retry_after_s'] case final num seconds) {
      _print('rate limited for $seconds s');
      _wait(Duration(milliseconds: max(1000, (seconds * 1000).ceil())));
      return false;
    }
    if (answer['rejected'] case final List<Object?> rejected
        when rejected.isNotEmpty) {
      _print('ingest rejected $rejected');
    }
    if (options.debugPrintReports) {
      debugPrint('supabase_crashlytics: sent ${entries.length} items: $answer');
    }
    await _sent(entries);
    return true;
  }

  /// The errors after which a call is dropped: the batch refused as a whole
  /// (22023), or text jsonb cannot hold (22P02, 22P05), which
  /// [sanitizeJson] removes, should one get through anyway.
  static const _refusedForGood = {'22023', '22P02', '22P05'};

  /// Sends [entries] again in two halves, each split again on another
  /// timeout. One item that still times out alone is dropped after a
  /// statement timeout, and kept and backed off after a client timeout,
  /// which a slow or dead link causes, not the item.
  ///
  /// shortcut: an item that alone never fits the link within [callTimeout]
  /// holds back the items after it in its half; give the timeout room to
  /// grow with the call's size if that shows up on 2G links.
  Future<bool> _sendHalves(List<QueuedItem> entries, Object error) async {
    if (entries.length == 1) {
      if (error is! PostgrestException) return _backOff(error);
      _print('dropped an item the database timed out on: ${error.message}');
      await _sent(entries);
      return true;
    }
    final half = entries.length ~/ 2;
    return await _send(entries.sublist(0, half)) &&
        await _send(entries.sublist(half));
  }

  Future<void> _sent(List<QueuedItem> entries) {
    _queue.removeEntries(entries);
    _released.removeAll(entries);
    return _queue.save();
  }

  bool _backOff(Object error) {
    _failures++;
    final delay = backoffDelay(_failures, random);
    _print('ingest failed ($error); retrying in ${delay.inSeconds} s');
    _wait(delay);
    return false;
  }

  void _wait(Duration delay) {
    if (_disposed) return;
    _waitTimer = Timer(delay, () {
      _waitTimer = null;
      unawaited(flush());
    });
  }

  void _print(String message) {
    if (kDebugMode || options.debugPrintReports) {
      debugPrint('supabase_crashlytics: $message');
    }
  }

  void _printInstallId() {
    if (options.debugView) {
      debugPrint('supabase_crashlytics: install id $_installId');
    }
  }

  void _printError(Object error) => debugPrint('supabase_crashlytics: $error');

  void _each(String hook, void Function(CrashlyticsModule module) call) {
    for (final module in _modules) {
      try {
        call(module);
      } catch (error, stack) {
        debugPrint(
          'supabase_crashlytics: $hook of $module failed: $error\n$stack',
        );
      }
    }
  }

  Future<void> _guard(String hook, Future<void> Function() call) async {
    try {
      await call();
    } catch (error, stack) {
      debugPrint('supabase_crashlytics: $hook failed: $error\n$stack');
    }
  }
}
