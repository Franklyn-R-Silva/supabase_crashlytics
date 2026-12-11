/// The web has no isolate error listener: uncaught errors reach
/// `PlatformDispatcher.onError` instead. Does nothing.
void Function() listenToIsolateErrors(
  void Function(Object? message) onMessage,
) => () {};
