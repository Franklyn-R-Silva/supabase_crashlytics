import Foundation

/// The native report files of docs/contract.md section 5, one `<id>.json` each.
///
/// The C signal handler writes into the same directory the same way, `<id>.tmp`
/// then a rename, so a half-written report is never listed.
struct ReportStore {
  /// Files older than this are deleted at `initialize`.
  static let maxAge: TimeInterval = 30 * 24 * 60 * 60

  /// Where the reports are.
  let directory: URL

  /// `Library/Application Support/<dirName>/reports/`.
  init(dirName: String) throws {
    // The name comes over the method channel: keep it a single path component.
    guard !dirName.isEmpty, !dirName.contains("/"), dirName != ".", dirName != ".." else {
      throw CocoaError(.fileWriteInvalidFileName)
    }
    guard
      let support = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
      ).first
    else {
      throw CocoaError(.fileNoSuchFile)
    }
    try self.init(
      directory: support.appendingPathComponent(dirName, isDirectory: true)
        .appendingPathComponent("reports", isDirectory: true))
  }

  /// Creates `directory` and keeps it out of iCloud and Finder backups.
  init(directory: URL) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: nil)
    var url = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    // A backup that carries a stale report is harmless: no reason to fail.
    try? url.setResourceValues(values)
    self.directory = url
  }

  /// Writes `<id>.tmp`, then renames it to `<id>.json`.
  func write(id: String, json: Data) throws {
    let temporary = directory.appendingPathComponent("\(id).tmp")
    try json.write(to: temporary)
    try FileManager.default.moveItem(
      at: temporary, to: directory.appendingPathComponent("\(id).json"))
  }

  /// The reports, oldest first, as `["id": <file name without .json>, "json":
  /// <content>]`. Content that is not valid UTF-8 is listed too, decoded with
  /// replacement characters, so the Dart side can still delete it by id.
  func pending() -> [[String: String]] {
    let reports: [(url: URL, date: Date)] = files()
      .filter { $0.pathExtension == "json" }
      .map { url in (url: url, date: modified(url) ?? Date.distantPast) }
    return reports
      .sorted { $0.date < $1.date }
      .compactMap { report -> [String: String]? in
        guard let data = try? Data(contentsOf: report.url) else { return nil }
        return [
          "id": report.url.deletingPathExtension().lastPathComponent,
          "json": String(decoding: data, as: UTF8.self),
        ]
      }
  }

  /// Deletes the reports with these ids. Ids that are not UUIDs are ignored, so
  /// only a UUID from the method channel ever becomes part of a path.
  func delete(ids: [String]) {
    for id in ids where UUID(uuidString: id) != nil {
      try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(id).json"))
    }
  }

  /// Deletes every file older than `maxAge`, half-written ones included.
  func deleteOlderThan(_ maxAge: TimeInterval, now: Date = Date()) {
    for url in files() {
      if let date = modified(url), now.timeIntervalSince(date) > maxAge {
        try? FileManager.default.removeItem(at: url)
      }
    }
  }

  private func files() -> [URL] {
    let urls = try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [])
    return urls ?? []
  }

  private func modified(_ url: URL) -> Date? {
    let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
    return values?.contentModificationDate
  }
}
