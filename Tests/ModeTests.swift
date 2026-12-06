import Foundation
import Synchronization
import Testing

struct ShakeDetectorTests {
    @Test func detectsThreeAlternatingStrokesAtThreshold() {
        var detector = ShakeDetector()
        let samples = [0.0, 16.0, 0.0, 16.0].enumerated().map { index, position in
            detector.moved(to: position, at: Double(index) * 0.1)
        }
        #expect(samples == [false, false, false, true])
    }

    @Test func continuesWaitingForSlowSmallOrOneDirectionMotion() {
        var small = ShakeDetector()
        var slow = ShakeDetector()
        var straight = ShakeDetector()
        for index in 0..<8 {
            let x = index.isMultiple(of: 2) ? 0.0 : 15.0
            let jiggle = small.moved(to: x, at: Double(index) * 0.1)
            let late = slow.moved(to: x * 2, at: Double(index))
            let oneWay = straight.moved(to: Double(index) * 20, at: Double(index) * 0.1)
            #expect(!jiggle && !late && !oneWay)
        }
    }
}

@MainActor
struct ModeTests {
    @Test func oneTriggerAndOneRestoreDespiteDuplicateSignals() async throws {
        let harness = ModeHarness()
        let mode = harness.makeMode()
        mode.start()
        mode.start()
        try await waitFor(.waiting, mode: mode)
        mode.requestExit(.shake)
        mode.requestExit(.inputUnavailable)
        try await waitFor(.idle, mode: mode)
        #expect(harness.steps == ["prepare", "assert", "filter", "keyboard", "display", "wait", "stop", "restore", "release"])
    }

    @Test func permissionFailureHasNoHardwareSideEffects() async throws {
        let harness = ModeHarness()
        let mode = harness.makeMode(denyInput: true)
        mode.start()
        try await waitFor(.idle, mode: mode)
        #expect(mode.message == EventTapError.permissions([.filtering]).errorDescription)
        #expect(harness.steps.isEmpty)
    }

    @Test func partialEntryFailureCleansUpInputAndPower() async throws {
        let harness = ModeHarness(failDisplay: true)
        let mode = harness.makeMode()
        mode.start()
        try await waitFor(.idle, mode: mode)
        #expect(harness.steps == ["prepare", "assert", "filter", "keyboard", "display", "stop", "restore", "release"])
        #expect(mode.message == "测试设备拒绝写入。")
    }

    @Test func sessionInterruptionReleasesPowerBeforeDeferredRecovery() async throws {
        let harness = ModeHarness()
        let mode = harness.makeMode()
        mode.start()
        try await waitFor(.waiting, mode: mode)
        mode.requestExit(.sessionInterrupted)
        try await waitFor(.idle, mode: mode)
        #expect(harness.steps.suffix(3) == ["stop", "release", "defer"])
    }

    @Test func lossOfKeyboardBacklightControlEndsWaitingAndRestores() async throws {
        let harness = ModeHarness()
        let mode = harness.makeMode(monitorInterval: .milliseconds(5))
        mode.start()
        try await waitFor(.waiting, mode: mode)

        harness.loseKeyboardBacklightControl()
        try await waitFor(.idle, mode: mode)

        #expect(harness.steps.suffix(3) == ["stop", "restore", "release"])
        #expect(mode.message == ModeCoordinator.ExitReason.keyboardBacklightUnavailable.message)
    }

    private func waitFor(_ phase: ModeCoordinator.Phase, mode: ModeCoordinator) async throws {
        let stop = ContinuousClock.now + .seconds(2)
        while mode.phase != phase, ContinuousClock.now < stop {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(mode.phase == phase)
    }
}

private final class ModeHarness: Sendable {
    private let log = Mutex<[String]>([])
    private let deviceStatus = Mutex<ModeDeviceStatus>(.ready)
    let failDisplay: Bool
    var steps: [String] { log.withLock { $0 } }
    var waitingStatus: ModeDeviceStatus { deviceStatus.withLock { $0 } }

    init(failDisplay: Bool = false) {
        self.failDisplay = failDisplay
    }

    func record(_ entry: String) { log.withLock { $0.append(entry) } }
    func loseKeyboardBacklightControl() { deviceStatus.withLock { $0 = .keyboardBacklightUnavailable } }

    @MainActor func makeMode(denyInput: Bool = false, monitorInterval: Duration = .seconds(1)) -> ModeCoordinator {
        ModeCoordinator(devices: StubModeDevices(harness: self), makeInput: { _ in
            if denyInput { throw EventTapError.permissions([.filtering]) }
            return StubModeInput(harness: self)
        }, claimPower: {
            self.record("assert")
            return StubDisplayAssertion(harness: self)
        }, sessionIsAvailable: { true }, monitorInterval: monitorInterval)
    }
}

private struct StubModeDevices: ModeDevices {
    let harness: ModeHarness
    private var prepared: Bool { harness.steps.contains("prepare") }

    func prepare() { harness.record("prepare") }
    func darken(_ backlight: Backlight) throws {
        harness.record(backlight.rawValue)
        if harness.failDisplay, backlight == .display { throw BrightnessError.operationFailed("测试设备拒绝写入。") }
    }

    func restore(deferred: Bool) -> String? {
        if prepared { harness.record(deferred ? "defer" : "restore") }
        return nil
    }

    func waitingStatus() -> ModeDeviceStatus { harness.waitingStatus }
}

private final class StubDisplayAssertion: DisplayAssertion {
    let harness: ModeHarness
    init(harness: ModeHarness) { self.harness = harness }
    func release() { harness.record("release") }
}

private final class StubModeInput: ModeInput {
    let harness: ModeHarness
    var isEnabled = true

    init(harness: ModeHarness) { self.harness = harness }
    func beginFiltering() { harness.record("filter") }
    func waitForShake() { harness.record("wait") }
    func stop() {
        isEnabled = false
        harness.record("stop")
    }
}
