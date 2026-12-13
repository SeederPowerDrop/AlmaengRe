import Darwin
import Foundation

enum BatchFileOperation: String, Identifiable, Sendable {
  case copy, move, trash
  var id: Self { self }
}

struct BatchFileOperationEntry: Identifiable, Sendable {
  var id: URL { sourceURL }
  let sourceURL: URL
  let destinationURL: URL?
  let sourceSnapshot: BatchFileOperationSourceSnapshot
  let displayName: String
  let preferredDestinationName: String?
  /// Captured while the committed destination is still accessible. A later
  /// removable-volume failure must not lose the completed file's classifications.
  let destinationAsset: ImageAsset?
  let destinationReference: PhotoMarkFileReference?

  init(sourceURL: URL, destinationURL: URL?, sourceSnapshot: BatchFileOperationSourceSnapshot,
    displayName: String, preferredDestinationName: String? = nil, destinationAsset: ImageAsset? = nil,
    destinationReference: PhotoMarkFileReference? = nil) {
    self.sourceURL = sourceURL
    self.destinationURL = destinationURL
    self.sourceSnapshot = sourceSnapshot
    self.displayName = displayName
    self.preferredDestinationName = preferredDestinationName
    self.destinationAsset = destinationAsset
    self.destinationReference = destinationReference
  }

  func completing(at destinationURL: URL?, asset: ImageAsset? = nil,
    reference: PhotoMarkFileReference? = nil) -> Self {
    Self(sourceURL: sourceURL, destinationURL: destinationURL,
      sourceSnapshot: sourceSnapshot, displayName: displayName, preferredDestinationName: preferredDestinationName,
      destinationAsset: asset, destinationReference: reference)
  }
}

struct BatchFileOperationPlan: Sendable {
  let operation: BatchFileOperation
  let entries: [BatchFileOperationEntry]
  let destinationFolder: URL?
  let destinationSnapshot: BatchFileOperationDirectorySnapshot?
  // Archive extraction must remain alive while the picker, preview or operation is open.
  let retainedAssets: [ImageAsset]
  var conversion: ExportFormat? = nil
}

struct BatchTransferOptions: Hashable, Sendable {
  var newName = ""
  var prefix = ""
  var suffix = ""
  var extensionMode = BatchRenameOptions.ExtensionMode.keep
  var customExtension = ""
  var conversion: ExportFormat?

  func filename(for asset: ImageAsset) throws -> String {
    if self == Self() { return asset.filename }
    let original = asset.filename as NSString
    let basename = newName.trimmingCharacters(in: .whitespacesAndNewlines)
    let stem = prefix + (basename.isEmpty ? original.deletingPathExtension : basename) + suffix
    let ext: String
    if let conversion { ext = conversion.fileExtension }
    else {
      switch extensionMode {
      case .keep: ext = original.pathExtension
      case .lowercase: ext = original.pathExtension.lowercased()
      case .uppercase: ext = original.pathExtension.uppercased()
      case .custom:
        var custom = customExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        if custom.hasPrefix(".") { custom.removeFirst() }
        guard !custom.isEmpty, custom.unicodeScalars.allSatisfy({
          $0.isASCII && CharacterSet.alphanumerics.contains($0)
        }) else {
          throw BatchFileOperationError.invalidPlan(L10n.text("확장자는 영문자와 숫자로 입력해 주세요."))
        }
        guard BatchRenamePlanner.extensionsAreEquivalent(original.pathExtension, custom) else {
          throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("drop.extensionMismatch"))
        }
        ext = custom
      }
    }
    let filename = stem + (ext.isEmpty ? "" : "." + ext)
    if let issue = BatchRenamePlanner.filenameIssue(filename) {
      throw BatchFileOperationError.invalidPlan(issue)
    }
    return filename
  }
}

struct BatchFileOperationFailure: Identifiable, Sendable {
  var id: URL { sourceURL }
  let sourceURL: URL
  let message: String
}

struct BatchFileOperationResult: Sendable {
  let completed: [BatchFileOperationEntry]
  let failures: [BatchFileOperationFailure]
  let wasCancelled: Bool
}

enum BatchFileOperationError: LocalizedError {
  case invalidPlan(String)
  var errorDescription: String? {
    switch self { case .invalidPlan(let message): message }
  }
}

/// File identity and nanosecond modification/change times are checked again just before I/O.
struct BatchFileOperationSourceSnapshot: Equatable, Sendable {
  let device: Int32
  let inode: UInt64
  let size: Int64
  let modifiedSeconds: Int
  let modifiedNanoseconds: Int
  let changedSeconds: Int
  let changedNanoseconds: Int

  static func capture(_ url: URL) throws -> Self {
    let info = try BatchFileOperationPlanner.fileInfo(url)
    guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
      throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("error.regularFile"))
    }
    return Self(device: info.st_dev, inode: info.st_ino, size: info.st_size,
      modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
      changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
  }
}

