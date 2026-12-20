import AppKit
import Combine

@MainActor
final class AppUpdateCenter: ObservableObject {
  enum Status: Equatable {
    case idle, checking, current, checkFailed, downloading, installFailed
    case available(ReleaseUpdate, busy: Bool)
  }

  @Published private(set) var status = Status.idle
  @Published private(set) var working = false
  @Published var checksAtLaunch: Bool {
    didSet { defaults.set(checksAtLaunch, forKey: Self.preference) }
  }
  private static let preference = "ImageViewer.CheckUpdatesAtLaunch"
  private let defaults: UserDefaults
  private let fetch: @Sendable (String) async throws -> ReleaseUpdate?
  private var started = false
  private var task: Task<Void, Never>?
  private var installSignal: Pipe?
  private var preparing = false
  private var waitingToQuit = false

  // A normal quit during staging must allow hdiutil to unmount the image.
  func deferQuitDuringPreparation() -> Bool {
    guard preparing, installSignal == nil else { return false }
    waitingToQuit = true
    task?.cancel()
    return true
  }

  init(defaults: UserDefaults = .standard,
    fetch: @escaping @Sendable (String) async throws -> ReleaseUpdate? = ReleaseUpdate.latest(current:)) {
    self.defaults = defaults
    self.fetch = fetch
    checksAtLaunch = defaults.object(forKey: Self.preference) as? Bool ?? true
  }

  func start() {
    guard !started, Bundle.main.bundleIdentifier == UpdatePackage.identifier else { return }
    started = true
    if CommandLine.arguments.contains("--almaeng-update-failed") {
      status = .installFailed
    } else if checksAtLaunch {
      check(manual: false)
    }
  }

  func check(manual: Bool, version: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) {
    guard !working, let version else { return }
    working = true
    if manual { status = .checking }
    task = Task {
      defer { working = false; task = nil }
      do {
        let release = try await fetch(version)
        try Task.checkCancellation()
        if let release { status = .available(release, busy: false) }
        else { status = manual ? .current : .idle }
      } catch {
        status = manual && !Task.isCancelled ? .checkFailed : .idle
      }
    }
  }

  func dismiss() {
    task?.cancel()
    status = .idle
  }

  static func safeToRestart(_ store: AppStore) -> Bool {
    !store.hasUnsavedImageEdits && !store.hasPendingEditedTransition && !store.editingDialogPresented
      && !store.isBatchBusy && store.batchSheet == nil && !store.isSavingMetadata && !store.isExporting
      && !store.isSettingWallpaper && store.motionMediaAsset == nil && !store.showsAIUpscaling
      && !store.showsPhotoMarkEditor && !store.isLoading && !store.isFiltering
  }

  private func canRestart(_ store: AppStore) -> Bool {
    Self.safeToRestart(store) && NSApp.modalWindow == nil && NSApp.windows.allSatisfy { $0.attachedSheet == nil }
      && !NSRunningApplication.runningApplications(withBundleIdentifier: UpdatePackage.identifier).contains {
        $0.processIdentifier != getpid() && $0.bundleURL?.resolvingSymlinksInPath() == Bundle.main.bundleURL.resolvingSymlinksInPath()
      }
  }

  func install(_ update: ReleaseUpdate, store: AppStore) {
    guard !working, case .available(let selected, _) = status, selected == update, update.image != nil else { return }
    guard canRestart(store) else { status = .available(update, busy: true); return }
    let app = Bundle.main.bundleURL
    let parent = app.deletingLastPathComponent()
    let helper = app.appendingPathComponent("Contents/Helpers/AlmaengUpdate")
    guard app.pathExtension == "app", !app.pathComponents.contains("AppTranslocation"),
      FileManager.default.isWritableFile(atPath: parent.path),
      FileManager.default.isExecutableFile(atPath: helper.path),
      let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    else { status = .installFailed; return }

    store.pauseSlideshow()
    working = true
    status = .downloading
    preparing = true
    task = Task {
      defer {
        preparing = false
        working = false
        task = nil
        if waitingToQuit {
          waitingToQuit = false
          NSApp.reply(toApplicationShouldTerminate: true)
        }
      }
      do {
        let prepared = try await update.prepare(in: parent)
        // Nothing is exchanged if AppKit cancels termination.
        defer { if installSignal == nil { prepared.discard() } }
        try Task.checkCancellation()
        guard canRestart(store) else { status = .available(update, busy: true); return }
        let process = Process()
        process.executableURL = helper
        process.arguments = [String(getpid()), String(prepared.directory.lastPathComponent.suffix(36)),
          version, prepared.version, prepared.digest]
        let signal = Pipe()
        process.standardInput = signal
        try process.run()
        installSignal = signal
        NSApp.terminate(nil)
        // terminate returns only when cancelled or deferred. Never commit on a cancelled quit.
        if installSignal != nil {
          try? signal.fileHandleForWriting.close()
          installSignal = nil
          status = .available(update, busy: true)
        }
      } catch {
        status = Task.isCancelled ? .idle : .installFailed
      }
    }
  }

  func willTerminate() {
    guard let signal = installSignal else { task?.cancel(); return }
    try? signal.fileHandleForWriting.write(contentsOf: Data("install".utf8))
    try? signal.fileHandleForWriting.close()
  }
}
