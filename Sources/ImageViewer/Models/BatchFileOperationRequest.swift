import Foundation

/// A sheet owns a frozen selection, including archive leases, until it closes.
struct BatchFileOperationRequest: Identifiable, Sendable {
  let id = UUID()
  let operation: BatchFileOperation
  let assets: [ImageAsset]
  let droppedFolder: URL?
  let access: [ImageLibraryAccess]

  init(operation: BatchFileOperation, assets: [ImageAsset], droppedFolder: URL? = nil,
    access: [ImageLibraryAccess] = []) {
    self.operation = operation
    self.assets = assets
    self.droppedFolder = droppedFolder
    self.access = access
  }

  func allows(_ operation: BatchFileOperation) -> Bool {
    if droppedFolder == nil { return self.operation == operation }
    return operation == .copy || (operation == .move && !assets.contains(where: \.isReadOnly))
  }
}
