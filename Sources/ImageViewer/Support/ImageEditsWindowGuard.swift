import AppKit
import SwiftUI

/// SwiftUI keeps its own window delegate. Forward its methods and intercept
/// only the close request, before the window or its workspace can be destroyed.
struct ImageEditsWindowGuard: NSViewRepresentable {
  let store: AppStore

  func makeCoordinator() -> Coordinator { Coordinator(store: store) }
  func makeNSView(context: Context) -> Attachment {
    let view = Attachment()
    view.coordinator = context.coordinator
    return view
  }
  func updateNSView(_ view: Attachment, context: Context) { context.coordinator.attach(view.window) }
  static func dismantleNSView(_ view: Attachment, coordinator: Coordinator) { coordinator.detach() }

  final class Attachment: NSView {
    weak var coordinator: Coordinator?
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); coordinator?.attach(window) }
  }

  @MainActor final class Coordinator: NSObject, NSWindowDelegate {
    weak var store: AppStore?
    weak var window: NSWindow?
    // AppKit invokes window delegates and their Objective-C introspection on
    // its UI thread; Objective-C cannot express that Swift actor annotation.
    nonisolated(unsafe) private var original: (any NSWindowDelegate)?

    init(store: AppStore) { self.store = store }
    func attach(_ newWindow: NSWindow?) {
      guard let newWindow, window !== newWindow || newWindow.delegate !== self else { return }
      detach()
      window = newWindow
      original = newWindow.delegate
      newWindow.delegate = self
    }
    func detach() {
      if window?.delegate === self { window?.delegate = original }
      window = nil; original = nil
    }
    override func responds(to selector: Selector!) -> Bool {
      super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }
    override func forwardingTarget(for selector: Selector!) -> Any? {
      if original?.responds(to: selector) == true { return original }
      return super.forwardingTarget(for: selector)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
      guard let store else { return original?.windowShouldClose?(sender) ?? true }
      if store.deferForUnsavedEdits({ [weak sender] in sender?.performClose(nil) }) { return false }
      return original?.windowShouldClose?(sender) ?? true
    }
  }
}
