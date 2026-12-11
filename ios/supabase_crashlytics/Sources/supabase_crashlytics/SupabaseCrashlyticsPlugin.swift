import Flutter
import UIKit

/// The `supabase_crashlytics` method channel of docs/contract.md section 5.
public class SupabaseCrashlyticsPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "supabase_crashlytics", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(SupabaseCrashlyticsPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any]
    switch call.method {
    case "initialize":
      do {
        try NativeCrash.install(
          reportsDirName: arguments?["reports_dir_name"] as? String ?? "supabase_crashlytics")
      } catch {
        // The device info is still worth having without the crash handlers.
        NSLog("supabase_crashlytics: the crash handlers were not installed: %@", "\(error)")
      }
      result([
        "os_version": UIDevice.current.systemVersion,
        "model": Self.machine(),
        "manufacturer": "Apple",
      ])
    case "setMetadata":
      result(
        NativeCrash.setMetadata(call.arguments)
          ? nil
          : FlutterError(
            code: "invalid-argument", message: "setMetadata takes a JSON object", details: nil))
    case "pendingReports":
      result(NativeCrash.store?.pending() ?? [])
    case "deleteReports":
      NativeCrash.store?.delete(ids: arguments?["ids"] as? [String] ?? [])
      result(nil)
    case "crash":
      let kind = arguments?["kind"] as? String ?? ""
      result(
        NativeCrash.crashForTest(kind: kind)
          ? nil
          : FlutterError(code: "unsupported", message: "iOS has no \(kind) crash", details: nil))
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// `iPhone15,2`: UIDevice.model only says "iPhone".
  static func machine() -> String {
    var info = utsname()
    uname(&info)
    return withUnsafeBytes(of: info.machine) { bytes in
      String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
  }
}
