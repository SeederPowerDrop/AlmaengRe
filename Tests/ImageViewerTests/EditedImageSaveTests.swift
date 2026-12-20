import AppKit
import ImageIO
import SwiftUI
import Testing

@testable import ImageViewer

@MainActor
@Suite(.serialized) struct EditedImageSaveTests {
  private func source() throws -> ImageAsset {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("original.png")
    let ctx = try #require(
      CGContext(
        data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 320,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.setFillColor(CGColor(red: 0.6, green: 0.3, blue: 0.1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 40))
    let out = try #require(
      CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(out, try #require(ctx.makeImage()), nil)
    try #require(CGImageDestinationFinalize(out))
    return ImageAsset(url: url, byteCount: nil, modificationDate: nil)
  }

  @Test func copyAndOverwrite() async throws {
    let asset = try source()
    let folder = asset.url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let initial = try Data(contentsOf: asset.url)
    var edits = ImageAdjustments.identity
    edits.rotateClockwise()
    edits.brightness = 0.25
    edits.crop = NormalizedCrop(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
    let request = EditedImageSaveRequest(asset: asset, adjustments: edits)
    #expect(request.originalFormat == .png)
    let exporter = ImageExporter(pipeline: ImagePipeline())
    let copy = folder.appendingPathComponent("changed.jpg")
    try await exporter.saveEdited(
      asset, to: copy, format: .jpeg, quality: 0.72, adjustments: edits,
      replacingOriginal: false, sourceVersion: request.version)
    #expect(try Data(contentsOf: asset.url) == initial)
    let jpeg = try #require(CGImageSourceCreateWithURL(copy as CFURL, nil))
    #expect(CGImageSourceGetType(jpeg) as String? == "public.jpeg")
    let image = try #require(CGImageSourceCreateImageAtIndex(jpeg, 0, nil))
    #expect(image.width == 20 && image.height == 40)
    let originalFrame = try #require(NSBitmapImageRep(data: initial))
    let originalColor = try #require(originalFrame.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
    let editedColor = try #require(
      NSBitmapImageRep(cgImage: image).colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
    #expect(editedColor.greenComponent > originalColor.greenComponent + 0.03)
    let alias = folder.appendingPathComponent("alias.png")
    try FileManager.default.linkItem(at: asset.url, to: alias)
    await #expect(throws: (any Error).self) {
      try await exporter.saveEdited(
        asset, to: alias, format: .png, quality: 1, adjustments: edits,
        replacingOriginal: false, sourceVersion: request.version)
    }
    let overwriteVersion = try BatchFileOperationSourceSnapshot.capture(asset.url)
    try await exporter.saveEdited(
      asset, to: asset.url, format: .png, quality: 1, adjustments: edits,
      replacingOriginal: true, sourceVersion: overwriteVersion)
    let saved = try Data(contentsOf: asset.url)
    let png = try #require(CGImageSourceCreateWithData(saved as CFData, nil))
    let rotated = try #require(CGImageSourceCreateImageAtIndex(png, 0, nil))
    #expect(rotated.width == 20 && rotated.height == 40)
    await #expect(throws: (any Error).self) {
      try await exporter.saveEdited(
        asset, to: asset.url, format: .png, quality: 1, adjustments: edits,
        replacingOriginal: true, sourceVersion: request.version)
    }
    #expect(try Data(contentsOf: asset.url) == saved)
  }

  @Test func saveCommandCommitsEditsOnce() async throws {
    _ = NSApplication.shared
    let asset = try source()
    let dir = asset.url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: dir) }
    let name = "EditedImageSaveTests." + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: name))
    defer { prefs.removePersistentDomain(forName: name) }
    let store = AppStore(
      defaults: prefs, monitorsSystemResources: false,
      photoMarkDatabaseURL: dir.appendingPathComponent("marks.sqlite"), thumbnailDiskCache: nil)
    store.open(urls: [asset.url])
    for _ in 0..<500 where !store.canSaveEditedImage {
      try await Task.sleep(for: .milliseconds(10))
    }
    await store.photoMarks.waitUntilReady()
    store.photoMarks.set(.q, enabled: true, for: [try #require(store.currentAsset)])
    store.rotateClockwise()
    store.presentEditedImageSave()
    let request = try #require(store.editedImageSave)
    store.finishEditedImageSave(request, overwrite: true, format: .png, quality: 1)
    for _ in 0..<500 where store.isExporting || store.isFiltering {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(store.alert == nil)
    #expect(store.currentAdjustments.isIdentity)
    #expect(store.photoMarks.marks(for: try #require(store.currentAsset)) == [.q])
    #expect(store.currentAsset?.url == asset.url)
    let src = try #require(CGImageSourceCreateWithURL(asset.url as CFURL, nil))
    let frame = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
    #expect(frame.width == 40 && frame.height == 80)
  }

  @Test func undoGroupsSliderChangesAndProtectsNavigation() async throws {
    _ = NSApplication.shared
    let asset = try source()
    let folder = asset.url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let other = folder.appendingPathComponent("second.png")
    try FileManager.default.copyItem(at: asset.url, to: other)
    let original = try Data(contentsOf: asset.url)
    let suite = "UndoNavigation." + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let store = AppStore(defaults: prefs, monitorsSystemResources: false,
      photoMarkDatabaseURL: folder.appendingPathComponent("marks.sqlite"), thumbnailDiskCache: nil)
    store.open(urls: [asset.url, other])
    for _ in 0..<500 where store.isLoading || store.isFiltering { try await Task.sleep(for: .milliseconds(10)) }
    try #require(store.currentAsset?.url == asset.url)
    #expect(AppUpdateCenter.safeToRestart(store))
    store.rotateClockwise()
    #expect(!AppUpdateCenter.safeToRestart(store))
    let rotated = store.currentAdjustments
    store.setAdjustmentGesture(true)
    for value in [0.1, 0.2, 0.4] { store.updateAdjustments { $0.brightness = value } }
    store.setAdjustmentGesture(false)
    store.undoImageEdit()
    #expect(store.currentAdjustments == rotated)
    store.redoImageEdit()
    #expect(store.currentAdjustments.brightness == 0.4)
    store.resetAdjustments()
    store.undoImageEdit()
    #expect(store.currentAdjustments.brightness == 0.4)
    let selected = store.selectedURLs
    store.libraryQuery = LibraryQuery(searchText: "second")
    #expect(store.libraryQuery == LibraryQuery() && store.currentAsset?.url == asset.url)
    store.resolveUnsavedImageEdits(.cancel)
    store.navigatePage(1)
    #expect(store.currentAsset?.url == asset.url && store.selectedURLs == selected)
    #expect(store.unsavedImageEdits?.asset.url == asset.url)
    store.resolveUnsavedImageEdits(.cancel)
    #expect(store.currentAsset?.url == asset.url && store.currentAdjustments.brightness == 0.4)
    store.navigatePage(1)
    store.resolveUnsavedImageEdits(.discard)
    #expect(store.currentAsset?.url == other && !store.hasUnsavedImageEdits)
    #expect(AppUpdateCenter.safeToRestart(store))
    #expect(try Data(contentsOf: asset.url) == original)
    store.select(index: 0)
    #expect(store.currentAdjustments.isIdentity)
  }

  @Test func deferredMoveRunsOnlyAfterSuccessfulSaveAndWindowCloseCanCancel() async throws {
    _ = NSApplication.shared
    let asset = try source()
    let folder = asset.url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let other = folder.appendingPathComponent("second.png")
    try FileManager.default.copyItem(at: asset.url, to: other)
    let suite = "SaveNavigation." + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let store = AppStore(defaults: prefs, monitorsSystemResources: false,
      photoMarkDatabaseURL: folder.appendingPathComponent("marks.sqlite"), thumbnailDiskCache: nil)
    store.open(urls: [asset.url, other])
    for _ in 0..<500 where store.isLoading || store.isFiltering { try await Task.sleep(for: .milliseconds(10)) }
    await store.photoMarks.waitUntilReady()
    store.rotateClockwise()
    store.navigatePage(1)
    store.resolveUnsavedImageEdits(.save)
    let request = try #require(store.editedImageSave)
    #expect(store.currentAsset?.url == asset.url)
    store.finishEditedImageSave(request, overwrite: true, format: .png, quality: 1)
    for _ in 0..<500 where store.isExporting || store.isFiltering { try await Task.sleep(for: .milliseconds(10)) }
    #expect(store.currentAsset?.url == other && !store.hasUnsavedImageEdits)
    let src = try #require(CGImageSourceCreateWithURL(asset.url as CFURL, nil))
    let frame = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
    #expect(frame.width == 40 && frame.height == 80)
    store.updateAdjustments { $0.saturation = 0.5 }
    let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 400, height: 300),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let guardDelegate = ImageEditsWindowGuard.Coordinator(store: store)
    guardDelegate.attach(window)
    defer { guardDelegate.detach(); window.close() }
    #expect(!guardDelegate.windowShouldClose(window))
    store.resolveUnsavedImageEdits(.cancel)
    #expect(store.currentAdjustments.saturation == 0.5 && !store.hasPendingEditedTransition)
    var resumed = false, cancelled = false
    #expect(store.deferForUnsavedEdits({ resumed = true }, onCancel: { cancelled = true }))
    store.resolveUnsavedImageEdits(.save)
    store.dismissEditingDialog()
    #expect(cancelled && !resumed && store.hasUnsavedImageEdits)
    store.navigatePage(-1)
    store.resolveUnsavedImageEdits(.save)
    let stale = try #require(store.editedImageSave)
    try Data("file replaced externally".utf8).write(to: other)
    store.finishEditedImageSave(stale, overwrite: true, format: .png, quality: 1)
    for _ in 0..<500 where store.isExporting { try await Task.sleep(for: .milliseconds(10)) }
    #expect(store.alert != nil && store.currentAsset?.url == other && store.hasUnsavedImageEdits)
    #expect(!store.hasPendingEditedTransition)
  }

  @Test func contextCommandWaitsForDecisionAndKeepsItsTarget() async throws {
    _ = NSApplication.shared
    let asset = try source()
    let folder = asset.url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let other = folder.appendingPathComponent("second.png")
    try FileManager.default.copyItem(at: asset.url, to: other)
    let suite = "EditContext." + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let store = AppStore(defaults: prefs, monitorsSystemResources: false,
      photoMarkDatabaseURL: folder.appendingPathComponent("marks.sqlite"), thumbnailDiskCache: nil)
    store.open(urls: [asset.url, other])
    for _ in 0..<500 where store.isLoading || store.isFiltering { try await Task.sleep(for: .milliseconds(10)) }
    await store.photoMarks.waitUntilReady()
    try #require(store.currentAsset?.url == asset.url)
    store.rotateClockwise()
    var targets: [Set<URL>] = []
    let command: (AppStore) -> Void = { targets.append($0.selectedURLs) }
    store.prepareBatchContextSelection(url: other, action: command)
    #expect(targets.isEmpty && store.unsavedImageEdits?.asset.url == asset.url)
    #expect(!store.canSaveEditedImage)
    store.resolveUnsavedImageEdits(.cancel)
    #expect(targets.isEmpty && store.currentAsset?.url == asset.url && store.hasUnsavedImageEdits)
    store.prepareBatchContextSelection(url: other, action: command)
    store.resolveUnsavedImageEdits(.save)
    let request = try #require(store.editedImageSave)
    store.finishEditedImageSave(request, overwrite: true, format: .png, quality: 1)
    for _ in 0..<500 where store.isExporting || store.isFiltering { try await Task.sleep(for: .milliseconds(10)) }
    #expect(targets == [[other]] && store.currentAsset?.url == other)
    store.rotateClockwise()
    store.prepareBatchContextSelection(url: asset.url, action: command)
    store.resolveUnsavedImageEdits(.discard)
    #expect(targets == [[other], [asset.url]] && !store.hasUnsavedImageEdits)
  }

  @Test func folderTrashCancelKeepsDraftAndOriginal() async throws {
    _ = NSApplication.shared
    let asset = try source()
    let folder = asset.url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let original = try Data(contentsOf: asset.url)
    let suite = "EditTrash." + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let store = AppStore(defaults: prefs, monitorsSystemResources: false,
      photoMarkDatabaseURL: folder.appendingPathComponent("marks.sqlite"), thumbnailDiskCache: nil)
    store.open(urls: [asset.url])
    for _ in 0..<500 where store.isLoading || store.isFiltering { try await Task.sleep(for: .milliseconds(10)) }
    store.rotateClockwise()
    try #require(store.hasUnsavedImageEdits)
    await store.trashFolder(try FolderOperationSource(folder))
    try #require(store.unsavedImageEdits?.asset.url == asset.url)
    store.resolveUnsavedImageEdits(.cancel)
    #expect(store.hasUnsavedImageEdits && store.currentAdjustments.normalizedQuarterTurns == 1)
    #expect(try Data(contentsOf: asset.url) == original)
  }

  @Test func editTrackingSurvivesRenameAndUndo() {
    var history = ImageEditHistory()
    let a = ImageAsset(url: URL(fileURLWithPath: "/a.png"), byteCount: nil, modificationDate: nil)
    let b = a.replacingURL(URL(fileURLWithPath: "/b.png"))
    var value = ImageAdjustments.identity
    value.rotateClockwise()
    history.record(a, before: .identity, after: value)
    history.record(b, before: .identity, after: value)
    history.markSaved(b, value: value, replacedOriginal: false)
    history.remap([a.url: b.url, b.url: a.url])
    #expect(history.firstDirtyAsset == b)
    #expect(history.undo(b, current: value) == .identity)
    #expect(history.firstDirtyAsset == nil)
    #expect(history.redo(b, current: .identity) == value)
    #expect(history.firstDirtyAsset == b)
    history.remove(b.url)
    #expect(history.firstDirtyAsset == nil)
  }

  @Test func savedCopyBaselineAndBranchedUndo() {
    let asset = ImageAsset(url: URL(fileURLWithPath: "/synthetic.dng"), byteCount: 1, modificationDate: nil)
    var history = ImageEditHistory()
    var edits = ImageAdjustments.identity
    edits.brightness = 0.3
    history.record(asset, before: .identity, after: edits)
    history.markSaved(asset, value: edits, replacedOriginal: false)
    #expect(history.firstDirtyAsset == nil)
    let undone = history.undo(asset, current: edits)
    #expect(undone == .identity && history.firstDirtyAsset == asset)
    var branch = ImageAdjustments.identity
    branch.saturation = 0.5
    history.record(asset, before: .identity, after: branch)
    #expect(history.redo(asset, current: branch) == nil)
    #expect(history.discard(asset) == edits)
  }

  @Test func multiframeFileOnlyOffersCopy() throws {
    let asset = try source()
    let folder = asset.url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try #require(CGImageSourceCreateWithURL(asset.url as CFURL, nil))
    let multipage = folder.appendingPathComponent("pages.tiff")
    let dest = try #require(
      CGImageDestinationCreateWithURL(multipage as CFURL, "public.tiff" as CFString, 2, nil))
    for _ in 0..<2 { CGImageDestinationAddImageFromSource(dest, source, 0, nil) }
    try #require(CGImageDestinationFinalize(dest))
    #expect(ExportFormat.overwriteFormat(for: multipage) == nil)
  }

  @Test(arguments: [false, true]) func localizedSheet(dark: Bool) async throws {
    _ = NSApplication.shared
    let asset = try source()
    defer { try? FileManager.default.removeItem(at: asset.url.deletingLastPathComponent()) }
    let request = EditedImageSaveRequest(asset: asset, adjustments: .identity)
    let lang = L10n.languageIdentifier
    for key in [
      "edited.save.title", "edited.save.copy", "edited.save.replace", "edited.save.copyOnly",
    ] {
      #expect(L10n.text(key) != key)
    }
    let view = EditedImageSaveSheet(request: request, format: .jpeg, quality: 0.85) { _, _, _ in }
      .background(Color(nsColor: .windowBackgroundColor))
      .environment(\.layoutDirection, lang == "ar" ? .rightToLeft : .leftToRight)
      .environment(\.locale, Locale(identifier: lang)).environment(
        \.colorScheme, dark ? .dark : .light)
    let host = NSHostingView(rootView: view)
    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let size = host.fittingSize
    #expect(size.width <= 660 && size.height <= 600)
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: CGRect(origin: CGPoint(x: -3000, y: -3000), size: size),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.appearance = host.appearance
    window.orderBack(nil)
    defer {
      window.orderOut(nil)
      window.contentView = nil
      window.close()
    }
    try await Task.sleep(for: .milliseconds(100))
    host.layoutSubtreeIfNeeded()
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let data = try #require(bitmap.representation(using: .png, properties: [:]))
    #expect(data.count > 3000)
    if let path = ProcessInfo.processInfo.environment["IMAGEVIEWER_LOCALIZED_CONTROLS_OUTPUT"] {
      try data.write(
        to: URL(fileURLWithPath: path).appendingPathComponent("save-\(lang)-\(dark).png"))
    }
  }
}
