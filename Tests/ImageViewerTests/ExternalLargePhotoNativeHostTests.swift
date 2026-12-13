import AppKit
import Darwin
import SwiftUI
import XCTest

@testable import ImageViewer

/// A separate synchronous AppKit host: real RootView and native scrolling with
/// isolated defaults/database/cache. It exports aggregates, never screenshots.
final class ExternalLargePhotoNativeHostTests: XCTestCase {
  func testLargeFolderNativeRoundtrip() throws {
    let env = ProcessInfo.processInfo.environment
    try XCTSkipUnless(env["IMAGEVIEWER_EXTERNAL_NATIVE"] == "1")
    // An event-loop Timer cannot fire while SwiftUI blocks the main actor.
    // The opt-in diagnostic process must still terminate on a UI regression.
    let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    watchdog.schedule(deadline: .now() + .seconds(180))
    watchdog.setEventHandler {
      FileHandle.standardError.write(Data("EXTERNAL_NATIVE watchdog_expired\n".utf8))
      _exit(124)
    }
    watchdog.resume()
    defer { watchdog.cancel() }
    try MainActor.assumeIsolated {
      let app = NSApplication.shared
      let previous = app.delegate, policy = app.activationPolicy()
      let delegate = ExternalPhotoNativeDelegate()
      app.delegate = delegate
      _ = app.setActivationPolicy(.regular)
      defer { app.delegate = previous; _ = app.setActivationPolicy(policy) }
      app.run()
      try XCTUnwrap(delegate.outcome).get()
    }
  }
}

@MainActor
private final class ExternalPhotoNativeDelegate: NSObject, NSApplicationDelegate {
  enum Failure: Error { case deadline(String), validation(String) }
  var outcome: Result<Void, any Error>?
  private var timer: Timer?
  private var commonTimer: Timer?
  private var latency: ExternalNativeLatencyRecorder?
  private var lastTick = 0.0, maxTickGap = 0.0
  private var bitmapEvents = 0

