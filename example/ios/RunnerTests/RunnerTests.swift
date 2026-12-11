import Flutter
import UIKit
import XCTest

@testable import supabase_crashlytics

// The example app is the test host: its Dart side may already have called
// initialize, so these tests never depend on the handlers being installed or
// not, and set the shared state they check.

class PluginTests: XCTestCase {
  override func tearDown() {
    ExceptionHandler.metadata = [:]
  }

  private func answer(_ method: String, _ arguments: Any? = nil) -> Any? {
    var answer: Any?
    var answered = false
    let call = FlutterMethodCall(methodName: method, arguments: arguments)
    SupabaseCrashlyticsPlugin().handle(call) { result in
      answer = result
      answered = true
    }
    XCTAssertTrue(answered, method)
    return answer
  }

  func testInitializeInstallsTheHandlersAndReportsTheDevice() throws {
    let info = try XCTUnwrap(
      answer("initialize", ["reports_dir_name": "supabase_crashlytics"]) as? [String: String])

    XCTAssertEqual(info["os_version"], UIDevice.current.systemVersion)
    XCTAssertEqual(info["manufacturer"], "Apple")
    XCTAssertFalse(info["model"]?.isEmpty ?? true)
    XCTAssertNotNil(NativeCrash.store)
  }

  func testSetMetadataReplacesTheCopyAndRefusesWhatIsNotAJsonObject() {
    let metadata: [String: Any] = ["install_id": "8f1c", "user_id": NSNull()]
    XCTAssertNil(answer("setMetadata", metadata))
    XCTAssertEqual(ExceptionHandler.metadata["install_id"] as? String, "8f1c")

    for refused in ["not a map", ["at": Date()]] as [Any] {
      XCTAssertEqual((answer("setMetadata", refused) as? FlutterError)?.code, "invalid-argument")
    }
    XCTAssertEqual(ExceptionHandler.metadata["install_id"] as? String, "8f1c")
  }

  func testPendingAndDeleteReports() throws {
    _ = answer("initialize", ["reports_dir_name": "supabase_crashlytics"])
    let store = try XCTUnwrap(NativeCrash.store)
    let id = UUID().uuidString.lowercased()
    try store.write(id: id, json: Data("{}".utf8))

    let pending = try XCTUnwrap(answer("pendingReports") as? [[String: String]])
    XCTAssertTrue(pending.contains(["id": id, "json": "{}"]))

    XCTAssertNil(answer("deleteReports", ["ids": [id, "../\(id)"]]))
    XCTAssertFalse(store.pending().contains { $0["id"] == id })
  }

  func testCrashRefusesKindsIOSDoesNotHave() {
    for kind in ["jvm", "anr", ""] {
      XCTAssertEqual((answer("crash", ["kind": kind]) as? FlutterError)?.code, "unsupported", kind)
    }
  }

  func testUnknownMethodIsNotImplemented() {
    XCTAssertTrue((answer("nope") as? NSObject) === FlutterMethodNotImplemented)
  }
}

class ReportStoreTests: XCTestCase {
  private var root = URL(fileURLWithPath: NSTemporaryDirectory())
  private var store: ReportStore?

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    store = try ReportStore(directory: root.appendingPathComponent("reports", isDirectory: true))
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  private func reports() throws -> ReportStore {
    return try XCTUnwrap(store)
  }

  private func files() throws -> [String] {
    return try FileManager.default.contentsOfDirectory(atPath: reports().directory.path).sorted()
  }

