import Foundation

/// A recent photo refers to its original file, or its logical member in a ZIP.
/// The optional JPEG is a bounded preview; full-size image pixels are never kept.
struct RecentPhoto: Codable, Identifiable, Equatable, Sendable {
  let id: String
  var location: SessionLocation
  /// Keeps a newly recorded photo openable across an immediate quit or folder
  /// move, before its individual bookmark finishes on the file worker.
  let collectionLocation: SessionLocation?
  let archiveEntryPath: String?
  let filename: String
  let lastViewed: Date
  let modificationDate: Date?
  let byteCount: Int64?
  var thumbnailData: Data?

  init(asset: ImageAsset, lastViewed: Date = Date(), thumbnailData: Data? = nil,
    location: SessionLocation? = nil, collectionLocation: SessionLocation? = nil) {
    id = asset.sessionID
    self.location = location ?? SessionLocation(url: asset.archiveOrigin?.archiveURL ?? asset.url)
    self.collectionLocation = collectionLocation
    archiveEntryPath = asset.archiveOrigin?.entryPath
    filename = asset.filename
    self.lastViewed = lastViewed
    modificationDate = asset.modificationDate
    byteCount = asset.byteCount
    self.thumbnailData = thumbnailData
  }

  init(relocating photo: RecentPhoto, to location: SessionLocation,
    collectionLocation: SessionLocation? = nil) {
    id = photo.sessionID(for: location.url)
    self.location = location
    self.collectionLocation = collectionLocation
    archiveEntryPath = photo.archiveEntryPath
    filename = photo.filename
    lastViewed = photo.lastViewed
    modificationDate = photo.modificationDate
    byteCount = photo.byteCount
    thumbnailData = photo.thumbnailData
  }

  /// Resolve on explicit opening. The caller keeps security-scoped access alive
  /// while the library is open, just as for any other SessionLocation.
  var fallbackAccessLocation: SessionLocation? {
    guard location.bookmark == nil, let collectionLocation else { return nil }
    let expected = archiveEntryPath == nil ? location.url.deletingLastPathComponent() : location.url
    return collectionLocation.url.standardizedFileURL == expected.standardizedFileURL ? collectionLocation : nil
  }

  func resolvedSourceURL(collectionURL: URL? = nil) throws -> URL {
    if let parent = fallbackAccessLocation {
      let resolved = try collectionURL ?? parent.resolve()
      return (archiveEntryPath == nil ? resolved.appendingPathComponent(location.url.lastPathComponent)
        : resolved).standardizedFileURL
    }
    return try location.resolve().standardizedFileURL
  }

  /// Bookmark resolution may find a moved file/archive. Use its resolved source
  /// to identify the selected photo in the newly opened collection.
  func sessionID(for sourceURL: URL) -> String {
    sourceURL.standardizedFileURL.absoluteString + (archiveEntryPath.map { "#" + $0 } ?? "")
  }

  func matches(_ asset: ImageAsset, sourceURL: URL) -> Bool {
    asset.sessionID == sessionID(for: sourceURL)
  }

  func hasSameVersion(as asset: ImageAsset) -> Bool {
    id == asset.sessionID && modificationDate == asset.modificationDate && byteCount == asset.byteCount
  }
}
