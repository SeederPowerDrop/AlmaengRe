import Foundation

/// One small defaults entry per folder. No directory scan, bookmark resolution,
/// image pixels or metadata are needed to remember collection controls.
@MainActor
final class FolderViewPreferences {
  struct Snapshot: Codable, Equatable {
    var query = LibraryQuery()
    var marks = PhotoMarkFilter()
  }

  private let defaults: UserDefaults
  init(defaults: UserDefaults) { self.defaults = defaults }

  private func key(_ folder: URL) -> String {
    "ImageViewer.FolderView.v1." + folder.standardizedFileURL.absoluteString
  }

  func load(_ folder: URL) -> Snapshot {
    guard let data = defaults.data(forKey: key(folder)),
      let value = try? JSONDecoder().decode(Snapshot.self, from: data) else { return Snapshot() }
    return value
  }

  func update(_ folder: URL, change: (inout Snapshot) -> Void) {
    let previous = load(folder)
    var next = previous
    change(&next)
    // Filename and geographic scopes belong to the workspace, not a folder preference.
    next.query.searchText = ""
    next.query.geographicSelection = nil
    guard next != previous, let data = try? JSONEncoder().encode(next) else { return }
    defaults.set(data, forKey: key(folder))
  }
}
