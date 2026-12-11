import Flutter
import UIKit
import XCTest

@testable import supabase_crashlytics

class RunnerTests: XCTestCase {

  func testInitializeReportsTheDevice() {
    let plugin = SupabaseCrashlyticsPlugin()
    let call = FlutterMethodCall(
      methodName: "initialize", arguments: ["reports_dir_name": "supabase_crashlytics"])

    let answered = expectation(description: "result block must be called.")
    plugin.handle(call) { result in
      let info = result as! [String: String]
      XCTAssertEqual(info["os_version"], UIDevice.current.systemVersion)
      XCTAssertEqual(info["manufacturer"], "Apple")
      XCTAssertFalse(info["model"]!.isEmpty)
      answered.fulfill()
    }
    waitForExpectations(timeout: 1)
  }

  func testSetMetadataKeepsThePayload() {
    let plugin = SupabaseCrashlyticsPlugin()
    let call = FlutterMethodCall(methodName: "setMetadata", arguments: ["install_id": "8f1c"])

    plugin.handle(call) { result in XCTAssertNil(result) }

    XCTAssertEqual(plugin.metadata?["install_id"] as? String, "8f1c")
  }
}
