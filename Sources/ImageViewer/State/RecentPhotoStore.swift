import Combine
import Foundation
import ImageIO

/// Stores recently opened collections and up to five viewed photos in each.
/// Loading history never opens source files, resolves bookmarks or extracts ZIPs.
@MainActor
final class RecentPhotoStore: ObservableObject {
  nonisolated static let maximumFolderCount = 8
  nonisolated static let maximumPhotosPerFolder = 5
  nonisolated static let homeFolderLimit = 3
  nonisolated static let homePhotoLimit = 4
  nonisolated static let maximumCount = maximumFolderCount * maximumPhotosPerFolder
  nonisolated static let maximumThumbnailBytes = 128 * 1_024
  nonisolated static let maximumThumbnailPixelDimension = 384
  nonisolated static let defaultsKey = "ImageViewer.RecentFolders.v2"
  nonisolated static let legacyDefaultsKey = "ImageViewer.RecentPhotos.v1"

  @Published private(set) var folders: [RecentFolder]
  /// Limit the home presentation without deleting previously saved history.
  var homeFolders: [RecentFolder] {
    folders.prefix(Self.homeFolderLimit).map { folder in
      var displayed = folder
      displayed.photos = Array(folder.photos.prefix(Self.homePhotoLimit))
      return displayed
    }
  }
  /// Preserve the flat read API for thumbnail requests and explicit photo opening.
  var items: [RecentPhoto] { Self.sortedPhotos(folders.flatMap(\.photos)) }
  private let defaults: UserDefaults
  private let fileReads: LibraryFileReadExecutor
  private struct BookmarkWork: Sendable {
    let token: UUID
    let photo: RecentPhoto
    let task: Task<Void, Never>
  }
  private var bookmarkTasks: [String: BookmarkWork] = [:]
  private var pageSave: Task<Void, Never>?
  private var lastPageVisit: ContinuousClock.Instant?

  /// History is updated immediately. Only the optional bookmark and
  /// preview work waits until the most recent multi-photo page settles.
  func waitForPagePause(_ delay: Duration) async throws {
    guard delay > .zero else { return }
    while let visit = lastPageVisit {
      try Task.checkCancellation()
      let deadline = visit + delay
      if deadline <= .now { return }
      try await Task.sleep(until: deadline, clock: .continuous)
    }
  }

  deinit { for work in bookmarkTasks.values { work.task.cancel() } }

  init(defaults: UserDefaults = .standard, fileReads: LibraryFileReadExecutor = .shared) {
    self.defaults = defaults
    self.fileReads = fileReads
    if let data = defaults.data(forKey: Self.defaultsKey) {
      let saved = (try? JSONDecoder().decode([RecentFolder].self, from: data)) ?? []
      folders = Self.normalized(saved)
      if folders != saved { persist() }
      defaults.removeObject(forKey: Self.legacyDefaultsKey)
    } else if let data = defaults.data(forKey: Self.legacyDefaultsKey),
      let saved = try? JSONDecoder().decode([RecentPhoto].self, from: data) {
      folders = Self.normalized(saved.filter(Self.isValidPhoto).map { RecentFolder(migrating: $0) })
      persist()
      defaults.removeObject(forKey: Self.legacyDefaultsKey)
    } else {
      folders = []
    }
  }

  /// Record explicit folder/ZIP opening even if no photo has been displayed yet.
  func recordFolder(url: URL, isArchive: Bool = false, at date: Date = Date()) {
    guard url.isFileURL else { return }
    let location = SessionLocation(url: url.standardizedFileURL)
    let previous = folders.first { $0.id == location.url.absoluteString }
    let folder = RecentFolder(location: location, lastOpened: date, isArchive: isArchive,
      photos: previous?.isArchive == isArchive ? previous?.photos ?? [] : [])
    folders = [folder] + folders.filter { $0.id != folder.id }.prefix(Self.maximumFolderCount - 1)
    persist()
    pruneBookmarkTasks()
  }

  // Scanned children already have the exact parent URL saved when the
  // folder opened. Standardizing it for every frame can stat the volume on
  // the main thread. Keep canonical lookup for aliases and legacy locations.
  func collectionIndex(for asset: ImageAsset) -> Int? {
    let url = asset.archiveOrigin?.archiveURL ?? asset.url.deletingLastPathComponent()
    let id = url.absoluteString
    if let index = folders.firstIndex(where: { $0.id == id }) { return index }
    let canonicalID = url.standardizedFileURL.absoluteString
    return folders.firstIndex { $0.id == canonicalID }
  }

