import Darwin
import Foundation

/// A bounded macOS directory walk. ExFAT path-by-path stat and symlink resolution
/// can repeatedly search a huge directory. Read metadata and mark identities in
/// the same bulk record instead. No image headers, pixels or persistent cache.
enum DirectoryAssetScanner {
  private enum Unavailable: Error { case attributes }
  private static let bufferSize = 256 * 1_024
  private static let maximumFiles = 100_000 // Same limit as the Rust scanner.

  /// nil means the filesystem cannot supply the bulk attributes. The caller
  /// restarts with its existing scanner; a partial list is never published.
  static func scan(folder: URL, includesVideos: Bool) throws -> [ImageAsset]? {
    try Task.checkCancellation()
    let fd = folder.withUnsafeFileSystemRepresentation { path in
      path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) } ?? -1
    }
    guard fd >= 0 else { try Task.checkCancellation(); return nil }
    defer { close(fd) }
    try Task.checkCancellation()
    var directoryInfo = stat()
    guard fstat(fd, &directoryInfo) == 0 else { return nil }
    let volumeUUID = try? URL(fileURLWithPath: folder.path)
      .resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    var attributes = attrlist()
    attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    attributes.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_ERROR) | UInt32(ATTR_CMN_NAME)
    attributes.commonattr |= UInt32(ATTR_CMN_DEVID) | UInt32(ATTR_CMN_OBJTYPE)
    attributes.commonattr |= UInt32(ATTR_CMN_CRTIME) | UInt32(ATTR_CMN_MODTIME) | UInt32(ATTR_CMN_FILEID)
    attributes.fileattr = UInt32(ATTR_FILE_DATALENGTH)
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
    defer { buffer.deallocate() }
    var assets: [ImageAsset] = [], regularCount = 0
    do {
      while true {
        try Task.checkCancellation()
        let count = getattrlistbulk(fd, &attributes, buffer, bufferSize, UInt64(FSOPT_PACK_INVAL_ATTRS))
        if count == 0 { break }
        guard count > 0 else { throw Unavailable.attributes }
        var offset = 0
        for _ in 0..<count {
          try Task.checkCancellation()
          guard offset <= bufferSize - 4 else { throw Unavailable.attributes }
          let record = buffer.advanced(by: offset)
          let length = Int(record.loadUnaligned(as: UInt32.self))
          guard length >= 44, length <= bufferSize - offset else { throw Unavailable.attributes }
          defer { offset += length }
          let returned = record.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
          let required = UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_ERROR)
          guard returned.commonattr & required == required else { throw Unavailable.attributes }
          // A vanished or inaccessible entry is skipped just as in fs::metadata.
          guard record.loadUnaligned(fromByteOffset: 24, as: UInt32.self) == 0 else { continue }
          let reference = record.loadUnaligned(fromByteOffset: 28, as: attrreference_t.self)
          let nameOffset = 28 + Int(reference.attr_dataoffset), nameLength = Int(reference.attr_length)
          guard nameOffset >= 44, nameLength > 0, nameOffset <= length,
            nameLength <= length - nameOffset,
            record.load(fromByteOffset: nameOffset + nameLength - 1, as: UInt8.self) == 0
          else { throw Unavailable.attributes }
          // With PACK_INVAL_ATTRS the fixed fields are four-byte packed:
          // returned(20), error(4), name reference(8), device/type(4 each),
          // birth/modified timespec(16 each), file ID/length(8 each).
          guard let name = String(bytes: UnsafeRawBufferPointer(start: record.advanced(by: nameOffset),
            count: nameLength - 1), encoding: .utf8) else { continue }
          guard !name.hasPrefix("."), !name.contains("/"), !name.utf8.contains(0) else { continue }
          let kind = record.loadUnaligned(fromByteOffset: 40, as: fsobj_type_t.self)
          guard kind == fsobj_type_t(VREG.rawValue) || kind == fsobj_type_t(VLNK.rawValue) else { continue }
          let url = folder.appendingPathComponent(name, isDirectory: false)
          if kind == fsobj_type_t(VLNK.rawValue) {
            // Bulk attributes describe the link, whereas the old scanner follows
            // its target. Keep the selected URL and resolve only these exceptions.
            if let asset = linkedAsset(url) {
              regularCount += 1
              if MediaFormatRegistry.canAttemptToOpen(url, includesVideos: includesVideos) { assets.append(asset) }
            }
          } else {
            regularCount += 1
            guard regularCount <= maximumFiles else { throw RustImageEngineError(detail: "Too many files") }
            guard MediaFormatRegistry.canAttemptToOpen(url, includesVideos: includesVideos) else { continue }
            guard length >= 92, nameOffset >= 92 else { throw Unavailable.attributes }
            let identityAttributes = UInt32(ATTR_CMN_DEVID) | UInt32(ATTR_CMN_CRTIME) | UInt32(ATTR_CMN_FILEID)
            guard returned.commonattr & identityAttributes == identityAttributes,
              returned.commonattr & UInt32(ATTR_CMN_MODTIME) != 0,
              returned.fileattr & UInt32(ATTR_FILE_DATALENGTH) != 0
            else { throw Unavailable.attributes }
            let device = record.loadUnaligned(fromByteOffset: 36, as: dev_t.self)
            guard device == directoryInfo.st_dev else { throw Unavailable.attributes }
            let birth = record.loadUnaligned(fromByteOffset: 44, as: timespec.self)
            let modified = record.loadUnaligned(fromByteOffset: 60, as: timespec.self)
            let fileID = record.loadUnaligned(fromByteOffset: 76, as: UInt64.self)
            let bytes = record.loadUnaligned(fromByteOffset: 84, as: off_t.self)
            let identity = PhotoMarkFileIdentity.observed(fileNumber: fileID, birth: birth,
              device: device, volumeUUID: volumeUUID)
            assets.append(ImageAsset(url: url, byteCount: bytes,
              modificationDate: date(modified), creationDate: date(birth), photoMarkIdentity: identity?.key))
          }
          guard regularCount <= maximumFiles else { throw RustImageEngineError(detail: "Too many files") }
        }
      }
    } catch is Unavailable { return nil }
    try Task.checkCancellation()
    // Rust retains ownership of natural order and deterministic tie breaking.
    return try RustImageEngine.query(assets, options: LibraryQuery())
  }

  private static func date(_ value: timespec) -> Date? {
    // Match the legacy Rust duration_since(UNIX_EPOCH) behavior.
    guard value.tv_sec >= 0 else { return nil }
    return Date(timeIntervalSince1970: Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000)
  }

  private static func linkedAsset(_ url: URL) -> ImageAsset? {
    var info = stat()
    let status = url.withUnsafeFileSystemRepresentation { path in
      path.map { fstatat(AT_FDCWD, $0, &info, 0) } ?? -1
    }
    guard status == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
    return ImageAsset(url: url, byteCount: info.st_size,
      modificationDate: date(info.st_mtimespec), creationDate: date(info.st_birthtimespec),
      photoMarkIdentity: PhotoMarkFileIdentity.read(url)?.key)
  }
}
