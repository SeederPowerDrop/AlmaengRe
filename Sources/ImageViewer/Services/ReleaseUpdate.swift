import CoreServices
import Foundation

struct ReleaseUpdate: Sendable, Equatable {
  static let repository = "https://github.com/SeederPowerDrop/AlmaengRe/releases"
  static let endpoint = URL(string: "https://api.github.com/repos/SeederPowerDrop/AlmaengRe/releases/latest")!
  let version: String
  let image: Image?
  var notes: URL { URL(string: Self.repository + "/tag/v" + version)! }

  struct Image: Sendable, Equatable {
    let url: URL
    let size: Int
    let sha256: String

    func verify(_ file: URL) throws {
      guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == size,
        try UpdatePackage.sha256(file) == sha256 else { throw UpdatePackage.Failure.invalid }
    }
  }

  private struct Release: Decodable {
    let tagName: String
    let prerelease, draft: Bool
    let immutable: Bool?
    let assets: [Asset]
    struct Asset: Decodable {
      let name, state, browserDownloadUrl: String
      let size: Int
      let digest: String?
    }
  }

  static func parse(_ data: Data, current: String) throws -> ReleaseUpdate? {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let release = try decoder.decode(Release.self, from: data)
    guard !release.draft, !release.prerelease else { return nil }
    let version = String(release.tagName.dropFirst())
    guard release.tagName.hasPrefix("v"), let remote = UpdatePackage.Version(version),
      let installed = UpdatePackage.Version(current) else { throw UpdatePackage.Failure.invalid }
    guard installed < remote else { return nil }
    let name = "AlmaengRe-\(version)-macos-universal.dmg"
    let expected = repository + "/download/v\(version)/" + name
    let candidates = release.assets.filter { $0.name == name }
    guard release.immutable == true, candidates.count == 1, let asset = candidates.first,
      asset.state == "uploaded", asset.browserDownloadUrl == expected,
      (1...536_870_912).contains(asset.size), let digest = asset.digest,
      digest.hasPrefix("sha256:"), digest.utf8.count == 71,
      digest.dropFirst(7).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
      let url = URL(string: expected)
    else { return ReleaseUpdate(version: version, image: nil) }
    return ReleaseUpdate(version: version, image: Image(url: url, size: asset.size, sha256: String(digest.dropFirst(7))))
  }

  private static func session() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 300
    return URLSession(configuration: config)
  }

  static func latest(current: String) async throws -> ReleaseUpdate? {
    let client = session()
    defer { client.finishTasksAndInvalidate() }
    var request = URLRequest(url: endpoint, timeoutInterval: 12)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue("AlmaengRe", forHTTPHeaderField: "User-Agent")
    let (data, response) = try await client.data(for: request, delegate: ReleaseTransfer(limit: 0))
    guard response.url == endpoint, (response as? HTTPURLResponse)?.statusCode == 200,
      data.count <= 2_097_152 else { throw UpdatePackage.Failure.invalid }
    return try parse(data, current: current)
  }

  func prepare(in parent: URL) async throws -> PreparedUpdate {
    guard let image else { throw UpdatePackage.Failure.invalid }
    let client = Self.session()
    defer { client.finishTasksAndInvalidate() }
    let (file, response) = try await client.download(from: image.url, delegate: ReleaseTransfer(limit: Int64(image.size)))
    defer { try? FileManager.default.removeItem(at: file) }
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdatePackage.Failure.invalid }
    try image.verify(file)
    try Task.checkCancellation()
    return try stage(file, image: image, in: parent)
  }

  private func stage(_ file: URL, image: Image, in parent: URL) throws -> PreparedUpdate {
    let manager = FileManager.default
    let directory = parent.appendingPathComponent(".almaeng-update-" + UUID().uuidString, isDirectory: true)
    try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let mount = directory.appendingPathComponent("image", isDirectory: true)
    var keep = false
    var mounted = false
    // Never recursively delete a directory containing a mounted filesystem.
    defer {
      if mounted {
        do {
          try UpdatePackage.run("/usr/bin/hdiutil", ["detach", "-quiet", mount.path])
          mounted = false
        } catch { /* Preserve the mount point if macOS still has the volume open. */ }
      }
      if !keep && !mounted { try? manager.removeItem(at: directory) }
    }
    try manager.createDirectory(at: mount, withIntermediateDirectories: false)
    try UpdatePackage.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen",
      "-mountpoint", mount.path, "-quiet", file.path])
    mounted = true
    try Task.checkCancellation()
    let source = mount.appendingPathComponent(UpdatePackage.filename)
    let digest = try UpdatePackage.inspect(source, expectedVersion: version)
    var copy = directory.appendingPathComponent(UpdatePackage.filename)
    try manager.copyItem(at: source, to: copy)
    try UpdatePackage.run("/usr/bin/hdiutil", ["detach", "-quiet", mount.path])
    mounted = false
    try Task.checkCancellation()
    var values = URLResourceValues()
    values.quarantineProperties = [
      kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload,
      kLSQuarantineDataURLKey as String: image.url,
      kLSQuarantineOriginURLKey as String: notes
    ]
    try copy.setResourceValues(values)
    guard try UpdatePackage.inspect(copy, expectedVersion: version) == digest else { throw UpdatePackage.Failure.invalid }
    keep = true
    return PreparedUpdate(directory: directory, version: version, digest: digest)
  }
}

struct PreparedUpdate: Sendable {
  let directory: URL
  let version, digest: String
  func discard() { try? FileManager.default.removeItem(at: directory) }
}

private final class ReleaseTransfer: NSObject, URLSessionDownloadDelegate {
  let limit: Int64
  init(limit: Int64) { self.limit = limit }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    guard limit > 0, let url = request.url, url.scheme == "https", url.host == "release-assets.githubusercontent.com",
      url.port == nil, url.user == nil, url.password == nil else { completionHandler(nil); return }
    completionHandler(request)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { downloadTask.cancel() }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