  func record(_ asset: ImageAsset, at date: Date = Date(), deferringFileAccess: Bool = false,
    enrichmentDelay: Duration = .zero, coalescingPageSave: Bool = false) {
    let ext = asset.fileExtension
    guard !asset.isPlaybackMedia, !MediaFormatRegistry.videoExtensions.contains(ext),
      !MediaFormatRegistry.audioExtensions.contains(ext),
      (asset.archiveOrigin?.archiveURL ?? asset.url).isFileURL else { return }
    if deferringFileAccess && enrichmentDelay > .zero { lastPageVisit = .now }
    let id = asset.sessionID
    let existingIndex = collectionIndex(for: asset)
    let existing = existingIndex.map { folders[$0] }
    let previous = existing?.photos.first {
      $0.id == id && $0.modificationDate == asset.modificationDate && $0.byteCount == asset.byteCount
    }
    let location: SessionLocation?
    if deferringFileAccess {
      location = previous?.location
        ?? SessionLocation(url: asset.archiveOrigin?.archiveURL ?? asset.url, bookmark: nil)
    } else { location = nil }
    let photo = RecentPhoto(asset: asset, lastViewed: date, thumbnailData: previous?.thumbnailData,
      location: location, collectionLocation: existing?.location)
    let photos = Array(Self.sortedPhotos([photo] + (existing?.photos ?? []).filter { $0.id != photo.id })
      .prefix(Self.maximumPhotosPerFolder))
    if let existingIndex {
      // A visible comparison pane or late display callback updates its photos,
      // but only an explicit collection open may change the home collection.
      var updated = folders
      updated[existingIndex].photos = photos
      folders = updated
    } else {
      let collectionURL = (asset.archiveOrigin?.archiveURL ?? asset.url.deletingLastPathComponent())
        .standardizedFileURL
      let folder = RecentFolder(location: SessionLocation(url: collectionURL),
        lastOpened: date, isArchive: asset.archiveOrigin != nil, photos: photos)
      folders = [folder] + folders.prefix(Self.maximumFolderCount - 1)
    }
    if coalescingPageSave {
      // Several tiles can present in one SwiftUI transaction. Keep every
      // in-memory visit in order, but encode the bounded history only once.
      if pageSave == nil {
        pageSave = Task { @MainActor [weak self] in
          // Different slots may arrive in separate display transactions.
          // Bound the delay from the first visit, even while holding a key.
          do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
          self?.flushPageSave()
        }
      }
    } else {
      persist()
    }
    pruneBookmarkTasks()
    if deferringFileAccess, photo.location.bookmark == nil,
      folders.contains(where: { $0.photos.contains(where: { $0.id == photo.id }) }) {
      prepareBookmark(for: photo, delay: enrichmentDelay)
    }
  }

  private func prepareBookmark(for photo: RecentPhoto, delay: Duration) {
    if let pending = bookmarkTasks[photo.id],
      pending.photo.location.url == photo.location.url,
      pending.photo.modificationDate == photo.modificationDate,
      pending.photo.byteCount == photo.byteCount { return }
    bookmarkTasks.removeValue(forKey: photo.id)?.task.cancel()
    let token = UUID(), fileReads = fileReads
    let task = Task { [weak self] in
      defer {
        if self?.bookmarkTasks[photo.id]?.token == token { self?.bookmarkTasks.removeValue(forKey: photo.id) }
      }
      do {
        // Record the visit immediately, but let a fast page turn evict
        // transient entries before opening their files for bookmark creation.
        try await self?.waitForPagePause(delay)
        try Task.checkCancellation()
        let location = try await fileReads.value(urls: [photo.location.url], priority: .prefetch) {
          let access = (try? photo.collectionLocation?.resolve()).map { ImageLibraryAccess([$0]) }
          defer { withExtendedLifetime(access) {} }
          return SessionLocation(url: photo.location.url)
        }
        try Task.checkCancellation()
        guard let self, bookmarkTasks[photo.id]?.token == token, location.bookmark != nil,
          let folder = folders.firstIndex(where: { $0.photos.contains(where: { $0.id == photo.id }) }),
          let index = folders[folder].photos.firstIndex(where: { $0.id == photo.id }),
          folders[folder].photos[index].location.url == photo.location.url,
          folders[folder].photos[index].modificationDate == photo.modificationDate,
          folders[folder].photos[index].byteCount == photo.byteCount else { return }
        var updated = folders
        updated[folder].photos[index].location = location
        folders = updated
        persist()
      } catch { /* Persisted collection access remains usable if individual bookmarking fails. */ }
    }
    bookmarkTasks[photo.id] = BookmarkWork(token: token, photo: photo, task: task)
  }

  private func pruneBookmarkTasks() {
    let retained = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    for (id, work) in bookmarkTasks {
      guard let photo = retained[id], photo.location.bookmark == nil,
        photo.location.url == work.photo.location.url,
        photo.modificationDate == work.photo.modificationDate, photo.byteCount == work.photo.byteCount else {
        bookmarkTasks.removeValue(forKey: id)?.task.cancel()
        continue
      }
    }
  }

  /// An asynchronous thumbnail cannot restore a removed photo/folder. A captured
  /// viewing date also excludes a newer visit or file version.
  func setThumbnail(_ data: Data, for id: String, matchingLastViewed date: Date? = nil) {
    guard let folderIndex = folders.firstIndex(where: { $0.photos.contains(where: { $0.id == id }) }),
      let photoIndex = folders[folderIndex].photos.firstIndex(where: { $0.id == id }),
      date == nil || folders[folderIndex].photos[photoIndex].lastViewed == date,
      Self.acceptsThumbnail(data), folders[folderIndex].photos[photoIndex].thumbnailData != data else { return }
    var updated = folders
    updated[folderIndex].photos[photoIndex].thumbnailData = data
    folders = updated
    persist()
    pruneBookmarkTasks()
  }

