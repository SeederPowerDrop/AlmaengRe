import Darwin
import Foundation

struct FolderOperationSource: Sendable {
  let url: URL
  fileprivate let identity: BatchFileOperationDirectorySnapshot

  init(_ url: URL) throws {
    self.url = url.standardizedFileURL
    guard self.url.isFileURL, self.url.path != "/" else {
      throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("folder.error.source"))
    }
    identity = try BatchFileOperationDirectorySnapshot.capture(self.url)
  }

  func verify() throws {
    guard (try? BatchFileOperationDirectorySnapshot.capture(url)) == identity else {
      throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("folder.error.sourceChanged"))
    }
  }
}

struct FolderTransfer: Sendable {
  let source: FolderOperationSource
  let movesOriginal: Bool

  func canPaste(into folder: URL) -> Bool {
    !FolderLocationChange.contains(folder, in: source.url)
      && (!movesOriginal || folder.standardizedFileURL.path != source.url.deletingLastPathComponent().path)
  }

  func paste(into folder: URL) throws -> URL {
    try source.verify()
    let destination = folder.standardizedFileURL
    let canonicalSource = source.url.resolvingSymlinksInPath()
    let canonicalDestination = destination.resolvingSymlinksInPath()
    guard !FolderLocationChange.contains(canonicalDestination, in: canonicalSource) else {
      throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("folder.error.insideSource"))
    }
    let identity = try BatchFileOperationDirectorySnapshot.capture(destination)
    // Check identities as well as spelling for case-insensitive volumes and path aliases.
    var ancestor = canonicalDestination
    while true {
      guard try BatchFileOperationDirectorySnapshot.capture(ancestor, followingSymlinks: true) != source.identity else {
        throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("folder.error.insideSource"))
      }
      guard ancestor.path != "/" else { break }
      ancestor = ancestor.deletingLastPathComponent()
    }
    if movesOriginal,
      try BatchFileOperationDirectorySnapshot.capture(canonicalSource.deletingLastPathComponent(),
        followingSymlinks: true) == identity {
      throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("error.sameFolder"))
    }

    let files = FileManager.default
    var occupied = try Set(files.contentsOfDirectory(atPath: destination.path)
      .map(BatchFileOperationPlanner.nameKey))
    let folderName = source.url.lastPathComponent
    var suffix = 2
    func nextTarget() -> URL {
      var name = folderName
      while !occupied.insert(BatchFileOperationPlanner.nameKey(name)).inserted {
        name = "\(folderName) (\(suffix))"
        suffix += 1
      }
      return destination.appendingPathComponent(name, isDirectory: true)
    }
    func verifyDestination() throws {
      guard (try? BatchFileOperationDirectorySnapshot.capture(destination)) == identity else {
        throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("error.destinationChanged"))
      }
    }
    func publish(_ item: URL) throws -> URL {
      while true {
        try source.verify()
        try verifyDestination()
        let target = nextTarget()
        do {
          try BatchFileOperator.moveExclusively(item, target)
          return target
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain {
          switch Int32(error.code) {
          case EEXIST: continue
          case ENOTSUP:
            // Foundation supports renaming on volumes without RENAME_EXCL.
            do {
              try files.moveItem(at: item, to: target)
              return target
            } catch let collision as CocoaError where collision.code == .fileWriteFileExists {
              continue
            }
          default: throw error
          }
        }
      }
    }

    if movesOriginal, source.identity.device == identity.device {
      return try publish(source.url)
    }
    try verifyDestination()
    // Keep an incomplete recursive copy away from the final, user-visible path.
    let staging = destination.appendingPathComponent(".almaeng-transfer-\(UUID())", isDirectory: true)
    try files.createDirectory(at: staging, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    let stagingIdentity = try BatchFileOperationDirectorySnapshot.capture(staging)
    defer {
      if (try? BatchFileOperationDirectorySnapshot.capture(staging)) == stagingIdentity {
        try? files.removeItem(at: staging)
      }
    }
    let payload = staging.appendingPathComponent("payload", isDirectory: true)
    try files.copyItem(at: source.url, to: payload)
    let target = try publish(payload)
    if movesOriginal {
      do {
        try source.verify()
        _ = try BatchFileOperator.moveToTrash(source.url)
      } catch {
        throw BatchFileOperationError.invalidPlan(FileOperationsL10n.format("folder.error.copyKept",
          target.path, error.localizedDescription))
      }
    }
    return target
  }
}

@MainActor
final class FolderLocationChange {
  let source: URL
  let destination: URL?
  private let sourceComponents: [String]
  private let physicalSourceComponents: [String]
  private var physicalDirectories: [String: [String]] = [:]

  init(source: URL, destination: URL?) {
    self.source = source
    self.destination = destination
    sourceComponents = source.standardizedFileURL.pathComponents
    physicalSourceComponents = Self.physicalDirectoryComponents(source)
  }

  func affects(_ url: URL) -> Bool { relativeComponents(of: url) != nil }

  func updatedURL(_ url: URL) -> URL? {
    guard let relative = relativeComponents(of: url) else { return url }
    guard let destination, !relative.isEmpty else { return destination }
    return destination.appendingPathComponent(relative.joined(separator: "/"),
      isDirectory: url.hasDirectoryPath)
  }

  private func relativeComponents(of url: URL) -> ArraySlice<String>? {
    let normalized = url.standardizedFileURL
    let components = normalized.pathComponents
    if components.starts(with: sourceComponents) { return components.dropFirst(sourceComponents.count) }
    let directory = normalized.hasDirectoryPath ? normalized : normalized.deletingLastPathComponent()
    let physicalDirectory = physicalDirectories[directory.path] ?? Self.physicalDirectoryComponents(directory)
    physicalDirectories[directory.path] = physicalDirectory
    let physical = normalized.hasDirectoryPath ? physicalDirectory : physicalDirectory + [normalized.lastPathComponent]
    guard physical.starts(with: physicalSourceComponents) else { return nil }
    return physical.dropFirst(physicalSourceComponents.count)
  }

  private static func physicalDirectoryComponents(_ url: URL) -> [String] {
    var existing = url.standardizedFileURL
    var missing: [String] = []
    // The operation already removed the old path. Resolve aliases such as /tmp
    // on the surviving parent and append the missing path components.
    while true {
      if let resolved = existing.withUnsafeFileSystemRepresentation({ realpath($0, nil) }) {
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved)).pathComponents + missing.reversed()
      }
      let parent = existing.deletingLastPathComponent()
      guard parent.path != existing.path else { return url.standardizedFileURL.pathComponents }
      missing.append(existing.lastPathComponent)
      existing = parent
    }
  }

  func updatedLocation(_ location: SessionLocation) -> SessionLocation? {
    guard affects(location.url) else { return location }
    return updatedURL(location.url).map(SessionLocation.init(url:))
  }

  nonisolated static func contains(_ url: URL, in folder: URL) -> Bool {
    let path = url.standardizedFileURL.path
    let prefix = folder.standardizedFileURL.path
    return path == prefix || path.hasPrefix(prefix == "/" ? prefix : prefix + "/")
  }
}
