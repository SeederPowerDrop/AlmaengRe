import AppKit
import Darwin

/// Runs only as a child of the app, without elevation. The parent releases
/// the transaction from applicationWillTerminate after saving its workspace.
@main
struct UpdateInstaller {
  static func main() throws {
    let args = CommandLine.arguments
    guard args.count == 6, let pid = Int32(args[1]), let id = UUID(uuidString: args[2]),
      let old = UpdatePackage.Version(args[3]), let new = UpdatePackage.Version(args[4]),
      old < new, FileHandle.standardInput.readDataToEndOfFile() == Data("install".utf8)
    else { return }
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var path = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&path, &size) == 0 else { return }
    let binary = URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
      .resolvingSymlinksInPath()
    let target = binary.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard target.pathExtension == "app",
      binary == target.appendingPathComponent("Contents/Helpers/AlmaengUpdate") else { return }
    let directory = target.deletingLastPathComponent().appendingPathComponent(".almaeng-update-" + id.uuidString)
    let staged = directory.appendingPathComponent(UpdatePackage.filename)
    for _ in 0..<300 {
      if kill(pid, 0) != 0 { break }
      Thread.sleep(forTimeInterval: 0.1)
    }
    guard kill(pid, 0) != 0, errno == ESRCH else { return }

    var exchanged = false
    do {
      guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
        try UpdatePackage.inspect(staged, expectedVersion: args[4]) == args[5]
      else { throw UpdatePackage.Failure.invalid }
      _ = try UpdatePackage.inspect(target, expectedVersion: args[3])
      guard !NSRunningApplication.runningApplications(withBundleIdentifier: UpdatePackage.identifier)
        .contains(where: { $0.bundleURL?.resolvingSymlinksInPath() == target })
      else { return }
      try UpdatePackage.swap(target, staged)
      exchanged = true
      try UpdatePackage.run("/usr/bin/open", ["-n", target.path])
      // Launch Services may accept the request before Gatekeeper finishes.
      // Only dispose of the previous copy after the new process finishes launching.
      for _ in 0..<300 {
        if NSRunningApplication.runningApplications(withBundleIdentifier: UpdatePackage.identifier)
          .contains(where: { $0.bundleURL?.resolvingSymlinksInPath() == target && $0.isFinishedLaunching }) {
          try? FileManager.default.removeItem(at: staged)
          try? FileManager.default.removeItem(at: directory)
          return
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
      }
      if !NSRunningApplication.runningApplications(withBundleIdentifier: UpdatePackage.identifier)
          .contains(where: { $0.bundleURL?.resolvingSymlinksInPath() == target }) {
        throw UpdatePackage.Failure.unavailable
      }
    } catch {
      if exchanged { try UpdatePackage.swap(target, staged) }
      try UpdatePackage.run("/usr/bin/open", ["-n", target.path, "--args", "--almaeng-update-failed"])
    }
  }
}
