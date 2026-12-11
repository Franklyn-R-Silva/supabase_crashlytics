import Foundation

#if canImport(supabase_crashlytics_native)
  // SwiftPM builds the C in its own target; CocoaPods builds it into this module.
  import supabase_crashlytics_native
#endif

/// Writes an `nsexception` report (docs/contract.md section 5.1) for an uncaught
/// Objective-C exception, then hands the exception to the handler installed before.
enum ExceptionHandler {
  private static var store: ReportStore?
  private static var previous: (@convention(c) (NSException) -> Void)?
  private static var previousAbort = sigaction()
  private static let lock = NSLock()
  private static var lastMetadata: [String: Any] = [:]

  /// The last `setMetadata` payload, copied into every report, `{}` before the
  /// first one. It is set on the main thread and read on whichever thread threw.
  static var metadata: [String: Any] {
    get {
      lock.lock()
      defer { lock.unlock() }
      return lastMetadata
    }
    set {
      lock.lock()
      lastMetadata = newValue
      lock.unlock()
    }
  }

  /// Installs the handler. Call it once per process and before `sbc_install`, so
  /// the SIGABRT action saved here is the one from before the signal handler.
  static func install(store: ReportStore) {
    self.store = store
    previous = NSGetUncaughtExceptionHandler()
    sigaction(SIGABRT, nil, &previousAbort)
    NSSetUncaughtExceptionHandler { exception in ExceptionHandler.handle(exception) }
  }

  private static func handle(_ exception: NSException) {
    if let store = store {
      _ = try? write(exception, to: store)
    }
    // The runtime aborts after this: with the signal handler still on SIGABRT the
    // same crash would get a second report.
    sigaction(SIGABRT, &previousAbort, nil)
    previous?(exception)
  }

  /// Writes the report of `exception` into `store` and returns its id.
  @discardableResult
  static func write(_ exception: NSException, to store: ReportStore, now: Date = Date()) throws
    -> String
  {
    let id = UUID().uuidString.lowercased()
    let report = makeReport(exception, id: id, now: now)
    // JSONSerialization raises an Objective-C exception on an invalid object,
    // which inside this handler would lose the report.
    guard JSONSerialization.isValidJSONObject(report) else {
      throw CocoaError(.coderInvalidValue)
    }
    try store.write(id: id, json: JSONSerialization.data(withJSONObject: report, options: []))
    return id
  }

  static func makeReport(_ exception: NSException, id: String, now: Date) -> [String: Any] {
    let none = NSNull()
    var frames: [[String: Any]] = []
    var images: [[String: Any]] = []
    var seen = Set<UInt>()
    for number in exception.callStackReturnAddresses {
      let address = number.uintValue
      var info = Dl_info()
      guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0,
        let header = info.dli_fbase, let path = info.dli_fname
      else {
        frames.append([
          "module": none, "address": hex(address), "offset": none,
          "symbol": none, "file": none, "line": none,
        ])
        continue
      }
      let base = UInt(bitPattern: header)
      // The full path, as in the signal handler's images: the Dart side marks
      // frames in-app by path.
      let module = String(cString: path)
      frames.append([
        "module": module, "address": hex(address), "offset": hex(address &- base),
        "symbol": none, "file": none, "line": none,
      ])
      if seen.insert(base).inserted {
        images.append([
          "name": module, "base": hex(base), "build_id": buildId(ofImageAt: header),
        ])
      }
    }
    let thread: String = Thread.isMainThread ? "main" : (Thread.current.name ?? "")
    let message: Any = exception.reason ?? none
    return [
      "v": 1,
      "id": id,
      "kind": "nsexception",
      "fatal": true,
      "at_ms": Int64((now.timeIntervalSince1970 * 1000).rounded()),
      "exception_type": exception.name.rawValue,
      "message": message,
      "thread": thread,
      "stack_trace": exception.callStackSymbols.joined(separator: "\n"),
      "frames": frames,
      "images": images,
      "metadata": metadata,
    ]
  }

  /// The image's LC_UUID as 32 lowercase hex characters, or null without one.
  static func buildId(ofImageAt header: UnsafeRawPointer) -> Any {
    var uuid = [UInt8](repeating: 0, count: 16)
    if sbc_macho_uuid(header, &uuid) == 0 {
      return NSNull()
    }
    return uuid.map { String(format: "%02x", $0) }.joined()
  }

  private static func hex(_ value: UInt) -> String {
    return "0x" + String(value, radix: 16)
  }
}
