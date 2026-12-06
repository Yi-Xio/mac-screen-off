import Darwin
import Foundation
import Synchronization
import Testing

struct BrightnessRecoveryTests {
    @Test func restoresOriginalValuesAndWritesDisplayOnce() throws {
        let devices = SimulatedBacklights()
        let control = devices.control
        let snapshot = try control.snapshot()
        try control.darken(.keyboard, snapshot: snapshot)
        try control.darken(.display, snapshot: snapshot)
        #expect(try control.snapshot().display.level == 0)
        #expect(try control.snapshot().keyboard.level == 0)
        #expect(try control.snapshot().keyboard.automatic == snapshot.keyboard.automatic)

        let writes = try control.restore(.display, snapshot: snapshot)
        try control.restore(.keyboard, snapshot: snapshot)
        let repeatWrites = try control.restore(.display, snapshot: snapshot)
        let repeatKeyboardWrites = try control.restore(.keyboard, snapshot: snapshot)

        #expect(writes == 1)
        #expect(repeatWrites == 0)
        #expect(repeatKeyboardWrites == 0)
        #expect(devices.displayWrites == [0, snapshot.display.level])
        #expect(devices.factorWrites == [0, snapshot.keyboardFactor])
        #expect(try control.snapshot() == snapshot)
    }

    @Test func restoresKeyboardBacklightBelowBrightnessTolerance() throws {
        let devices = SimulatedBacklights(keyboardLevel: 0.001)
        let control = devices.control
        let snapshot = try control.snapshot()
        try control.darken(.keyboard, snapshot: snapshot)
        #expect(try control.snapshot().keyboard.level == 0)

        try control.restore(.keyboard, snapshot: snapshot)

        #expect(devices.factorWrites == [0, snapshot.keyboardFactor])
        #expect(try control.snapshot().keyboard == snapshot.keyboard)
    }

    @Test(arguments: [true, false])
    func restoresSystemBehaviorFromAnInitiallyDarkKeyboard(automatic: Bool) throws {
        let devices = SimulatedBacklights(keyboardLevel: 0, keyboardAutomatic: automatic)
        let control = devices.control
        let snapshot = try control.snapshot()
        try control.darken(.keyboard, snapshot: snapshot)
        let expectedLevel: Float = automatic ? 0.25 : 0
        devices.setKeyboardLevel(expectedLevel)

        #expect(try control.snapshot().keyboard.level == 0)
        #expect(try control.keyboardBacklightIsOff(snapshot: snapshot))
        try control.restore(.keyboard, snapshot: snapshot)
        let after = try control.snapshot().keyboard

        #expect(after.level == expectedLevel)
        #expect(after.automatic == automatic)
        #expect(devices.factorWrites == [0, snapshot.keyboardFactor])
    }

    @Test(arguments: [0.0, 1.0])
    func preservesSystemKeyboardControlAfterItTakesOver(originalFactor: Double) throws {
        let devices = SimulatedBacklights(keyboardFactor: originalFactor)
        let control = devices.control
        let snapshot = try control.snapshot()
        try control.darken(.keyboard, snapshot: snapshot)
        devices.setKeyboardFactor(0.5)

        #expect(try !control.keyboardBacklightIsOff(snapshot: snapshot))
        #expect(try control.restore(.keyboard, snapshot: snapshot) == 0)
        #expect(try control.snapshot().keyboardFactor == 0.5)
        #expect(devices.factorWrites == (originalFactor == 0 ? [] : [0]))
    }

