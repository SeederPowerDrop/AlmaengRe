import Foundation

/// One application process, shared by every window. Intentionally never encoded
/// in preferences or workspace state; a new launch starts with confirmation on.
@MainActor
final class FileDeletionSession {
  static let shared = FileDeletionSession()
  private(set) var skipsConfirmation = false

  func skipForThisRun() { skipsConfirmation = true }
}
