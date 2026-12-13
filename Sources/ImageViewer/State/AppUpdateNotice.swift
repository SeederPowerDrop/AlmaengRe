import Combine
import Foundation

@MainActor
final class AppUpdateNotice: ObservableObject {
  struct Version: Codable, Equatable {
    let release: String
    let build: String

    func isNewer(than other: Self) -> Bool {
      let releaseOrder = release.compare(other.release, options: .numeric)
      if releaseOrder != .orderedSame { return releaseOrder == .orderedDescending }
      return build.compare(other.build, options: .numeric) == .orderedDescending
    }
  }

  private struct Launch: Codable {
    let version: Version
    var needsNotice: Bool
  }

  private static let launchKey = "ImageViewer.UpdateNotice.v1"
  private let defaults: UserDefaults
  private let version: Version?
  private let hasLegacyPreferences: Bool
  private var checkedLaunch = false

  @Published private(set) var pendingVersion: String?

  convenience init(defaults: UserDefaults, bundle: Bundle?) {
    let version: Version?
    if let release = bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
      let build = bundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
      !release.isEmpty, !build.isEmpty {
      version = Version(release: release, build: build)
    } else {
      version = nil
    }
    // Older builds predate the launch record. Check persisted app preferences
    // before the rest of the new installation can write its own defaults.
    let hasLegacyPreferences = bundle?.bundleIdentifier.flatMap {
      defaults.persistentDomain(forName: $0)
    }?.keys.contains { $0.hasPrefix("ImageViewer.") && $0 != Self.launchKey } ?? false
    self.init(defaults: defaults, version: version, hasLegacyPreferences: hasLegacyPreferences)
  }

  init(defaults: UserDefaults, version: Version?, hasLegacyPreferences: Bool = false) {
    self.defaults = defaults
    self.version = version
    self.hasLegacyPreferences = hasLegacyPreferences
  }

  func checkLaunch() {
    guard !checkedLaunch, let version else { return }
    checkedLaunch = true
    let launch: Launch
    if let previous = savedLaunch {
      if version == previous.version {
        launch = previous
      } else {
        guard version.isNewer(than: previous.version) else { return }
        launch = Launch(version: version, needsNotice: true)
        save(launch)
      }
    } else {
      launch = Launch(version: version, needsNotice: hasLegacyPreferences)
      save(launch)
    }
    if launch.needsNotice { pendingVersion = version.release }
  }

  func dismiss() {
    guard pendingVersion != nil else { return }
    pendingVersion = nil
    // An older window must not dismiss the notice for a newer launch.
    guard var launch = savedLaunch, launch.version == version else { return }
    launch.needsNotice = false
    save(launch)
  }

  private var savedLaunch: Launch? {
    guard let data = defaults.data(forKey: Self.launchKey) else { return nil }
    return try? JSONDecoder().decode(Launch.self, from: data)
  }

  private func save(_ launch: Launch) {
    guard let data = try? JSONEncoder().encode(launch) else { return }
    defaults.set(data, forKey: Self.launchKey)
  }
}