  private func touch(_ name: String, daysAgo: Double) throws {
    let path = try reports().directory.appendingPathComponent(name).path
    if !FileManager.default.fileExists(atPath: path) {
      FileManager.default.createFile(atPath: path, contents: Data("{}".utf8), attributes: nil)
    }
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -daysAgo * 24 * 60 * 60)], ofItemAtPath: path)
  }

  func testWriteLeavesOnlyTheJsonFile() throws {
    let id = UUID().uuidString.lowercased()
    try reports().write(id: id, json: Data("{}".utf8))

    XCTAssertEqual(try files(), ["\(id).json"])
    XCTAssertEqual(try reports().pending(), [["id": id, "json": "{}"]])
  }

  func testPendingIsOldestFirstAndSkipsHalfWrittenFiles() throws {
    try reports().write(id: "new", json: Data("\"new\"".utf8))
    try reports().write(id: "old", json: Data("\"old\"".utf8))
    try touch("new.json", daysAgo: 1)
    try touch("old.json", daysAgo: 2)
    try touch("half.tmp", daysAgo: 3)

    XCTAssertEqual(
      try reports().pending(),
      [["id": "old", "json": "\"old\""], ["id": "new", "json": "\"new\""]])
  }

  func testPendingListsAReportThatIsNotUtf8SoItCanBeDeleted() throws {
    let id = UUID().uuidString.lowercased()
    try reports().write(id: id, json: Data([0x7b, 0xff, 0xfe]))

    let pending = try reports().pending()
    XCTAssertEqual(pending.count, 1)
    XCTAssertEqual(pending.first?["id"], id)
    XCTAssertEqual(pending.first?["json"]?.hasPrefix("{"), true)

    try reports().delete(ids: [id])
    XCTAssertEqual(try files(), [])
  }

  func testDeleteRemovesOnlyTheGivenUuids() throws {
    let a = UUID().uuidString.lowercased()
    let b = UUID().uuidString.lowercased()
    try reports().write(id: a, json: Data("\"a\"".utf8))
    try reports().write(id: b, json: Data("\"b\"".utf8))

    try reports().delete(ids: [a, UUID().uuidString, "../reports/\(b)", "\(b).json", ""])

    XCTAssertEqual(try files(), ["\(b).json"])
  }

  func testDeletesFilesOlderThanThirtyDays() throws {
    try touch("old.json", daysAgo: 31)
    try touch("stale.tmp", daysAgo: 31)
    try touch("recent.json", daysAgo: 29)

    try reports().deleteOlderThan(ReportStore.maxAge)

    XCTAssertEqual(try files(), ["recent.json"])
  }

  func testDirectoryIsExcludedFromBackup() throws {
    let values = try reports().directory.resourceValues(forKeys: [.isExcludedFromBackupKey])

    XCTAssertEqual(values.isExcludedFromBackup, true)
  }

  func testDirNameIsInApplicationSupport() throws {
    let name = "supabase_crashlytics_test_\(UUID().uuidString)"
    let store = try ReportStore(dirName: name)
    defer { try? FileManager.default.removeItem(at: store.directory.deletingLastPathComponent()) }

    XCTAssertTrue(
      store.directory.path.hasSuffix("/Library/Application Support/\(name)/reports"),
      store.directory.path)
  }

  func testDirNameMustBeOnePathComponent() {
    for name in ["", ".", "..", "../x", "a/b"] {
      XCTAssertThrowsError(try ReportStore(dirName: name), name)
    }
  }
}

private var previousHandlerCalls = 0

