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
        #expect(try control.snapshot().keyboard.automatic == false)

        let writes = try control.restore(.display, snapshot: snapshot)
        try control.restore(.keyboard, snapshot: snapshot)
        let repeatWrites = try control.restore(.display, snapshot: snapshot)

        #expect(writes == 1)
        #expect(repeatWrites == 0)
        #expect(devices.displayWrites == [0, snapshot.display.level])
        #expect(try control.snapshot() == snapshot)
    }

    @Test func restoresKeyboardBacklightBelowBrightnessTolerance() throws {
        let devices = SimulatedBacklights(keyboardLevel: 0.001)
        let control = devices.control
        let snapshot = try control.snapshot()
        try control.darken(.keyboard, snapshot: snapshot)
        #expect(try control.snapshot().keyboard.level == 0)

        try control.restore(.keyboard, snapshot: snapshot)

        #expect(devices.keyboardWrites == [0, snapshot.keyboard.level])
        #expect(try control.snapshot().keyboard == snapshot.keyboard)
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
        #expect(devices.displayWrites.isEmpty)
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
        try client.send(RecoveryRequest.protect(.display))
        #expect(try client.receive(RecoveryReply.self, timeout: 1_000) == .acknowledged)
        try control.darken(.display, snapshot: snapshot)
        try client.send(RecoveryRequest.takeOver)
        #expect(try client.receive(RecoveryReply.self, timeout: 1_000) == .acknowledged)

        try #require(finished.wait(timeout: .now() + .seconds(2)) == .success)
        let result = try #require(serverResult.withLock { $0 })
        try result.get()
        #expect(devices.displayWrites == [0, snapshot.display.level])
        #expect(devices.keyboardWrites.isEmpty)
        #expect(try control.snapshot() == snapshot)
    }
}

final class SimulatedBacklights: Sendable {
    private struct State {
        var session: DesktopSession? = DesktopSession(user: 501, id: 3)
        var display = BrightnessSetting(device: 11, level: 0.8, automatic: true)
        var keyboard: BrightnessSetting
        var displayWrites: [Float] = []
        var keyboardWrites: [Float] = []
        var verificationSamples: [Float] = []
        var pendingSamples: [Float] = []
    }

    private let state: Mutex<State>

    init(keyboardLevel: Float = 0.4) {
        state = Mutex(State(keyboard: BrightnessSetting(device: 12, level: keyboardLevel, automatic: true)))
    }

    var displayWrites: [Float] { state.withLock { $0.displayWrites } }
    var keyboardWrites: [Float] { state.withLock { $0.keyboardWrites } }
    var control: BrightnessControl {
        BrightnessControl(open: { [self] in open($0) }, currentSession: { [self] in state.withLock { $0.session } }, pause: { _ in })
    }

    func setSession(_ session: DesktopSession?) { state.withLock { $0.session = session } }
    func replaceDisplay() { state.withLock { $0.display = BrightnessSetting(device: 20, level: 0, automatic: true) } }
    func setRestorationSamples(_ samples: [Float]) {
        state.withLock { $0.pendingSamples = samples }
    }

    private func open(_ backlight: Backlight) -> BacklightDevice {
        let initial = state.withLock { backlight == .display ? $0.display : $0.keyboard }
        return BacklightDevice(id: initial.device, readLevel: { [self] in
            state.withLock {
                if backlight == .keyboard { return $0.keyboard.level }
                if !$0.verificationSamples.isEmpty { return $0.verificationSamples.removeFirst() }
                return $0.display.level
            }
        }, readAutomatic: { [self] in
            state.withLock { backlight == .display ? $0.display.automatic : $0.keyboard.automatic }
        }, writeLevel: { [self] level in
            state.withLock {
                switch backlight {
                case .display:
                    $0.displayWrites.append(level)
                    $0.display = BrightnessSetting(device: initial.device, level: level, automatic: $0.display.automatic)
                    $0.verificationSamples = $0.pendingSamples
                    $0.pendingSamples = []
                case .keyboard:
                    $0.keyboardWrites.append(level)
                    $0.keyboard = BrightnessSetting(device: initial.device, level: level, automatic: $0.keyboard.automatic)
                }
            }
        }, writeAutomatic: { [self] automatic in
            state.withLock {
                $0.keyboard = BrightnessSetting(device: $0.keyboard.device, level: $0.keyboard.level, automatic: automatic)
            }
        })
    }
}
