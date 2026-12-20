import AppKit
import SwiftUI

/// Finder의 “다음으로 열기”와 파일 더블클릭을 SwiftUI 화면으로 전달합니다.
@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate, ObservableObject {
  let appearance = AppearanceStore(defaults: OverviewReleaseBenchmark.isolatedDefaults
    ?? ManualViewerQAContext.active?.defaults ?? .standard)
  private var pendingOpenURLs: [URL] = []
  private var openHandler: (@MainActor ([URL]) -> Void)?
  let updates = AppUpdateCenter(defaults: OverviewReleaseBenchmark.isolatedDefaults
    ?? ManualViewerQAContext.active?.defaults ?? .standard)
  var saveWorkspace: (@MainActor () -> Void)?
  weak var editingStore: AppStore?

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let store = editingStore else { return .terminateNow }
    guard !store.hasPendingEditedTransition, !store.editingDialogPresented, !store.isExporting else { return .terminateCancel }
    if store.deferForUnsavedEdits({ [weak self] in
      if self?.updates.deferQuitDuringPreparation() != true { sender.reply(toApplicationShouldTerminate: true) }
    },
      onCancel: { sender.reply(toApplicationShouldTerminate: false) }) { return .terminateLater }
    return updates.deferQuitDuringPreparation() ? .terminateLater : .terminateNow
  }


  func applicationWillFinishLaunching(_ notification: Notification) {
    appearance.apply(to: NSApplication.shared)
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    NativeMenuLocalization.startObserving()
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    guard !urls.isEmpty else { return }
    if let openHandler { openHandler(urls) }
    else { pendingOpenURLs.append(contentsOf: urls) }
  }

  /// Finder can deliver URLs before SwiftUI has installed the root view. Keep
  /// those requests together until the app's store is ready to receive them.
  func attachOpenHandler(_ handler: @escaping @MainActor ([URL]) -> Void) {
    openHandler = handler
    let urls = pendingOpenURLs
    pendingOpenURLs.removeAll()
    if !urls.isEmpty { handler(urls) }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    true
  }

  func applicationWillTerminate(_ notification: Notification) {
    saveWorkspace?()
    updates.willTerminate()
  }
}

/// Space is a tap only until a pointer gesture or another key uses it. Waiting
/// until key-up lets the same key remain a modifier for Space + drag panning.
struct SpaceTapState {
  private(set) var isPending = false
  private var wasUsed = false

  mutating func begin(isRepeat: Bool) {
    guard !isRepeat else { return }
    isPending = true
    wasUsed = false
  }

  mutating func useForGesture() { if isPending { wasUsed = true } }

  mutating func end() -> Bool {
    let isTap = isPending && !wasUsed
    reset()
    return isTap
  }

  mutating func reset() { isPending = false; wasUsed = false }
}

/// Locks one direction per physical gesture. Momentum cannot start a second
/// action; vertical commands follow finger direction under either scroll setting.
struct ViewerTrackpadSwipeState {
  enum Action: Equatable { case horizontal(CGFloat), showInformation, hideInformation }
  private enum Axis { case horizontal, vertical }
  private var delta = CGSize.zero
  private var axis: Axis?
  private var triggered = false

  mutating func reset() { delta = .zero; axis = nil; triggered = false }

  mutating func update(delta value: CGSize, phase: NSEvent.Phase,
    momentumPhase: NSEvent.Phase, inverted: Bool, allowsVertical: Bool) -> Action? {
    if phase.contains(.began) || phase.contains(.mayBegin) { reset() }
    guard momentumPhase.isEmpty else { return nil }
    if phase.contains(.cancelled) { reset(); return nil }
    defer { if phase.contains(.ended) { reset() } }
    guard !triggered else { return nil }
    delta.width += value.width
    delta.height += value.height
    if axis == nil, max(abs(delta.width), abs(delta.height)) >= 12 {
      if abs(delta.width) > abs(delta.height) * 1.35 { axis = .horizontal }
      else if abs(delta.height) > abs(delta.width) * 1.35 { axis = .vertical }
    }
    switch axis {
    case .horizontal where abs(delta.width) >= 70:
      triggered = true
      return .horizontal(delta.width)
    case .vertical where abs(delta.height) >= 70:
      triggered = true
      let fingerY = inverted ? -delta.height : delta.height
      if allowsVertical, !phase.isEmpty { return fingerY > 0 ? .showInformation : .hideInformation }
    default: break
    }
    return nil
  }
}