  func remove(id: String) {
    guard folders.contains(where: { $0.photos.contains(where: { $0.id == id }) }) else { return }
    var updated = folders
    for index in updated.indices { updated[index].photos.removeAll { $0.id == id } }
    folders = updated
    persist()
    pruneBookmarkTasks()
  }

  func removeFolder(id: String) {
    guard folders.contains(where: { $0.id == id }) else { return }
    folders.removeAll { $0.id == id }
    persist()
    pruneBookmarkTasks()
  }

  func reconcileFolderChange(_ change: FolderLocationChange) -> Bool {
    guard folders.contains(where: { change.affects($0.location.url) }) else { return false }
    folders = Self.normalized(folders.compactMap { folder in
      guard change.affects(folder.location.url) else { return folder }
      guard let location = change.updatedLocation(folder.location) else { return nil }
      let photos = folder.photos.compactMap { photo in
        change.updatedLocation(photo.location).map { RecentPhoto(relocating: photo, to: $0, collectionLocation: location) }
      }
      return RecentFolder(location: location, lastOpened: folder.lastOpened,
        isArchive: folder.isArchive, photos: photos)
    })
    persist()
    pruneBookmarkTasks()
    return true
  }

  func clear() {
    pageSave?.cancel()
    pageSave = nil
    for work in bookmarkTasks.values { work.task.cancel() }
    bookmarkTasks.removeAll()
    folders = []
    defaults.removeObject(forKey: Self.defaultsKey)
    defaults.removeObject(forKey: Self.legacyDefaultsKey)
  }

  func flushPageSave() {
    if pageSave != nil { persist() }
  }

  private func persist() {
    pageSave?.cancel()
    pageSave = nil
    guard !folders.isEmpty else {
      defaults.removeObject(forKey: Self.defaultsKey)
      return
    }
    guard let data = try? JSONEncoder().encode(folders) else { return }
    defaults.set(data, forKey: Self.defaultsKey)
  }

  /// Sanitize and merge saved records using metadata only. Stable ties retain the
  /// existing order, including two folder opens recorded within the same instant.
  private static func normalized(_ saved: [RecentFolder]) -> [RecentFolder] {
    var result: [RecentFolder] = []
    let ordered = saved.enumerated().sorted {
      $0.element.lastOpened == $1.element.lastOpened ? $0.offset < $1.offset
        : $0.element.lastOpened > $1.element.lastOpened
    }.map(\.element)
    for candidate in ordered where candidate.location.url.isFileURL {
      let url = candidate.location.url.standardizedFileURL
      let id = url.absoluteString
      var seen: Set<String> = []
      let existingIndex = result.firstIndex { $0.id == id }
      let existing = existingIndex.map { result[$0] }
      guard existing == nil || existing?.isArchive == candidate.isArchive else { continue }
      let photos = sortedPhotos((existing?.photos ?? []) + candidate.photos).filter { photo in
        guard isValidPhoto(photo),
          (photo.archiveEntryPath != nil) == candidate.isArchive else { return false }
        let photoFolder = (candidate.isArchive ? photo.location.url
          : photo.location.url.deletingLastPathComponent()).standardizedFileURL
        return photoFolder == url && seen.insert(photo.id).inserted
      }.prefix(maximumPhotosPerFolder).map { photo in
        var photo = photo
        if let data = photo.thumbnailData, !acceptsThumbnail(data) { photo.thumbnailData = nil }
        return photo
      }
      if let existingIndex, let existing {
        result[existingIndex] = RecentFolder(location: existing.location,
          lastOpened: existing.lastOpened, isArchive: existing.isArchive, photos: photos)
      } else if result.count < maximumFolderCount {
        result.append(RecentFolder(location: candidate.location,
          lastOpened: candidate.lastOpened, isArchive: candidate.isArchive, photos: photos))
      }
    }
    return result
  }

  private static func sortedPhotos(_ photos: [RecentPhoto]) -> [RecentPhoto] {
    photos.enumerated().sorted {
      $0.element.lastViewed == $1.element.lastViewed ? $0.offset < $1.offset
        : $0.element.lastViewed > $1.element.lastViewed
    }.map(\.element)
  }

  private static func isValidPhoto(_ photo: RecentPhoto) -> Bool {
    photo.location.url.isFileURL && !photo.id.isEmpty && !photo.filename.isEmpty
      && !MediaFormatRegistry.isPlaybackMedia(URL(fileURLWithPath: photo.filename))
  }

  private static func acceptsThumbnail(_ data: Data) -> Bool {
    guard !data.isEmpty, data.count <= maximumThumbnailBytes,
      let source = CGImageSourceCreateWithData(data as CFData,
        [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetType(source) as String? == "public.jpeg",
      CGImageSourceGetCount(source) == 1,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
      let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return false }
    return (1...maximumThumbnailPixelDimension).contains(width)
      && (1...maximumThumbnailPixelDimension).contains(height)
  }
}