  func applicationDidFinishLaunching(_ notification: Notification) {
    Task { @MainActor in
      do { try await run(); outcome = .success(()) }
      catch { outcome = .failure(error) }
      timer?.invalidate()
      commonTimer?.invalidate()
      latency?.stop()
      NSApp.stop(nil)
      if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
        context: nil, subtype: 0, data1: 0, data2: 0) { NSApp.postEvent(event, atStart: false) }
    }
  }

  private func run() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let source = env["IMAGEVIEWER_EXTERNAL_SOURCE"], let destination = env["IMAGEVIEWER_EXTERNAL_OUTPUT"]
      else { throw Failure.validation("explicit_paths") }
    let output = URL(fileURLWithPath: destination, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let root = output.appendingPathComponent("native-runtime-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let suite = "ExternalPhotoNative.\(UUID())", defaults = UserDefaults(suiteName: suite)!
    let store = AppStore(defaults: defaults, monitorsSystemResources: true,
      photoMarkDatabaseURL: root.appendingPathComponent("marks.sqlite"),
      thumbnailDiskCache: ThumbnailDiskCache(directory: root.appendingPathComponent("thumbnails")))
    let shortcuts = ShortcutStore(defaults: defaults)
    let preloader = OverviewThumbnailPreloader()
    let window = NSWindow(contentRect: NSRect(x: 80,y: 80,width: 1240,height: 800),
      styleMask: [.titled,.closable,.resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    // A CLI XCTest host may be denied foreground activation while Codex is in
    // another/full-screen Space. Expose this transient diagnostic window there;
    // retain the real inactive/occlusion governor inputs instead of forging them.
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    window.level = .floating
    let host = NSHostingView(rootView: RootView(store: store, shortcuts: shortcuts,
      overviewPreloader: preloader, onOverviewBitmapStateApplied: { [weak self] _ in self?.bitmapEvents += 1 }))
    window.contentView = host
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    func progress(_ phase: String) throws {
      try JSONSerialization.data(withJSONObject: ["phase":phase,"files":store.assets.count,
        "bitmapEvents":bitmapEvents,"mode":String(describing:store.presentationMode),
        "appActive":NSApp.isActive,"windowVisible":window.isVisible,
        "windowOcclusionVisible":window.occlusionState.contains(.visible)], options:[.sortedKeys])
        .write(to:output.appendingPathComponent("native-progress.json"),options:.atomic)
    }
    defer {
      latency?.stop()
      preloader.stop(pipeline: store.thumbnailPipeline)
      store.folderComparison.cancelLoads()
      store.saveSessionNow()
      window.orderOut(nil); window.contentView = nil; window.close()
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: root)
    }
    lastTick = uptime
    let latency = ExternalNativeLatencyRecorder(output: output)
    self.latency = latency
    latency.begin("wait_marks")
    var lastCommonTick = uptime
    commonTimer = Timer(timeInterval: 0.016, repeats: true) { _ in
      MainActor.assumeIsolated {
        let now = ProcessInfo.processInfo.systemUptime
        latency.recordTimerGap(now - lastCommonTick, common: true)
        lastCommonTick = now
      }
    }
    RunLoop.main.add(commonTimer!, forMode: .common)
    timer = Timer.scheduledTimer(withTimeInterval: 0.016, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        let now = self.uptime
        self.maxTickGap = max(self.maxTickGap, now - self.lastTick)
        latency.recordTimerGap(now - self.lastTick, common: false)
        self.lastTick = now
      }
    }
    await store.photoMarks.waitUntilReady()
    store.presentationMode = .overview
    let opened = uptime
    latency.begin("open_folder")
    store.open(urls: [URL(fileURLWithPath: source, isDirectory: true)])
    try await wait("open", seconds: 120) { !store.isLoading && !store.isFiltering && !store.showsHome }
    let listingPublication = uptime - opened
    try require(store.alert == nil && store.assets.count >= (Int(env["IMAGEVIEWER_NATIVE_MIN_FILES"] ?? "50000") ?? 50000), "full_source")
    // Opening from Home intentionally starts the normal single viewer.
    store.presentationMode = .overview
    latency.begin("overview_initial")
    try progress("overview_after_open")
    let all = store.assets
    let legacyValidation = env["IMAGEVIEWER_QA_VALIDATE_ON_MAIN"] == "1"
    let preparationBegan = uptime
    let prepare: @Sendable () -> ([URL], [ImageAsset], Int?) = {
      let raw = all.filter { $0.fileExtension == "dng" }
      let firstPhoto = raw.first ?? all.first(where: { !$0.isPlaybackMedia })
      return (all.map(\.id), raw, firstPhoto.flatMap { first in all.firstIndex(where: { $0.id == first.id }) })
    }
    let prepared = legacyValidation ? (all.map(\.id), [ImageAsset](), Optional<Int>.none)
      : await Task.detached(operation: prepare).value
    let allIDs = prepared.0
    var raw = prepared.1, firstPhotoIndex = prepared.2
    var oraclePreparationSeconds = uptime - preparationBegan
    do { try await wait("initial_bitmaps", seconds: 45) { self.bitmapEvents > 0 } }
    catch { try progress("initial_bitmaps_timeout"); throw error }
    try await wait("scroll_anchor", seconds: 45) { OverviewBenchmarkScrollTarget.find(in: host) != nil }
    try progress("first_bitmaps")
    var rows: [[String: Any]] = []
    // Cover nearby forward/reverse movement and distant portions. This is a
    // sampled traversal, never described as rendering all 55,998 entries.
    for fraction in [0.0,0.001,0.003,0.006,0.003,0.001,0.0,0.5,1.0,0.5,0.0] {
      latency.begin("scroll_\(fraction)")
      guard let scroll = OverviewBenchmarkScrollTarget.find(in: host), let document = scroll.documentView
        else { throw Failure.validation("native_scroll") }
      let maximum = max(0, document.bounds.height - scroll.contentView.bounds.height)
      scroll.contentView.scroll(to: CGPoint(x: 0,y: maximum * fraction))
      scroll.reflectScrolledClipView(scroll.contentView)
      try await Task.sleep(for: .milliseconds(500))
      rows.append(["action":"scroll", "fraction":fraction, "bitmapEvents":bitmapEvents])
      try progress("scroll_\(fraction)")
    }
    for (label, query) in [("RAW",LibraryQuery(formats:[.raw])),("JPEG",LibraryQuery(formats:[.jpeg])),
      ("filename_subset",LibraryQuery(searchText:"*picked*")),
      ("empty",LibraryQuery(searchText:"external_native_no_match_zzzz")),("clear",LibraryQuery()),
      ("reverse",LibraryQuery(sort:.nameDescending)),("restore",LibraryQuery())] {
      let began = uptime
      let focusBefore = store.currentAsset?.url
      let selectionBefore = store.selectedURLs
      latency.begin("query_\(label)")
      store.libraryQuery = query
      try await wait(label, seconds: 60) { !store.isFiltering && store.libraryQuery == query }
      let elapsed = uptime - began
      let trace = QueryPerformanceTrace.snapshot(since: began)
      latency.begin("oracle_\(label)")
      let expected = try await Task.detached { try RustImageEngine.query(all, options: query).map(\.id) }.value
      let actual = store.assets
      let matches = legacyValidation ? actual.map(\.id) == expected
        : await Task.detached { actual.map(\.id) == expected }.value
      try require(matches, "query_\(label)")
      if label == "reverse" || label == "restore" {
        try require(store.currentAsset?.url == focusBefore, "sort_focus_\(label)")
        try require(store.selectedURLs == selectionBefore, "sort_selection_\(label)")
      }
      var row: [String: Any] = ["action":label,"secondsToStorePublication":elapsed,"matches":store.assets.count]
      if let trace {
        row["queryTrace"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(trace))
      }
      rows.append(row)
      try progress(label)
      try await Task.sleep(for: .milliseconds(250))
    }
    let restored = store.assets
    let restoredOrder = legacyValidation ? restored.map(\.id) == allIDs
      : await Task.detached { restored.map(\.id) == allIDs }.value
    try require(restoredOrder, "restored_order")
    if legacyValidation {
      let began = uptime
      raw = all.filter { $0.fileExtension == "dng" }
      let firstPhoto = raw.first ?? all.first(where: { !$0.isPlaybackMedia })
      firstPhotoIndex = firstPhoto.flatMap { first in store.assets.firstIndex(where: { $0.id == first.id }) }
      oraclePreparationSeconds += uptime - began
    }
    if let index = firstPhotoIndex {
      latency.begin("viewer_entry")
      store.presentationMode = .viewer
      store.select(index: index)
      for count in [4,6] {
        latency.begin("viewer_\(count)_configure")
        store.setImagesPerPage(count)
        let start = store.pageStartIndex
        let initial = store.visibleAssets.map(\.id)
        try require(initial.count == count, "visible_count")
        for (step, direction) in [1,1,-1,-1].enumerated() {
          latency.begin("viewer_\(count)_page_\(step)")
          store.navigatePage(direction)
          try await Task.sleep(for:.milliseconds(350))
        }
        try require(store.pageStartIndex == start && store.visibleAssets.map(\.id) == initial, "page_roundtrip")
        rows.append(["action":"viewer_page_roundtrip", "visibleCount":count,"restored":true])
      }
    }
    let checksReturnInput = env["IMAGEVIEWER_QA_RETURN_INPUT"] == "1"
    let nextOverviewIndex = store.currentIndex + 1
    let returnInputQueuedAt = uptime
    var returnInputTask: Task<Double?, Never>?
    if checksReturnInput {
      try require(store.assets.indices.contains(nextOverviewIndex), "return_arrow_requires_distinct_target")
      window.makeFirstResponder(nil)
      guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: uptime, windowNumber: window.windowNumber, context: nil,
        characters: "\u{F703}", charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124)
        else { throw Failure.validation("return_key_event") }
      NSApp.postEvent(event, atStart: false)
      returnInputTask = Task { @MainActor in
        for _ in 0..<300 {
          if store.currentIndex == nextOverviewIndex { return ProcessInfo.processInfo.systemUptime - returnInputQueuedAt }
          try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
      }
    }
    latency.begin("overview_return")
    store.presentationMode = .overview
    try await Task.sleep(for:.seconds(1))
    let memory = await store.thumbnailPipeline.cacheSnapshot()
    try require(memory.byteCount <= memory.byteLimit, "cache_budget")
    // Finish the unchanged responsiveness workload before separate UI actions.
    let responsiveness = latency.snapshot(), maximumMeasuredTick = maxTickGap
    latency.stop()
    timer?.invalidate(); commonTimer?.invalidate()
    let returnInputSeconds = await returnInputTask?.value
    if checksReturnInput { try require(returnInputSeconds != nil, "overview_return_first_arrow_not_lost") }
    var focusChecks: [[String: Any]] = []
    let focusSamples = [all.first(where: { !$0.isPlaybackMedia }), all.first(where: { $0.isVideo })].compactMap { $0 }
    for asset in focusSamples {
      store.presentationMode = .viewer
      store.setImagesPerPage(1)
      store.select(asset: asset)
      store.toggleImageFocus(on: asset)
      try await Task.sleep(for: .milliseconds(300))
      host.layoutSubtreeIfNeeded()
      let beforeAsset = store.currentAsset?.id, beforeZoom = store.zoom, beforePan = store.panOffset
      try require(store.isFocusMode, "focus_mode_entered")
      try clickFocusExit(in: window)
      try await Task.sleep(for: .milliseconds(150))
      try require(!store.isFocusMode && store.presentationMode == .viewer && store.currentAsset?.id == beforeAsset
        && store.zoom == beforeZoom && store.panOffset == beforePan, "focus_exit_preserves_view")
      focusChecks.append(["media":asset.isVideo ? "video" : "photo", "nativeMouseClick":true, "viewPreserved":true])
      try progress("focus_exit_\(asset.isVideo ? "video" : "photo")")
    }

    if let photo = all.first(where: { !$0.isPlaybackMedia }) {
      store.select(asset: photo)
      store.updateAdjustments { $0.brightness = 0.1 }
      window.performClose(nil)
      try await Task.sleep(for: .milliseconds(300))
      try require(window.isVisible && store.unsavedImageEdits != nil, "window_close_unsaved_guard")
      let sheet = window.attachedSheet ?? window
      let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: uptime,
        windowNumber: sheet.windowNumber, context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)
      guard let escape else { throw Failure.validation("escape_event") }
      NSApp.sendEvent(escape)
      try await Task.sleep(for: .milliseconds(300))
      try require(window.isVisible && store.unsavedImageEdits == nil && store.hasUnsavedImageEdits,
        "unsaved_sheet_escape_keeps_edits")
      store.undoImageEdit()
      try require(!store.hasUnsavedImageEdits, "undo_after_cancel")
      focusChecks.append(["windowCloseGuard":true,"sheetCancelledByEscape":true,"undoRetained":true])
      try progress("unsaved_close_cancel")
    }
    let report: [String: Any] = ["status":"completed", "files":all.count,
      "listingToStorePublicationSeconds":listingPublication,"bitmapStateEvents":bitmapEvents,
      "maximumMainLoopTickIntervalSeconds":maximumMeasuredTick,"timerIntervalSeconds":0.016,
      "thumbnailMemoryBytes":memory.byteCount,"thumbnailMemoryLimit":memory.byteLimit,
      "rows":rows,"sourcePixelsExported":false,"sourcePathsExported":false,
      "sourceKind":env["IMAGEVIEWER_NATIVE_SOURCE_KIND"] ?? "explicit_real_source",
      "rawCount":raw.count,
      "validationProtocol": (legacyValidation ? "legacy_main_thread_oracle_v1" : "background_full_oracle_v2")
        + (checksReturnInput ? "_with_real_return_arrow" : ""),
      "returnArrowInputSeconds":returnInputSeconds.map { $0 as Any } ?? NSNull(),
      "oraclePreparationSeconds":oraclePreparationSeconds,
      "responsiveness":responsiveness, "focusExitChecks":focusChecks,
      "windowPresentation":"isolated_floating_cross_space_QA_window_real_activity_and_occlusion_inputs",
      "scope":"real_RootView_AppKit_event_loop_sampled_native_scroll_filter_store_publication_and_page_state_no_screen_latency_or_FPS_claim"]
    try JSONSerialization.data(withJSONObject: report,options:[.prettyPrinted,.sortedKeys])
      .write(to:output.appendingPathComponent("native-report.json"),options:.atomic)
  }

  /// SwiftUI does not expose its AX descendants until an accessibility client
  /// enables its bridge. Send real window events to the visible production
  /// button instead of treating an inactive AX bridge as a missing control.
  private func clickFocusExit(in window: NSWindow) throws {
    let rect = window.contentLayoutRect
    let point = NSPoint(x: L10n.languageIdentifier == "ar" ? rect.maxX - 60 : rect.minX + 60,
      y: rect.maxY - 17)
    let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
      timestamp: uptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)
    let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
      timestamp: uptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
    guard let up, let down else { throw Failure.validation("native_mouse_event") }
    // Mouse-down runs AppKit's tracking loop, which must already have an up
    // event queued. Both events are confined to this owned QA window.
    NSApp.postEvent(up, atStart: true)
    window.sendEvent(down)
  }

  private var uptime: Double { ProcessInfo.processInfo.systemUptime }
  private func require(_ value: Bool, _ label: String) throws { if !value { throw Failure.validation(label) } }
  private func wait(_ label: String, seconds: Double, ready: () -> Bool) async throws {
    let deadline = uptime + seconds
    while !ready() {
      if uptime >= deadline { throw Failure.deadline(label) }
      try await Task.sleep(for:.milliseconds(25))
    }
  }
}