/// 동적으로 바뀌는 단축키와 트랙패드·보조 마우스 입력을 AppKit 이벤트에서 받습니다.
struct InputEventMonitor: NSViewRepresentable {
  let onKeyDown: @MainActor (NSEvent) -> Bool
  let onPointerPan: @MainActor (PanInputKind, CGSize) -> Bool
  let onHorizontalSwipe: @MainActor (CGFloat) -> Void
  var canHandleSpaceTap: @MainActor () -> Bool = { false }
  var onSpaceTap: @MainActor () -> Void = {}
  var canShowInformation: @MainActor () -> Bool = { false }
  var onShowInformation: @MainActor () -> Void = {}
  var onHideInformation: @MainActor () -> Bool = { false }
  var onSmartMagnify: @MainActor () -> Bool = { false }

  func makeCoordinator() -> Coordinator {
    Coordinator(
      onKeyDown: onKeyDown,
      onPointerPan: onPointerPan,
      onHorizontalSwipe: onHorizontalSwipe,
      canHandleSpaceTap: canHandleSpaceTap,
      onSpaceTap: onSpaceTap,
      canShowInformation: canShowInformation,
      onShowInformation: onShowInformation,
      onHideInformation: onHideInformation,
      onSmartMagnify: onSmartMagnify
    )
  }

  func makeNSView(context: Context) -> NSView {
    let view = InputEventRegionView(frame: .zero)
    context.coordinator.hostView = view
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    context.coordinator.hostView = nsView
    context.coordinator.onKeyDown = onKeyDown
    context.coordinator.onPointerPan = onPointerPan
    context.coordinator.onHorizontalSwipe = onHorizontalSwipe
    context.coordinator.canHandleSpaceTap = canHandleSpaceTap
    context.coordinator.onSpaceTap = onSpaceTap
    context.coordinator.canShowInformation = canShowInformation
    context.coordinator.onShowInformation = onShowInformation
    context.coordinator.onHideInformation = onHideInformation
    context.coordinator.onSmartMagnify = onSmartMagnify
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.hostView = nil
    coordinator.stopMonitoring()
  }

  @MainActor
  final class Coordinator {
    weak var hostView: NSView?
    var onKeyDown: @MainActor (NSEvent) -> Bool
    var onPointerPan: @MainActor (PanInputKind, CGSize) -> Bool
    var onHorizontalSwipe: @MainActor (CGFloat) -> Void
    var canHandleSpaceTap: @MainActor () -> Bool
    var onSpaceTap: @MainActor () -> Void
    var canShowInformation: @MainActor () -> Bool
    var onShowInformation: @MainActor () -> Void
    var onHideInformation: @MainActor () -> Bool
    var onSmartMagnify: @MainActor () -> Bool
    private var keyMonitor: Any?
    private var dragMonitor: Any?
    private var scrollMonitor: Any?
    private var smartMagnifyMonitor: Any?
    private var swipe = ViewerTrackpadSwipeState()
    private var isSpacePressed = false
    private var spaceTap = SpaceTapState()
    private var resignObserver: NSObjectProtocol?

    init(
      onKeyDown: @escaping @MainActor (NSEvent) -> Bool,
      onPointerPan: @escaping @MainActor (PanInputKind, CGSize) -> Bool,
      onHorizontalSwipe: @escaping @MainActor (CGFloat) -> Void,
      canHandleSpaceTap: @escaping @MainActor () -> Bool = { false },
      onSpaceTap: @escaping @MainActor () -> Void = {},
      canShowInformation: @escaping @MainActor () -> Bool = { false },
      onShowInformation: @escaping @MainActor () -> Void = {},
      onHideInformation: @escaping @MainActor () -> Bool = { false },
      onSmartMagnify: @escaping @MainActor () -> Bool = { false }
    ) {
      self.onKeyDown = onKeyDown
      self.onPointerPan = onPointerPan
      self.onHorizontalSwipe = onHorizontalSwipe
      self.canHandleSpaceTap = canHandleSpaceTap
      self.onSpaceTap = onSpaceTap
      self.canShowInformation = canShowInformation
      self.onShowInformation = onShowInformation
      self.onHideInformation = onHideInformation
      self.onSmartMagnify = onSmartMagnify
      resignObserver = NotificationCenter.default.addObserver(
        forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.resetSpaceInput() }
      }

      keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) {
        [weak self] event in
        guard let self else { return event }
        guard belongsToMonitoredWindow(event) else { return event }

        let responder = NSApp.keyWindow?.firstResponder
        return handleKey(event, isTextInput: responder is NSTextView,
          isControl: responder is NSControl) ? nil : event
      }