    @Test func quitsAcquiringKeyboardControlIfItChangedWhileArmingRecovery() throws {
        let devices = SimulatedBacklights()
        let control = devices.control
        let snapshot = try control.snapshot()

        #expect(throws: BrightnessError.keyboardControlChanged) {
            try control.darken(.keyboard, snapshot: snapshot) { devices.setKeyboardFactor(0.5) }
        }
        #expect(devices.factorWrites.isEmpty)
        #expect(try control.snapshot().keyboardFactor == 0.5)
    }

    @Test func leavesAnOngoingKeyboardAdjustmentIntact() throws {
        let devices = SimulatedBacklights()
        let control = devices.control
        let snapshot = try control.snapshot()
        devices.startKeyboardAdjustment()

        #expect(throws: BrightnessError.keyboardControlChanged) {
            try control.darken(.keyboard, snapshot: snapshot)
        }
        #expect(devices.factorWrites.isEmpty)
    }

    @Test func defersKeyboardRestorationUntilTheBuiltInDisplayIsUsable() throws {
        let devices = SimulatedBacklights()
        let control = devices.control
        let snapshot = try control.snapshot()
        try control.darken(.keyboard, snapshot: snapshot)
        devices.setLidClosed(true)

        #expect(throws: BrightnessError.unavailable(.keyboard)) {
            try control.restore(.keyboard, snapshot: snapshot)
        }
        devices.setLidClosed(false)
        devices.setDisplayAvailable(false)
        #expect(throws: BrightnessError.unavailable(.display)) {
            try control.restore(.keyboard, snapshot: snapshot)
        }
        #expect(devices.factorWrites == [0])
        devices.setDisplayAvailable(true)
        devices.replaceDisplay()
        #expect(try control.restore(.keyboard, snapshot: snapshot) == 1)
        #expect(devices.factorWrites == [0, snapshot.keyboardFactor])
    }

    @Test func rejectsAChangedDesktopOrDeviceBeforeWriting() throws {
        let devices = SimulatedBacklights()
        let control = devices.control
        let snapshot = try control.snapshot()
        devices.setSession(DesktopSession(user: 502, id: 9))
        #expect(throws: BrightnessError.sessionUnavailable) {
            try control.restore(.display, snapshot: snapshot)
        }
        devices.setSession(snapshot.session)
        devices.replaceDisplay()
        #expect(throws: BrightnessError.deviceChanged(.display)) {
            try control.restore(.display, snapshot: snapshot)
        }
        devices.replaceKeyboard()
        #expect(throws: BrightnessError.deviceChanged(.keyboard)) {
            try control.restore(.keyboard, snapshot: snapshot)
        }
        #expect(devices.displayWrites.isEmpty)
        #expect(devices.factorWrites.isEmpty)
    }

    @Test func finalMatchingSampleAloneDoesNotCountAsRecovery() throws {
        let devices = SimulatedBacklights()
        let control = devices.control
        let snapshot = try control.snapshot()
        try control.darken(.display, snapshot: snapshot)
        devices.setRestorationSamples(Array(repeating: 0, count: 8) + [snapshot.display.level])

        #expect(throws: BrightnessError.self) {
            try control.restore(.display, snapshot: snapshot)
        }
        #expect(devices.displayWrites == [0, snapshot.display.level])
    }

    @Test func confirmedHandoffRestoresOnlyProtectedBacklight() throws {
        let devices = SimulatedBacklights()
        let control = devices.control
        let snapshot = try control.snapshot()
        try handOff(control, snapshot: snapshot, protected: [.display], pending: [.display, .keyboard]) {
            try control.darken(.display, snapshot: snapshot)
            devices.setKeyboardFactor(0)
        }

        #expect(devices.displayWrites == [0, snapshot.display.level])
        #expect(devices.factorWrites.isEmpty)
        #expect(try control.snapshot().display == snapshot.display)
        #expect(try control.snapshot().keyboardFactor == 0)
    }

    @Test func handoffDoesNotReapplyTheRestoredDisplaySnapshot() throws {
        let devices = SimulatedBacklights()
        let control = devices.control
        let snapshot = try control.snapshot()
        try handOff(control, snapshot: snapshot, protected: [.display, .keyboard], pending: [.keyboard]) {
            try control.darken(.keyboard, snapshot: snapshot)
            try control.darken(.display, snapshot: snapshot)
            try control.restore(.display, snapshot: snapshot)
            devices.setDisplayLevel(0.7)
        }

        #expect(devices.displayWrites == [0, snapshot.display.level])
        #expect(devices.factorWrites == [0, snapshot.keyboardFactor])
        #expect(try control.snapshot().display.level == 0.7)
        #expect(try control.snapshot().keyboard == snapshot.keyboard)
    }

    private func handOff(
        _ control: BrightnessControl,
        snapshot: BrightnessSnapshot,
        protected: Set<Backlight>,
        pending: Set<Backlight>,
        change: () throws -> Void
    ) throws {
        let requests = Pipe()
        let replies = Pipe()
        let finished = DispatchSemaphore(value: 0)
        let serverResult = Mutex<Result<Void, Error>?>(nil)
        DispatchQueue.global().async {
            let connection = RecoveryConnection(input: requests.fileHandleForReading, output: replies.fileHandleForWriting)
            defer {
                connection.close()
                finished.signal()
            }
            serverResult.withLock { result in
                result = Result { try RecoveryServer(control: control, owner: getpid(), connection: connection).run() }
            }
        }
        let client = RecoveryConnection(input: replies.fileHandleForReading, output: requests.fileHandleForWriting)
        defer { client.close() }

        try client.send(RecoveryRequest.prepare(snapshot))
        #expect(try client.receive(RecoveryReply.self, timeout: 1_000) == .acknowledged)
        for backlight in Backlight.allCases where protected.contains(backlight) {
            try client.send(RecoveryRequest.protect(backlight))
            #expect(try client.receive(RecoveryReply.self, timeout: 1_000) == .acknowledged)
        }
        try change()
        try client.send(RecoveryRequest.takeOver(pending))
        #expect(try client.receive(RecoveryReply.self, timeout: 1_000) == .acknowledged)

        try #require(finished.wait(timeout: .now() + .seconds(2)) == .success)
        let result = try #require(serverResult.withLock { $0 })
        try result.get()
    }
}

