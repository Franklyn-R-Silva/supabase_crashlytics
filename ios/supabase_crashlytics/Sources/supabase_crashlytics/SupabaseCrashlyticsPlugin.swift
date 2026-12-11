import Flutter
import UIKit

/// The `supabase_crashlytics` method channel of docs/contract.md section 5.
public class SupabaseCrashlyticsPlugin: NSObject, FlutterPlugin {
  /// The last `setMetadata` payload, which the crash handlers copy into reports.
  private(set) var metadata: [String: Any]?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "supabase_crashlytics", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(SupabaseCrashlyticsPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "initialize":
      result([
        "os_version": UIDevice.current.systemVersion,
        "model": Self.machine(),
        "manufacturer": "Apple",
      ])
    case "setMetadata":
      metadata = call.arguments as? [String: Any]
      result(nil)
    case "pendingReports":
      // [{"id", "json"}], oldest first.
      result([[String: String]]())
    case "deleteReports":
      result(nil)
    case "crash":
      result(
        FlutterError(code: "unimplemented", message: "crash is not implemented yet", details: nil))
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