/// An exception with a fixed stack: one frame in this test bundle, one nowhere.
private final class StackException: NSException {
  static var frameAddress: UInt { return UInt(bitPattern: #dsohandle) + 0x10 }

  override var callStackReturnAddresses: [NSNumber] {
    return [NSNumber(value: StackException.frameAddress), NSNumber(value: UInt(8))]
  }

  override var callStackSymbols: [String] {
    return ["0   RunnerTests   0x10 frame + 16", "1   ???   0x8 0x0 + 8"]
  }
}

class ExceptionHandlerTests: XCTestCase {
  private var root = URL(fileURLWithPath: NSTemporaryDirectory())
  private var store: ReportStore?

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    store = try ReportStore(directory: root)
    ExceptionHandler.metadata = [:]
  }

  override func tearDownWithError() throws {
    ExceptionHandler.metadata = [:]
    try? FileManager.default.removeItem(at: root)
  }

  private func onlyReport() throws -> [String: Any] {
    let pending = try XCTUnwrap(store).pending()
    XCTAssertEqual(pending.count, 1)
    let json = try XCTUnwrap(pending.first?["json"])
    let report = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    XCTAssertEqual(report["id"] as? String, pending.first?["id"])
    return report
  }

  func testWritesTheReportOfAnException() throws {
    ExceptionHandler.metadata = [
      "install_id": "i-1", "user_id": NSNull(), "keys": ["screen": "cart"],
    ]
    let exception = StackException(
      name: NSExceptionName("TestException"), reason: "boom", userInfo: nil)
    let before = Int64(Date().timeIntervalSince1970 * 1000)

    let id = try ExceptionHandler.write(exception, to: XCTUnwrap(store))

    let report = try onlyReport()
    XCTAssertEqual(report["v"] as? Int, 1)
    XCTAssertEqual(report["id"] as? String, id)
    XCTAssertNotNil(UUID(uuidString: id))
    XCTAssertEqual(report["kind"] as? String, "nsexception")
    XCTAssertEqual(report["fatal"] as? Bool, true)
    XCTAssertEqual(report["exception_type"] as? String, "TestException")
    XCTAssertEqual(report["message"] as? String, "boom")
    XCTAssertEqual(report["thread"] as? String, "main")
    XCTAssertEqual(
      report["stack_trace"] as? String, exception.callStackSymbols.joined(separator: "\n"))
    let at = try XCTUnwrap(report["at_ms"] as? Int64)
    XCTAssertGreaterThanOrEqual(at, before - 1)
    XCTAssertLessThanOrEqual(at, Int64(Date().timeIntervalSince1970 * 1000) + 1)

    let executable = try XCTUnwrap(
      Bundle(for: ExceptionHandlerTests.self).executableURL?.lastPathComponent)
    let base = StackException.frameAddress - 0x10
    let frames = try XCTUnwrap(report["frames"] as? [[String: Any]])
    XCTAssertEqual(frames.count, 2)
    // The full path dyld reports for this test bundle.
    let module = try XCTUnwrap(frames.first?["module"] as? String)
    XCTAssertTrue(module.hasPrefix("/") && module.hasSuffix("/\(executable)"), module)
    XCTAssertEqual(
      frames.first?["address"] as? String, "0x" + String(StackException.frameAddress, radix: 16))
    XCTAssertEqual(frames.first?["offset"] as? String, "0x10")
    XCTAssertTrue(frames.first?["symbol"] is NSNull)
    XCTAssertTrue(frames.last?["module"] is NSNull)
    XCTAssertEqual(frames.last?["address"] as? String, "0x8")
    XCTAssertTrue(frames.last?["offset"] is NSNull)

    let images = try XCTUnwrap(report["images"] as? [[String: Any]])
    XCTAssertEqual(images.count, 1)
    XCTAssertEqual(images.first?["name"] as? String, module)
    XCTAssertEqual(images.first?["base"] as? String, "0x" + String(base, radix: 16))
    let buildId = try XCTUnwrap(images.first?["build_id"] as? String)
    XCTAssertNotNil(buildId.range(of: "^[0-9a-f]{32}$", options: .regularExpression), buildId)

    let metadata = try XCTUnwrap(report["metadata"] as? [String: Any])
    XCTAssertEqual(metadata["install_id"] as? String, "i-1")
    XCTAssertTrue(metadata["user_id"] is NSNull)
    XCTAssertEqual((metadata["keys"] as? [String: Any])?["screen"] as? String, "cart")
  }

  func testNullMessageAndEmptyMetadataWhenAbsent() throws {
    try ExceptionHandler.write(
      NSException(name: NSExceptionName("NoReason"), reason: nil, userInfo: nil),
      to: XCTUnwrap(store))

    let report = try onlyReport()
    XCTAssertTrue(report["message"] is NSNull)
    XCTAssertEqual((report["metadata"] as? [String: Any])?.count, 0)
    XCTAssertEqual((report["frames"] as? [Any])?.count, 0)
  }

  func testBuildIdIsNullForAnImageWithoutUuid() {
    let notAnImage = [UInt64](repeating: 0, count: 8)

    XCTAssertTrue(ExceptionHandler.buildId(ofImageAt: notAnImage) is NSNull)
  }

  func testUncaughtHandlerWritesThenCallsThePreviousOne() throws {
    let original = NSGetUncaughtExceptionHandler()
    defer { NSSetUncaughtExceptionHandler(original) }
    previousHandlerCalls = 0
    NSSetUncaughtExceptionHandler { _ in previousHandlerCalls += 1 }
    ExceptionHandler.install(store: try XCTUnwrap(store))

    let handler = try XCTUnwrap(NSGetUncaughtExceptionHandler())
    handler(StackException(name: NSExceptionName("TestException"), reason: "boom", userInfo: nil))

    XCTAssertEqual(previousHandlerCalls, 1)
    XCTAssertEqual(try onlyReport()["exception_type"] as? String, "TestException")
  }
}
