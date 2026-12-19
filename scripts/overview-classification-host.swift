import AppKit
import Darwin
import SwiftUI

@testable import ImageViewer

@MainActor
private final class ExternalPhotoNativeDelegate: NSObject, NSApplicationDelegate {
  enum Failure: Error {
    case deadline(String)
    case validation(String)
  }
  var outcome: Result<Void, any Error>?
  private var applied = [URL: ThumbnailBitmapStateEvent]()
  func applicationDidFinishLaunching(_ notification: Notification) {
    Task { @MainActor in
      do {
        try await run()
        outcome = .success(())
      } catch { outcome = .failure(error) }
      NSApp.stop(nil)
      if let event = NSEvent.otherEvent(
        with: .applicationDefined, location: .zero,
        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
        context: nil, subtype: 0, data1: 0, data2: 0)
      {
        NSApp.postEvent(event, atStart: false)
      }
    }
  }

  private func run() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let source = env["IMAGEVIEWER_EXTERNAL_SOURCE"],
      let destination = env["IMAGEVIEWER_EXTERNAL_OUTPUT"]
    else { throw Failure.validation("explicit_paths") }
    let output = URL(fileURLWithPath: destination, isDirectory: true).resolvingSymlinksInPath()
    let input = URL(fileURLWithPath: source, isDirectory: true).resolvingSymlinksInPath()
    try require(!output.pathComponents.starts(with: input.pathComponents), "separate_output")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let root = output.appendingPathComponent("native-runtime-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let suite = "ExternalPhotoNative.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    let store = AppStore(
      defaults: defaults, monitorsSystemResources: true,
      photoMarkDatabaseURL: root.appendingPathComponent("marks.sqlite"),
      thumbnailDiskCache: ThumbnailDiskCache(directory: root.appendingPathComponent("thumbnails")))
    let shortcuts = ShortcutStore(defaults: defaults)
    let preloader = OverviewThumbnailPreloader()
    let window = NSWindow(
      contentRect: NSRect(x: 80, y: 80, width: 1240, height: 800),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    // A CLI host may be denied foreground activation while Codex is in
    // another/full-screen Space. Expose this transient diagnostic window there;
    // retain the real inactive/occlusion governor inputs instead of forging them.
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    window.level = .floating
    let host = NSHostingView(
      rootView: RootView(
        store: store, shortcuts: shortcuts,
        overviewPreloader: preloader,
        onOverviewBitmapStateApplied: { [weak self] e in
          if e.pixelWidth > 0 && e.pixelHeight > 0 { self?.applied[e.assetURL] = e }
        }
      ).environment(\.displayScale, 2.0))
    window.contentView = host
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    defer {
      preloader.stop(pipeline: store.thumbnailPipeline)
      store.folderComparison.cancelLoads()
      window.orderOut(nil)
      window.contentView = nil
      window.close()
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: root)
    }
    await store.photoMarks.waitUntilReady()
    store.open(urls: [URL(fileURLWithPath: source, isDirectory: true)])
    try await wait("open", seconds: 120) {
      !store.isLoading && !store.isFiltering && !store.showsHome
    }
    try require(store.alert == nil && !store.assets.isEmpty, "open_source")
    // Opening a folder can restore the viewer. Enter the overview after publication.
    store.presentationMode = .overview
    store.thumbnailSize = OverviewThumbnailSizing.defaultSize
    let assets = store.assets
    let slots = PhotoMarkSlot.allCases
    let photos = assets.filter { !$0.isPlaybackMedia }
    let videos = assets.filter(\.isVideo)
    try require(photos.count >= slots.count, "still_count")
    let jpg = photos.filter { $0.fileExtension == "jpg" }
    let dng = photos.filter { $0.fileExtension == "dng" }
    let pools = jpg.count >= slots.count && dng.count >= slots.count ? [jpg, dng] : [photos]
    let codes: [UInt16] = [18, 19, 20, 21, 12, 13, 14, 15, 0, 1, 2, 3]
    let indices = Dictionary(
      uniqueKeysWithValues: assets.enumerated().map { ($0.element.id, $0.offset) })
    try require(codes.count == slots.count, "shortcut count")
    var groups = [[ImageAsset]]()
    // Derive all four points from the product sizing policy.
    let bounds = OverviewThumbnailSizing.range
    let normal = OverviewThumbnailSizing.defaultSize
    let medium = (bounds.lowerBound + bounds.upperBound) / 2
    let sizes: [CGFloat] = [normal, bounds.lowerBound, medium, bounds.upperBound]
    var records = [[String: Any]]()
    func isFront() -> Bool {
      NSApp.isActive && window.isKeyWindow && window.occlusionState.contains(.visible)
    }
    func native(_ node: NSView) -> OverviewNativeCellGeometryView? {
      if let cell = node as? OverviewNativeCellGeometryView, cell.window === window,
        cell.scope?.collectionRevision == store.assetOrderRevision,
        !cell.isHiddenOrHasHiddenAncestor, cell.enclosingScrollView != nil
      {
        return cell
      }
      for v in node.subviews { if let cell = native(v) { return cell } }
      return nil
    }
    func grid(_ size: CGFloat) -> (NSScrollView, Set<URL>, CGFloat)? {
      guard let cell = native(host), let scope = cell.scope, let reg = cell.registry,
        let scroll = cell.enclosingScrollView,
        let doc = scroll.documentView,
        abs(scope.pointSize - min(size, max(1, scope.paneWidth - 50))) < 0.01
      else { return nil }
      let ids = reg.visibleAssetIDs(in: scroll, window: window, scope: scope)
      guard !ids.isEmpty else { return nil }
      return (scroll, ids, max(0, doc.bounds.height - scroll.contentView.bounds.height))
    }
    func save() throws {
      try JSONSerialization.data(withJSONObject: records, options: [.sortedKeys]).write(
        to: output.appendingPathComponent("grid.json"), options: .atomic)
    }
    @discardableResult
    func check(_ size: CGFloat, _ fraction: Double, _ tag: String, _ expected: Set<URL>? = nil)
      async throws -> Set<URL>
    {
      let start = uptime
      if store.thumbnailSize != size {
        store.overviewThumbnailSize.previewAfterDragPause((size + store.thumbnailSize) / 2)
        store.thumbnailSize = size
      }
      // A cell from a transient layout can disappear during a filter or resize.
      // Require a continuous settling interval inside the same deadline.
      var attachedSince: Double?
      try await wait("size " + tag, seconds: 10) {
        guard grid(size) != nil else { attachedSince = nil; return false }
        if attachedSince == nil { attachedSince = uptime }
        return uptime - (attachedSince ?? uptime) >= 0.095
      }
      guard let (scroll, _, height) = grid(size), let doc = scroll.documentView else {
        throw Failure.validation("lost_grid")
      }
      if height > 1 {
        scroll.contentView.scroll(to: CGPoint(x: 0, y: height * fraction))
        scroll.reflectScrolledClipView(scroll.contentView)
      }

      var stable = Set<URL>()
      var settled = 0.0
      var measured = Set<URL>()
      var accepted: [URL: Int] = [:]
      var retained = 0
      var offset = 0.0
      let limit = uptime + 16
      while uptime < limit {
        if let (sc, ids, h) = grid(size) {
          if ids != stable {
            stable = ids
            settled = uptime
          }
          offset = h > 1 ? Double(sc.contentView.bounds.minY / h) : 0
          let positioned = h <= 1 || abs(offset - fraction) < 0.12
          if !positioned && uptime - settled > 0.20 {
            sc.contentView.scroll(to: CGPoint(x: 0, y: h * fraction))
            sc.reflectScrolledClipView(sc.contentView)
          }
          // A retained bitmap need not produce a second assignment after a
          // filter. Inspect the actual live cell and match its source version.
          // If only the card label is clipped into view, require an assignment
          // for that URL in this filter, as there is no visible image probe.
          let samples = OverviewBitmapProbeRegistry.visible(in: sc, window: window)
          let byURL = Dictionary(grouping: samples, by: \.assetURL)
          accepted.removeAll(keepingCapacity: true)
          retained = 0
          for id in ids {
            guard let index = indices[id] else { continue }
            let source = assets[index]
            if let visible = byURL[id] {
              guard visible.allSatisfy({ $0.hasBitmap && $0.byteCount == source.byteCount
                && $0.modificationDate == source.modificationDate
                && $0.pixelWidth > 0 && $0.pixelHeight > 0 }), let first = visible.first else { continue }
              accepted[id] = max(first.pixelWidth, first.pixelHeight)
              if self.applied[id] == nil { retained += 1 }
            } else if let event = self.applied[id] {
              accepted[id] = max(event.pixelWidth, event.pixelHeight)
            }
          }
          let hasBitmaps = accepted.count == ids.count
          let matches = expected.map { ids.isSubset(of: $0) } ?? true
          if positioned && matches && hasBitmaps && uptime - settled > 0.12 {
            measured = ids
            break
          }
        }
        try await Task.sleep(for: .milliseconds(45))
      }
      let front = isFront()
      let valid = stable.filter { accepted[$0] != nil }
      let px = valid.compactMap { accepted[$0] }
      let result: [String: Any] = [
        "tag": tag, "size": size, "columns": store.overviewColumnCount, "at": fraction,
        "actual": offset, "active": front, "count": store.assets.count, "visible": stable.count,
        "retained": retained, "ready": valid.count, "current": measured.count, "minPx": px.min() ?? 0,
        "maxPx": px.max() ?? 0, "settledSeconds": uptime - start,
        "viewport": scroll.contentView.bounds.width, "height": doc.bounds.height,
      ]
      records.append(result)
      print(
        tag, size, fraction, offset, store.overviewColumnCount, stable.count, valid.count,
        measured.count, front)
      fflush(nil)
      try save()
      try require(
        front && !measured.isEmpty && measured == stable && valid == stable, "visible " + tag)
      try require(store.thumbnailSize == size && store.overviewColumnCount > 0, "committed")
      return measured
    }
    try await wait("overview", seconds: 45) { grid(normal) != nil && !self.applied.isEmpty }
    for (i, size) in (sizes + [medium, normal]).enumerated() {
      let top = try await check(size, 0, "start")
      try require(top.contains(assets[0].id), "leading")
      if i < 4, let (_, _, h) = grid(size), h > 1 {
        let middle = try await check(size, 0.53, "jump")
        let back = try await check(size, 0, "back")
        try require(back.contains(assets[0].id) && !middle.isEmpty, "restored")
      }
    }
    store.togglePhotoMarking()
    for (i, slot) in slots.enumerated() {
      var group = [ImageAsset]()
      let factor = 2 * i + 1
      for pool in pools {
        let ix = factor * pool.count / (2 * slots.count)
        group.append(pool[ix])
      }
      if i < videos.count {
        group.append(videos[(2 * i + 1) * videos.count / (2 * min(videos.count, slots.count))])
      }
      groups.append(group)
      for (j, a) in group.enumerated() {
        store.selectForBatch(index: indices[a.id]!, modifiers: j == 0 ? [] : .command)
      }
      try require(store.selectedURLs == Set(group.map(\.id)), "selection")
      let ch = slot.keyLabel.lowercased()
      let key = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: uptime,
        windowNumber: window.windowNumber, context: nil, characters: ch,
        charactersIgnoringModifiers: ch, isARepeat: false, keyCode: codes[i])!
      try require(store.handleViewerKeyDown(key, shortcuts: shortcuts), "shortcut")
      try require(group.allSatisfy { store.photoMarks.marks(for: $0) == [slot] }, "membership")
    }
    store.togglePhotoMarking()
    let flushed = await store.photoMarks.flushAsync()
    try require(flushed, "db")
    store.clearSelection()
    for (i, slot) in slots.enumerated() {
      let expected = Set(groups[i].map(\.id))
      self.applied.removeAll()
      store.photoMarkFilter = PhotoMarkFilter(slots: [slot])
      try await wait("filter", seconds: 30) {
        !store.isFiltering && Set(store.assets.map(\.id)) == expected
      }
      store.select(index: 0)
      // Alternate the direction so a large thumbnail can be followed by a small one.
      for size in (i.isMultiple(of: 2) ? sizes : Array(sizes.reversed())) {
        var seen = Set<URL>()
        for fraction in [0.0, 0.5, 1.0] {
          seen.formUnion(try await check(size, fraction, slot.keyLabel, expected))
          if seen == expected { break }
        }
        try require(seen == expected, "all_classified_visible " + slot.keyLabel)
        try require(
          store.assets.allSatisfy { store.photoMarks.marks(for: $0) == [slot] }, "identity")
        records[records.count - 1]["formats"] = groups[i].map(\.fileExtension)
        try save()
      }
    }
    store.photoMarkFilter = PhotoMarkFilter()
    try await wait("clear", seconds: 30) {
      !store.isFiltering && store.assets.count == assets.count
    }
    try require(store.assets.map(\.id) == assets.map(\.id), "order")
    store.select(index: 0)
    try await check(normal, 0, "clear")
    let cache = await store.thumbnailPipeline.cacheSnapshot()
    try require(cache.byteCount <= cache.byteLimit, "budget")
    print("ALL PASS", cache.byteCount, cache.byteLimit)
  }

  private var uptime: Double { ProcessInfo.processInfo.systemUptime }
  private func require(_ value: Bool, _ label: String) throws {
    if !value { throw Failure.validation(label) }
  }
  private func wait(_ label: String, seconds: Double, ready: () -> Bool) async throws {
    let deadline = uptime + seconds
    while !ready() {
      if uptime >= deadline { throw Failure.deadline(label) }
      try await Task.sleep(for: .milliseconds(25))
    }
  }
}

@main @MainActor
struct OverviewChecks {
  static func main() {
    let app = NSApplication.shared
    let delegate = ExternalPhotoNativeDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
    guard case .success = delegate.outcome else {
      if case .failure(let error) = delegate.outcome { print(error) }
      exit(1)
    }
  }
}
