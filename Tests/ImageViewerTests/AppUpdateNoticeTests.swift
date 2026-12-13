import Foundation
import Testing

@testable import ImageViewer

@Suite("업데이트 첫 실행 안내")
@MainActor
struct AppUpdateNoticeTests {
  private let original = AppUpdateNotice.Version(release: "1.5.4", build: "152")
  private let update = AppUpdateNotice.Version(release: "1.5.5", build: "153")

  @Test("새로 설치하면 기본 버전만 기록하고 업데이트 안내는 띄우지 않는다")
  func freshInstallation() throws {
    let suite = "AppUpdateNotice.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let clean = AppUpdateNotice(defaults: defaults, version: original)
    clean.checkLaunch()
    #expect(clean.pendingVersion == nil)
    let reopened = AppUpdateNotice(defaults: defaults, version: original, hasLegacyPreferences: true)
    reopened.checkLaunch()
    #expect(reopened.pendingVersion == nil)
  }

  @Test("기존 사용자에게 새 빌드와 버전별 안내를 표시하고 확인을 기억한다")
  func upgradeAndAcknowledge() throws {
    let suite = "AppUpdateNotice.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let legacy = AppUpdateNotice(defaults: defaults, version: update, hasLegacyPreferences: true)
    legacy.checkLaunch()
    #expect(legacy.pendingVersion == update.release)
    let notYetAcknowledged = AppUpdateNotice(defaults: defaults, version: update)
    notYetAcknowledged.checkLaunch()
    #expect(notYetAcknowledged.pendingVersion == update.release)
    notYetAcknowledged.dismiss()
    notYetAcknowledged.checkLaunch()
    #expect(notYetAcknowledged.pendingVersion == nil)
    let afterAcknowledgement = AppUpdateNotice(defaults: defaults, version: update)
    afterAcknowledgement.checkLaunch()
    #expect(afterAcknowledgement.pendingVersion == nil)
  }

  @Test("이전 빌드로 돌아가도 새 빌드 기록과 안내 확인 상태를 보존한다")
  func downgradeAfterBuildUpdate() throws {
    let suite = "AppUpdateNotice.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let older = AppUpdateNotice(defaults: defaults, version: original, hasLegacyPreferences: true)
    older.checkLaunch()
    let newerBuild = AppUpdateNotice.Version(release: original.release, build: "153")
    let newer = AppUpdateNotice(defaults: defaults, version: newerBuild)
    newer.checkLaunch()
    #expect(newer.pendingVersion == original.release)
    older.dismiss()
    let downgrade = AppUpdateNotice(defaults: defaults, version: original)
    downgrade.checkLaunch()
    #expect(downgrade.pendingVersion == nil)
    let relaunch = AppUpdateNotice(defaults: defaults, version: newerBuild)
    relaunch.checkLaunch()
    #expect(relaunch.pendingVersion == original.release)
    relaunch.dismiss()
    let nextRelease = AppUpdateNotice.Version(release: "1.5.10", build: "160")
    let upgrade = AppUpdateNotice(defaults: defaults, version: nextRelease)
    upgrade.checkLaunch()
    #expect(upgrade.pendingVersion == nextRelease.release)
  }
}
