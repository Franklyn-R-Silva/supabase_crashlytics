import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// A native crash report not deleted yet (docs/contract.md section 5.1).
@immutable
class PendingReport {
  /// The report [id], its file name without `.json`, and its [json].
  const PendingReport(this.id, this.json);

  /// What `NativeBridge.deleteReports` takes, even when [json] is corrupt.
  final String id;

  /// The report file's content, as written by the native handler.
  final String json;
}

/// The `supabase_crashlytics` method channel of docs/contract.md section 5.
///
/// Off Android and iOS every call is skipped. A failed call is printed in
/// debug and answered with an empty value, so a missing or broken native
/// side never stops the Dart side; only [crash] throws.
class NativeBridge {
  /// The bridge over [channel]. [supported] defaults to whether the app runs
  /// on Android or iOS.
  NativeBridge({
    this.channel = const MethodChannel('supabase_crashlytics'),
    bool? supported,
  }) : supported =
           supported ??
           (!kIsWeb &&
               (defaultTargetPlatform == TargetPlatform.android ||
                   defaultTargetPlatform == TargetPlatform.iOS));

  /// How long metadata changes are gathered before one `setMetadata`.
  static const metadataDelay = Duration(milliseconds: 250);

  /// The channel.
  final MethodChannel channel;

  /// Whether there is a native side to call.
  final bool supported;

  Timer? _metadataTimer;
  Map<String, Object?> Function()? _metadata;

  /// Installs the native crash handlers, and returns the `os_version`,
  /// `model` and `manufacturer` the native side reports, or null.
  Future<Map<Object?, Object?>?> initialize() =>
      _call('initialize', const {'reports_dir_name': 'supabase_crashlytics'});

  /// Sends [metadata] now, and drops a pending [scheduleMetadata].
  Future<void> setMetadata(Map<String, Object?> metadata) {
    _metadataTimer?.cancel();
    _metadataTimer = null;
    return _call<void>('setMetadata', metadata);
  }

  /// Sends what [metadata] returns [metadataDelay] from now. Calls made
  /// meanwhile ride along, so the native copy changes at most once per
  /// [metadataDelay] and always ends up with the latest values.
  void scheduleMetadata(Map<String, Object?> Function() metadata) {
    if (!supported) return;
    _metadata = metadata;
    _metadataTimer ??= Timer(metadataDelay, () {
      _metadataTimer = null;
      unawaited(setMetadata(_metadata!()));
    });
  }

  /// The native crash reports not deleted yet, oldest first. An entry that
  /// is not `{"id", "json"}` with two strings is skipped.
  Future<List<PendingReport>> pendingReports() async {
    final reports = <PendingReport>[];
    for (final entry in await _call<List<Object?>>('pendingReports') ?? []) {
      if (entry case {'id': final String id, 'json': final String json}) {
        reports.add(PendingReport(id, json));
      } else {
        debugPrint('supabase_crashlytics: skipped a pending report: $entry');
      }
    }
    return reports;
  }

  /// Deletes the native reports with [ids].
  Future<void> deleteReports(List<String> ids) =>
      _call<void>('deleteReports', {'ids': ids});

  /// Crashes the app natively with [kind] (`jvm`, `nsexception`, `signal` or
  /// `anr`), to test the handlers. Throws the native side's error, such as
  /// a `PlatformException` for a kind the platform does not have.
  Future<void> crash(String kind) async {
    if (supported) await channel.invokeMethod<void>('crash', {'kind': kind});
  }

  /// Cancels a scheduled [setMetadata].
  void dispose() {
    _metadataTimer?.cancel();
    _metadataTimer = null;
  }

  Future<T?> _call<T>(String method, [Object? arguments]) async {
    if (!supported) return null;
    try {
      return await channel.invokeMethod<T>(method, arguments);
    } catch (error) {
      debugPrint('supabase_crashlytics: native $method failed: $error');
      return null;
    }
  }
}
