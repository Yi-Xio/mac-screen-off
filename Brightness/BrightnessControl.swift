import Foundation

struct BacklightDevice {
    let id: UInt64
    let readLevel: () throws -> Float
    let readAutomatic: () throws -> Bool
    let writeLevel: (Float) throws -> Void
    var writeAutomatic: ((Bool) throws -> Void)?

    func read() throws -> BrightnessSetting {
        let setting = try BrightnessSetting(device: id, level: readLevel(), automatic: readAutomatic())
        guard setting.isValid else { throw BrightnessError.operationFailed("亮度回读超出有效范围。") }
        return setting
    }
}

struct BrightnessControl: Sendable {
    let open: @Sendable (Backlight) throws -> BacklightDevice
    let currentSession: @Sendable () -> DesktopSession?
    private let pause: @Sendable (TimeInterval) -> Void

    init(
        open: @escaping @Sendable (Backlight) throws -> BacklightDevice = SystemBacklight.open,
        currentSession: @escaping @Sendable () -> DesktopSession? = DesktopSession.current,
        pause: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.open = open
        self.currentSession = currentSession
        self.pause = pause
    }

    func snapshot() throws -> BrightnessSnapshot {
        guard let session = currentSession() else { throw BrightnessError.sessionUnavailable }
        let display = try open(.display).read()
        let keyboard = try open(.keyboard).read()
        guard session == currentSession() else { throw BrightnessError.sessionUnavailable }
        return BrightnessSnapshot(session: session, display: display, keyboard: keyboard)
    }

    func verifyDevices(for snapshot: BrightnessSnapshot) throws {
        for backlight in Backlight.allCases {
            _ = try checkedDevice(backlight, snapshot: snapshot).read()
        }
    }

    func darken(_ backlight: Backlight, snapshot: BrightnessSnapshot) throws {
        let device = try checkedDevice(backlight, snapshot: snapshot)
        let current = try device.read()
        switch backlight {
        case .display:
            guard current.automatic == snapshot.display.automatic else {
                throw BrightnessError.operationFailed("内屏自动调节设定已变化，请重新开始。")
            }
        case .keyboard:
            if current.automatic { try device.writeAutomatic?(false) }
        }
        if current.level > 0 { try device.writeLevel(0) }
        pause(0.22)
        guard try device.read().level <= 0.001 else {
            throw BrightnessError.operationFailed("设为零档后的亮度回读不符。")
        }
    }

    // A one-shot display write is shared by the app and the recovery process.
    @discardableResult
    func restore(_ backlight: Backlight, snapshot: BrightnessSnapshot) throws -> Int {
        let saved = snapshot[backlight]
        let device = try checkedDevice(backlight, snapshot: snapshot)
        let current = try device.read()

        func matchesLevel(_ level: Float, tolerance: Float) -> Bool {
            let matchesOnOff = backlight != .keyboard || (level == 0) == (saved.level == 0)
            return matchesOnOff && abs(level - saved.level) <= tolerance
        }

        let needsWrite = !matchesLevel(current.level, tolerance: 0.002)

        if backlight == .keyboard, let setAutomatic = device.writeAutomatic {
            do {
                if needsWrite, current.automatic { try setAutomatic(false) }
                if needsWrite { try device.writeLevel(saved.level) }
            } catch {
                try? setAutomatic(saved.automatic)
                throw error
            }
            if try device.readAutomatic() != saved.automatic { try setAutomatic(saved.automatic) }
        } else if needsWrite {
            try device.writeLevel(saved.level)
        }

        let interval = backlight == .display ? 0.2 : 0.12
        let sampleCount = backlight == .display && needsWrite ? 9 : 4
        var consecutiveMatches = 0
        for _ in 0..<sampleCount {
            pause(interval)
            guard currentSession() == snapshot.session else { throw BrightnessError.sessionUnavailable }
            let actual = try device.read()
            if matchesLevel(actual.level, tolerance: 0.012), actual.automatic == saved.automatic {
                consecutiveMatches += 1
            } else {
                consecutiveMatches = 0
            }
        }
        guard consecutiveMatches >= 3 else {
            throw BrightnessError.operationFailed("亮度或自动调节未稳定恢复到原设定。")
        }
        return needsWrite ? 1 : 0
    }

    private func checkedDevice(_ backlight: Backlight, snapshot: BrightnessSnapshot) throws -> BacklightDevice {
        guard currentSession() == snapshot.session else { throw BrightnessError.sessionUnavailable }
        let device = try open(backlight)
        guard device.id == snapshot[backlight].device, snapshot[backlight].isValid else {
            throw BrightnessError.deviceChanged(backlight)
        }
        return device
    }
}
