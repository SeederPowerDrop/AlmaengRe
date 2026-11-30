import CAlmaengCore
import Foundation
import Testing
@testable import ImageViewer

struct ResourcePolicyABITests {
  @Test("Swift·C·Rust 자원 정책 ABI의 크기와 모든 정책 결과가 JSON 경로와 같다")
  func typedPolicyMatchesExistingTransport() throws {
    #expect(MemoryLayout<AmResourcePolicyInput>.size == 56)
    #expect(MemoryLayout<AmResourcePolicyInput>.stride == 56)
    #expect(MemoryLayout<AmResourceLimits>.size == 56)
    #expect(MemoryLayout<AmResourcePolicyInput>.offset(of: \.mode) == 24)
    #expect(MemoryLayout<AmResourcePolicyInput>.offset(of: \.memory_pressure) == 48)
    #expect(MemoryLayout<AmResourceLimits>.offset(of: \.visible_task_priority) == 48)
    let modes: [ImageLoadingMode] = [.slow, .normal, .comfortable, .priority]
    let storage: [ImageStorageKind] = [.unknown, .internalSSD, .external, .removable, .network]
    let memory: [UInt64] = [0, 1, 4 << 30, 8 << 30, 16 << 30, 24 << 30, 64 << 30, .max]
    let cores = [-1, 0, 1, 2, 4, 8, 32, Int.max]
    let cpu: [Double?] = [nil, .nan, .infinity, -.infinity, -0.1, 0, 0.6, 0.6499, 0.65, 0.7999, 0.8, 1.1]
    var seed: UInt64 = 137
    func pick(_ count: Int) -> Int {
      seed = seed &* 6364136223846793005 &+ 1442695040888963407
      return Int(seed >> 32) % count
    }
    for _ in 0..<2000 {
      let snapshot = ImageResourceSnapshot(physicalMemory: memory[pick(memory.count)],
        activeProcessorCount: cores[pick(cores.count)], appleSilicon: pick(2) == 1,
        isAppActive: pick(2) == 1, lowPowerMode: pick(2) == 1,
        thermal: ImageThermalLevel(rawValue: pick(4))!,
        memoryPressure: ImageResourcePressure(rawValue: pick(3))!,
        cpuBusyFraction: cpu[pick(cpu.count)])
      for mode in modes {
        for kind in storage {
          let typed = RustImageEngine.limits(mode: mode, snapshot: snapshot, storage: kind)
          let json = try RustImageEngine.limitsUsingJSON(mode: mode, snapshot: snapshot, storage: kind)
          #expect(typed == json)
        }
      }
    }
  }

  @Test("예열된 정책도 모드·활성 상태·부하가 바뀌면 새 예산을 즉시 따른다")
  func governorInvalidatesCachedPoliciesBeforeAdmission() async throws {
    let original = ImageResourceSnapshot(physicalMemory: 24 << 30, activeProcessorCount: 8, appleSilicon: true)
    let kinds: [ImageStorageKind] = [.internalSSD, .external, .removable, .network, .unknown]
    let governor = ImageResourceGovernor(snapshot: original, storageResolver: { url in
      ImageStorageKind(rawValue: url.lastPathComponent) ?? .unknown
    }, monitorsMemoryPressure: false)
    var scenarios = [original]
    var state = original; state.isAppActive = false; scenarios.append(state)
    state = original; state.memoryPressure = .warning; scenarios.append(state)
    state.memoryPressure = .critical; scenarios.append(state)
    state = original; state.lowPowerMode = true; scenarios.append(state)
    state = original; state.thermal = .serious; scenarios.append(state)
    state = original; state.cpuBusyFraction = 0.9; scenarios.append(state)
    scenarios.append(original)
    for mode in [ImageLoadingMode.comfortable, .priority, .slow, .normal] {
      await governor.setMode(mode)
      for snapshot in scenarios {
        await governor.update(snapshot)
        for kind in kinds {
          let url = URL(fileURLWithPath: "/synthetic/\(kind.rawValue)")
          let expected = AdaptiveLoadingPolicy.limits(mode: mode, snapshot: snapshot, storage: kind)
          #expect(await governor.limits(for: url) == expected)
          #expect(await governor.limits(for: url) == expected)
        }
      }
    }
  }
}