final class SimulatedBacklights: Sendable {
    private struct State {
        var session: DesktopSession? = DesktopSession(user: 501, id: 3)
        var display = BrightnessSetting(device: 11, level: 0.8, automatic: true)
        var keyboard: BrightnessSetting
        var keyboardFactor: Double
        var keyboardAdjustmentInProgress = false
        var lidClosed = false
        var displayAvailable = true
        var displayWrites: [Float] = []
        var factorWrites: [Double] = []
        var verificationSamples: [Float] = []
        var pendingSamples: [Float] = []
    }

    private let state: Mutex<State>

    init(keyboardLevel: Float = 0.4, keyboardAutomatic: Bool = true, keyboardFactor: Double = 1) {
        state = Mutex(State(
            keyboard: BrightnessSetting(device: 12, level: keyboardLevel, automatic: keyboardAutomatic),
            keyboardFactor: keyboardFactor
        ))
    }

    var displayWrites: [Float] { state.withLock { $0.displayWrites } }
    var factorWrites: [Double] { state.withLock { $0.factorWrites } }
    var control: BrightnessControl {
        BrightnessControl(
            open: { [self] in try open($0) },
            currentSession: { [self] in state.withLock { $0.session } },
            isLidClosed: { [self] in state.withLock { $0.lidClosed } },
            pause: { _ in }
        )
    }

    func setSession(_ session: DesktopSession?) { state.withLock { $0.session = session } }
    func replaceDisplay() { state.withLock { $0.display = BrightnessSetting(device: 20, level: 0, automatic: true) } }
    func replaceKeyboard() { state.withLock { $0.keyboard = BrightnessSetting(device: 21, level: 0, automatic: true) } }
    func setLidClosed(_ closed: Bool) { state.withLock { $0.lidClosed = closed } }
    func setDisplayAvailable(_ available: Bool) { state.withLock { $0.displayAvailable = available } }
    func setKeyboardFactor(_ factor: Double) { state.withLock { $0.keyboardFactor = factor } }
    func startKeyboardAdjustment() { state.withLock { $0.keyboardAdjustmentInProgress = true } }

    func setKeyboardLevel(_ level: Float) {
        state.withLock { $0.keyboard = BrightnessSetting(device: $0.keyboard.device, level: level, automatic: $0.keyboard.automatic) }
    }

    func setDisplayLevel(_ level: Float) {
        state.withLock { $0.display = BrightnessSetting(device: $0.display.device, level: level, automatic: $0.display.automatic) }
    }

    func setRestorationSamples(_ samples: [Float]) {
        state.withLock { $0.pendingSamples = samples }
    }

    private func open(_ backlight: Backlight) throws -> BacklightDevice {
        switch backlight {
        case .display: try display()
        case .keyboard: keyboard()
        }
    }

    private func display() throws -> BacklightDevice {
        let initial = try state.withLock {
            guard $0.displayAvailable else { throw BrightnessError.unavailable(.display) }
            return $0.display
        }
        return BacklightDevice(id: initial.device, readLevel: { [self] in
            state.withLock {
                if !$0.verificationSamples.isEmpty { return $0.verificationSamples.removeFirst() }
                return $0.display.level
            }
        }, readAutomatic: { [self] in
            state.withLock { $0.display.automatic }
        }, control: .display(writeLevel: { [self] level in
            state.withLock {
                $0.displayWrites.append(level)
                $0.display = BrightnessSetting(device: initial.device, level: level, automatic: $0.display.automatic)
                $0.verificationSamples = $0.pendingSamples
                $0.pendingSamples = []
            }
        }))
    }

    private func keyboard() -> BacklightDevice {
        let id = state.withLock { $0.keyboard.device }
        let output = KeyboardBacklightOutput(readFactor: { [self] in
            state.withLock { $0.keyboardFactor }
        }, writeFactor: { [self] factor in
            state.withLock {
                $0.factorWrites.append(factor)
                $0.keyboardFactor = factor
            }
        }, readLevel: { [self] in
            state.withLock { $0.keyboardFactor == 0 ? 0 : $0.keyboard.level }
        }, adjustmentIsInProgress: { [self] in
            state.withLock { $0.keyboardAdjustmentInProgress }
        })
        return BacklightDevice(id: id, readLevel: output.readLevel, readAutomatic: { [self] in
            state.withLock { $0.keyboard.automatic }
        }, control: .keyboard(output))
    }
}