struct BatchFileOperationDirectorySnapshot: Equatable, Sendable {
  let device: Int32
  let inode: UInt64

  static func capture(_ url: URL, followingSymlinks: Bool = false) throws -> Self {
    let info = try BatchFileOperationPlanner.fileInfo(url, followingSymlinks: followingSymlinks)
    guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
      throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("error.destinationFolder"))
    }
    return Self(device: info.st_dev, inode: info.st_ino)
  }
}

enum BatchFileOperationPlanner {
  static func plan(assets: [ImageAsset], operation: BatchFileOperation,
    destinationFolder: URL? = nil, options: BatchTransferOptions = .init()) throws -> BatchFileOperationPlan {
    try Task.checkCancellation()
    guard !assets.isEmpty else {
      throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("error.emptySelection"))
    }
    guard operation == .copy || !assets.contains(where: \.isReadOnly) else {
      throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("error.archiveReadOnly"))
    }
    if let conversion = options.conversion,
      operation != .copy || !ExportFormat.available.contains(conversion) || assets.contains(where: \.isPlaybackMedia) {
      throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("drop.conversionUnavailable"))
    }
    let destination: URL?
    let destinationSnapshot: BatchFileOperationDirectorySnapshot?
    var occupiedNames = Set<String>()
    if operation == .trash {
      destination = nil
      destinationSnapshot = nil
    } else {
      guard let destinationFolder else {
        throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("error.destinationFolder"))
      }
      let folder = destinationFolder.standardizedFileURL
      destinationSnapshot = try BatchFileOperationDirectorySnapshot.capture(folder)
      destination = folder
      occupiedNames = try Set(FileManager.default.contentsOfDirectory(atPath: folder.path).map(nameKey))
      try Task.checkCancellation()
    }
    var seen = Set<URL>()
    var nextSuffixes: [String: Int] = [:]
    var entries: [BatchFileOperationEntry] = []
    for asset in assets {
      try Task.checkCancellation()
      let source = asset.url.standardizedFileURL
      guard seen.insert(source).inserted else { continue }
      let snapshot = try BatchFileOperationSourceSnapshot.capture(source)
      // A selection may outlive the file that was originally displayed at this
      // path. Archive identities describe their container, not the extracted file.
      if asset.archiveOrigin == nil, let displayedIdentity = asset.photoMarkIdentity {
        guard PhotoMarkFileIdentity.read(source)?.key == displayedIdentity,
          try BatchFileOperationSourceSnapshot.capture(source) == snapshot else {
          throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("error.sourceChanged"))
        }
      }
      if operation == .move,
        try BatchFileOperationDirectorySnapshot.capture(source.deletingLastPathComponent()) == destinationSnapshot {
        throw BatchFileOperationError.invalidPlan(FileOperationsL10n.text("error.sameFolder"))
      }
      let preferredName = try destination.map { _ in try options.filename(for: asset) }
      let target = destination.flatMap { folder in
        preferredName.map { name in
          let key = nameKey(name)
          let available = availableName(name, occupiedNames: &occupiedNames, nextSuffix: &nextSuffixes[key, default: 2])
          return folder.appendingPathComponent(available)
        }
      }
      entries.append(BatchFileOperationEntry(sourceURL: source, destinationURL: target,
        sourceSnapshot: snapshot, displayName: asset.filename, preferredDestinationName: preferredName))
    }
    return BatchFileOperationPlan(operation: operation, entries: entries,
      destinationFolder: destination, destinationSnapshot: destinationSnapshot, retainedAssets: assets,
      conversion: options.conversion)
  }

  static func fileInfo(_ url: URL, followingSymlinks: Bool = false) throws -> stat {
    guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
    var info = stat()
    let result = url.withUnsafeFileSystemRepresentation {
      followingSymlinks ? stat($0!, &info) : lstat($0!, &info)
    }
    guard result == 0 else {
      throw posixError(url)
    }
    return info
  }

  static func posixError(_ url: URL, code: Int32 = errno) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
  }

  static func nameKey(_ name: String) -> String {
    name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive,
      locale: Locale(identifier: "en_US_POSIX"))
  }

  static func availableName(_ original: String, occupiedNames: inout Set<String>) -> String {
    var nextSuffix = 2
    return availableName(original, occupiedNames: &occupiedNames, nextSuffix: &nextSuffix)
  }

  private static func availableName(_ original: String, occupiedNames: inout Set<String>,
    nextSuffix: inout Int) -> String {
    var name = original
    let ext = (original as NSString).pathExtension
    let stem = (original as NSString).deletingPathExtension
    while !occupiedNames.insert(nameKey(name)).inserted {
      name = stem + " (\(nextSuffix))" + (ext.isEmpty ? "" : "." + ext)
      nextSuffix += 1
    }
    return name
  }
}