/// Bounded, opt-in diagnostics only. A single queued heartbeat distinguishes
/// actual main-queue waiting from a timer suspended by a run-loop mode. The
/// background stall signal lets an external sampler capture a blocked stack.
private final class ExternalNativeLatencyRecorder: @unchecked Sendable {
  private struct Phase {
    let name: String
    let started: Double
    var defaultTimerMax = 0.0, commonTimerMax = 0.0, mainQueueMax = 0.0
    var probes = 0
  }
  private struct Pending: Sendable { let id: Int; let phase: Int; let queued: Double }
  private let lock = NSLock()
  private let clock = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "ExternalNativeLatency", qos: .userInteractive))
  private let output: URL
  private var phases: [Phase] = []
  private var pending: Pending?
  private var sequence = 0, signalledID = -1
  private var publishedPhase = -1
  private struct TimerGap { let from: Double; let to: Double; let common: Bool }
  private var timerGaps: [TimerGap] = []
  private var stopped = false
  private var events: [[String: Any]] = []

  init(output: URL) {
    self.output = output
    clock.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(1))
    clock.setEventHandler { [weak self] in self?.probe() }
    clock.resume()
  }

  func begin(_ name: String) {
    lock.withLock {
      guard !stopped, phases.count < 128 else { return }
      phases.append(Phase(name: name, started: ProcessInfo.processInfo.systemUptime))
    }
  }

  func recordTimerGap(_ gap: Double, common: Bool) {
    lock.withLock {
      guard !phases.isEmpty, !stopped else { return }
      if gap >= 0.1 {
        let now = ProcessInfo.processInfo.systemUptime
        timerGaps.append(TimerGap(from: now - gap, to: now, common: common))
        if timerGaps.count > 32 {
          timerGaps.sort { $0.to - $0.from > $1.to - $1.from }
          timerGaps.removeLast(timerGaps.count - 32)
        }
      }
      if common { phases[phases.count - 1].commonTimerMax = max(phases.last!.commonTimerMax, gap) }
      else { phases[phases.count - 1].defaultTimerMax = max(phases.last!.defaultTimerMax, gap) }
    }
  }

  private func probe() {
    let now = ProcessInfo.processInfo.systemUptime
    var enqueue: Pending?
    var signal: [String: Any]?
    var phaseSignal: [String: Any]?
    lock.withLock {
      guard !stopped, !phases.isEmpty else { return }
      if publishedPhase != phases.count - 1 {
        publishedPhase = phases.count - 1
        phaseSignal = ["phase": phases.last!.name, "startedUptime": phases.last!.started, "pid": getpid()]
      }
      if let pending {
        if now - pending.queued >= 0.15, signalledID != pending.id {
          signalledID = pending.id
          signal = ["id": pending.id, "pid": getpid(), "phase": phases[pending.phase].name,
            "queuedUptime": pending.queued, "observedUptime": now, "waitingSeconds": now - pending.queued]
        }
      } else {
        sequence += 1
        let next = Pending(id: sequence, phase: phases.count - 1, queued: now)
        pending = next
        enqueue = next
      }
    }
    if let phaseSignal, let data = try? JSONSerialization.data(withJSONObject: phaseSignal, options: [.sortedKeys]) {
      try? data.write(to: output.appendingPathComponent("native-phase.json"), options: .atomic)
    }
    if let signal, let data = try? JSONSerialization.data(withJSONObject: signal, options: [.sortedKeys]) {
      try? data.write(to: output.appendingPathComponent("native-stall.json"), options: .atomic)
    }
    if let enqueue {
      DispatchQueue.main.async { [weak self] in self?.completed(enqueue) }
    }
  }

  private func completed(_ request: Pending) {
    let elapsed = ProcessInfo.processInfo.systemUptime - request.queued
    lock.withLock {
      guard !stopped, pending?.id == request.id else { return }
      pending = nil
      phases[request.phase].mainQueueMax = max(phases[request.phase].mainQueueMax, elapsed)
      phases[request.phase].probes += 1
      if elapsed >= 0.1, events.count < 64 {
        events.append(["phase": phases[request.phase].name, "queuedUptime": request.queued,
          "mainQueueWaitingSeconds": elapsed])
      }
    }
  }

  func stop() {
    let cancel = lock.withLock { () -> Bool in
      guard !stopped else { return false }
      stopped = true
      return true
    }
    if cancel { clock.cancel() }
  }

  func snapshot() -> [String: Any] {
    lock.withLock {
      ["probeIntervalSeconds": 0.016, "maximumPendingMainBlocks": 1,
       "scope": "after_window_creation_main_dispatch_wait_and_default_vs_common_runloop_timer_gaps_not_paint_latency_or_FPS",
       "phases": phases.map {
         ["phase": $0.name, "startedUptime": $0.started,
          "defaultTimerMaxIntervalSeconds": $0.defaultTimerMax,
          "commonTimerMaxIntervalSeconds": $0.commonTimerMax,
          "mainQueueMaxWaitingSeconds": $0.mainQueueMax, "mainQueueProbes": $0.probes] as [String: Any]
       }, "mainQueueWaitEvents": events,
       "timerGapIntervals": timerGaps.map { gap -> [String: Any] in
         let beginning = phases.last(where: { $0.started <= gap.from })
         let ending = phases.last(where: { $0.started <= gap.to })
         return ["fromUptime":gap.from, "toUptime":gap.to, "seconds":gap.to-gap.from,
           "commonMode":gap.common, "fromPhase":beginning?.name ?? "before_measurement",
           "toPhase":ending?.name ?? "unknown",
           "secondsBeforeAttributedPhase":ending.map { max(0, $0.started-gap.from) } ?? 0,
           "secondsWithinAttributedPhase":ending.map { gap.to-max(gap.from,$0.started) } ?? 0]
       }]
    }
  }
}