      dragMonitor = NSEvent.addLocalMonitorForEvents(
        matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown,
          .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
      ) { [weak self] event in
        guard let self, belongsToMonitoredWindow(event) else { return event }
        if isSpacePressed { spaceTap.useForGesture() }
        guard [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(event.type),
          contains(event) else { return event }
        return observeDrag(event) ? nil : event
      }

      scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) {
        [weak self] event in
        guard let self else { return event }
        guard contains(event) else { return event }
        if isSpacePressed { spaceTap.useForGesture() }
        return observeScroll(event) ? nil : event
      }
      // macOS recognizes the trackpad's two-finger double tap independently of
      // secondary clicks, so ordinary right-click menus remain available.
      smartMagnifyMonitor = NSEvent.addLocalMonitorForEvents(matching: .smartMagnify) {
        [weak self] event in
        guard let self, contains(event) else { return event }
        return handleSmartMagnify(modifiers: event.modifierFlags) ? nil : event
      }
    }

    func handleKey(_ event: NSEvent, isTextInput: Bool, isControl: Bool = false) -> Bool {
      let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
      if event.keyCode == 49 {
        isSpacePressed = event.type == .keyDown
        if isTextInput || isControl {
          spaceTap.reset()
          return false
        }
        if event.type == .keyUp {
          let consumed = spaceTap.isPending
          let tapped = spaceTap.end()
          if tapped, plain, canHandleSpaceTap() { onSpaceTap() }
          return consumed
        }
        if plain, canHandleSpaceTap() {
          spaceTap.begin(isRepeat: event.isARepeat)
          return true
        }
        spaceTap.reset()
      } else if event.type == .keyDown {
        spaceTap.useForGesture()
      }
      guard event.type == .keyDown, !isTextInput else { return false }
      return onKeyDown(event)
    }

    private func resetSpaceInput() { isSpacePressed = false; spaceTap.reset(); swipe.reset() }

    func stopMonitoring() {
      resetSpaceInput()
      if let resignObserver {
        NotificationCenter.default.removeObserver(resignObserver)
        self.resignObserver = nil
      }
      if let keyMonitor {
        NSEvent.removeMonitor(keyMonitor)
        self.keyMonitor = nil
      }
      if let dragMonitor {
        NSEvent.removeMonitor(dragMonitor)
        self.dragMonitor = nil
      }
      if let scrollMonitor {
        NSEvent.removeMonitor(scrollMonitor)
        self.scrollMonitor = nil
      }
      if let smartMagnifyMonitor {
        NSEvent.removeMonitor(smartMagnifyMonitor)
        self.smartMagnifyMonitor = nil
      }
    }

    func handleSmartMagnify(modifiers: NSEvent.ModifierFlags = []) -> Bool {
      guard modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
      spaceTap.useForGesture()
      swipe.reset()
      return onSmartMagnify()
    }

    private func observeDrag(_ event: NSEvent) -> Bool {
      let input: PanInputKind
      switch event.buttonNumber {
      case 0 where isSpacePressed:
        input = .spacePrimaryDrag
      case 1:
        input = .secondaryDrag
      case 2:
        input = .middleDrag
      default:
        return false
      }

      // AppKit의 Y축 델타는 SwiftUI 뷰 좌표와 반대이므로 부호를 뒤집습니다.
      let delta = CGSize(width: event.deltaX, height: -event.deltaY)
      return onPointerPan(input, delta)
    }

    private func belongsToMonitoredWindow(_ event: NSEvent) -> Bool {
      guard let monitoredWindow = hostView?.window else { return false }
      return event.window === monitoredWindow
        || (event.window == nil && NSApp.keyWindow === monitoredWindow)
    }

    private func contains(_ event: NSEvent) -> Bool {
      guard belongsToMonitoredWindow(event), let hostView else { return false }
      let localPoint = hostView.convert(event.locationInWindow, from: nil)
      return hostView.bounds.contains(localPoint)
    }

    private func observeScroll(_ event: NSEvent) -> Bool {
      handleScroll(delta: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY),
        phase: event.phase, momentumPhase: event.momentumPhase,
        precise: event.hasPreciseScrollingDeltas, inverted: event.isDirectionInvertedFromDevice,
        modifiers: event.modifierFlags)
    }

    func handleScroll(delta: CGSize, phase: NSEvent.Phase, momentumPhase: NSEvent.Phase,
      precise: Bool, inverted: Bool, modifiers: NSEvent.ModifierFlags = []) -> Bool {
      guard precise else { swipe.reset(); return false }
      if onPointerPan(.trackpadScroll, delta) {
        swipe.reset()
        return true
      }
      let plain = modifiers.intersection([.command, .option, .control, .shift]).isEmpty
      switch swipe.update(delta: delta, phase: phase, momentumPhase: momentumPhase,
        inverted: inverted, allowsVertical: plain && canShowInformation()) {
      case .horizontal(let amount): onHorizontalSwipe(amount)
      case .showInformation:
        onShowInformation()
        return true
      case .hideInformation: return onHideInformation()
      case nil: break
      }
      return false
    }
  }
}

/// 이벤트 영역만 제공하고 SwiftUI의 실제 버튼·제스처 hit testing은 방해하지 않습니다.
private final class InputEventRegionView: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? {
    nil
  }
}
