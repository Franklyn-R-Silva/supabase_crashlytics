import Foundation

#if canImport(supabase_crashlytics_native)
  import supabase_crashlytics_native
#endif

/// The process-wide crash handlers behind the method channel of docs/contract.md
/// section 5: the NSException handler and the C signal handler of `src/`.
enum NativeCrash {
  /// The report files, once `install` succeeded.
  private(set) static var store: ReportStore?

  /// Deletes reports older than 30 days and installs both handlers. Later calls
  /// (a hot restart, a second engine) keep the first installation.
  static func install(reportsDirName: String) throws {
    if store != nil { return }
    let reports = try ReportStore(dirName: reportsDirName)
    reports.deleteOlderThan(ReportStore.maxAge)
    ExceptionHandler.install(store: reports)
    let status = sbc_install(reports.directory.path)
    if status != 0 {
      // Uncaught exceptions are still reported; only signals are not.
      NSLog("supabase_crashlytics: the signal handler was not installed (%d)", status)
    }
    store = reports
  }

  /// Replaces the metadata both handlers copy into reports. Returns false, and
  /// keeps the previous copy, when `arguments` is not a JSON object.
  static func setMetadata(_ arguments: Any?) -> Bool {
    guard let metadata = arguments as? [String: Any],
      JSONSerialization.isValidJSONObject(metadata),
      let data = try? JSONSerialization.data(withJSONObject: metadata, options: []),
      let json = String(data: data, encoding: .utf8)
    else {
      return false
    }
    ExceptionHandler.metadata = metadata
    sbc_set_metadata(json)
    // Picks up the images loaded since the last call (see src/sbc_images_apple.c).
    sbc_refresh_images()
    return true
  }

  /// The `crash` test helper: crashes the process on purpose. Returns false,
  /// without crashing, for a kind iOS does not have (`jvm`, `anr`).
  static func crashForTest(kind: String) -> Bool {
    switch kind {
    case "nsexception":
      NSException(
        name: NSExceptionName("SupabaseCrashlyticsTestException"),
        reason: "crash(kind: nsexception) from supabase_crashlytics", userInfo: nil
      ).raise()
    case "signal":
      // A real fault rather than raise(), so the report has a fault address as in
      // a real crash.
      UnsafeMutablePointer<Int>(bitPattern: 0x10)?.pointee = 0
    default:
      return false
    }
    return true
  }
}
