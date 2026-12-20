import CryptoKit
import Foundation

/// Shared by the app and its unprivileged relaunch helper.
enum UpdatePackage {
  static let identifier = "org.openimageviewer.ImageViewer"
  static let filename = "알맹Re.app"

  enum Failure: Error { case invalid, unavailable }

  struct Version: Comparable, Sendable {
    let parts: [Int]

    init?(_ string: String) {
      let fields = string.split(separator: ".", omittingEmptySubsequences: false)
      guard (2...3).contains(fields.count), fields.allSatisfy({ field in
        (1...9).contains(field.count) && field.utf8.allSatisfy { (48...57).contains($0) }
          && (field.count == 1 || field.first != "0")
      }) else { return nil }
      parts = fields.compactMap { Int($0) } + (fields.count == 2 ? [0] : [])
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
  }

  static func sha256(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hash = SHA256()
    while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
      try Task.checkCancellation()
      hash.update(data: bytes)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }

  static func run(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw Failure.invalid }
  }

  static func inspect(_ app: URL, expectedVersion: String) throws -> String {
    let executable = app.appendingPathComponent("Contents/MacOS/ImageViewer")
    let info = app.appendingPathComponent("Contents/Info.plist")
    for url in [app, app.appendingPathComponent("Contents"), executable.deletingLastPathComponent(), executable, info] {
      guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw Failure.invalid }
    }
    guard let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any],
      plist["CFBundleIdentifier"] as? String == identifier,
      plist["CFBundlePackageType"] as? String == "APPL",
      plist["CFBundleExecutable"] as? String == "ImageViewer",
      plist["CFBundleShortVersionString"] as? String == expectedVersion,
      let minimum = plist["LSMinimumSystemVersion"] as? String, let os = Version(minimum),
      ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(
        majorVersion: os.parts[0], minorVersion: os.parts[1], patchVersion: os.parts[2]))
    else { throw Failure.invalid }
    // An ad-hoc signature protects bundle integrity. The immutable release's
    // GitHub API digest over the entire DMG is the distribution trust anchor.
    try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "--all-architectures",
      "-R=identifier \"\(identifier)\"", app.path])
    return try sha256(executable)
  }

  static func swap(_ first: URL, _ second: URL) throws {
    guard renameatx_np(AT_FDCWD, first.path, AT_FDCWD, second.path, UInt32(RENAME_SWAP)) == 0 else {
      throw Failure.unavailable
    }
  }
}
