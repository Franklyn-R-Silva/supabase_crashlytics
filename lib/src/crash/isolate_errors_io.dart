import 'dart:isolate';

/// Calls [onMessage] with each error the current isolate does not handle,
/// as `[error, stack trace]` texts, and returns what stops it.
void Function() listenToIsolateErrors(
  void Function(Object? message) onMessage,
) {
  final port = RawReceivePort(onMessage);
  Isolate.current.addErrorListener(port.sendPort);
  return () {
    Isolate.current.removeErrorListener(port.sendPort);
    port.close();
  };
}
