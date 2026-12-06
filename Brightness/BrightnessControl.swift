import Foundation

struct KeyboardBacklightOutput {
    let readFactor: () throws -> Double
    let writeFactor: (Double) throws -> Void
    let readLevel: () throws -> Float
    let adjustmentIsInProgress: () -> Bool

    func isOff() throws -> Bool {
        try readFactor() == 0 && readLevel() == 0
    }
}

struct BacklightDevice {
    enum Control {
        case display(writeLevel: (Float) throws -> Void)
        case keyboard(KeyboardBacklightOutput)
    }

    let id: UInt64
    let readLevel: () throws -> Float
    let readAutomatic: () throws -> Bool
    let control: Control

    var keyboardOutput: KeyboardBacklightOutput {
        get throws {
            guard case let .keyboard(output) = control else { throw BrightnessError.unavailable(.keyboard) }
            return output
        }
    }

    func read() throws -> BrightnessSetting {
        let setting = try BrightnessSetting(device: id, level: readLevel(), automatic: readAutomatic())
        guard setting.isValid else { throw BrightnessError.operationFailed("亮度回读超出有效范围。") }
        return setting
    }
}

struct BrightnessControl: Sendable {
    let open: @Sendable (Backlight) throws -> BacklightDevice
    let currentSession: @Sendable () -> DesktopSession?
    private let isLidClosed: @Sendable () -> Bool
    private let pause: @Sendable (TimeInterval) -> Void

    init(
        open: @escaping @Sendable (Backlight) throws -> BacklightDevice = SystemBacklight.open,
        currentSession: @escaping @Sendable () -> DesktopSession? = DesktopSession.current,
        isLidClosed: @escaping @Sendable () -> Bool = SystemBacklight.isLidClosed,
        pause: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.open = open
        self.currentSession = currentSession
        self.isLidClosed = isLidClosed
        self.pause = pause
    }

    func snapshot() throws -> BrightnessSnapshot {
        guard let session = currentSession() else { throw BrightnessError.sessionUnavailable }
        let display = try open(.display).read()
        let keyboard = try open(.keyboard)
        let settings = try keyboard.read()
        let factor = try keyboard.keyboardOutput.readFactor()
        guard session == currentSession() else { throw BrightnessError.sessionUnavailable }
        return BrightnessSnapshot(session: session, display: display, keyboard: settings, keyboardFactor: factor)
    }

    func verifyDevices(for snapshot: BrightnessSnapshot) throws {
        for backlight in Backlight.allCases {
            _ = try checkedDevice(backlight, snapshot: snapshot).read()
        }
        _ = try checkedKeyboardOutput(snapshot: snapshot).readFactor()
    }

    func darken(_ backlight: Backlight, snapshot: BrightnessSnapshot, beforeWriting: () throws -> Void = {}) throws {
        let device = try checkedDevice(backlight, snapshot: snapshot)
        switch device.control {
        case let .display(writeLevel):
            let current = try device.read()
            guard current.automatic == snapshot.display.automatic else {
                throw BrightnessError.operationFailed("内屏自动调节设定已变化，请重新开始。")
            }
            if current.level > 0 {
                try beforeWriting()
                guard currentSession() == snapshot.session else { throw BrightnessError.sessionUnavailable }
                try writeLevel(0)
            }
            pause(0.22)
            guard try device.read().level <= 0.001 else {
                throw BrightnessError.operationFailed("设为零档后的亮度回读不符。")
            }
        case let .keyboard(output):
            let factor = try output.readFactor()
            guard factor == snapshot.keyboardFactor, !output.adjustmentIsInProgress() else {
                throw BrightnessError.keyboardControlChanged
            }
            if factor > 0 {
                try beforeWriting()
                guard currentSession() == snapshot.session else { throw BrightnessError.sessionUnavailable }
                guard try output.readFactor() == factor, !output.adjustmentIsInProgress() else {
                    throw BrightnessError.keyboardControlChanged
                }
                try output.writeFactor(0)
            }
            pause(0.22)
            guard try output.isOff() else {
                throw BrightnessError.operationFailed("未能临时关闭键盘背光。")
            }
        }
    }

    func keyboardBacklightIsOff(snapshot: BrightnessSnapshot) throws -> Bool {
        if isLidClosed() { return true }
        return try checkedKeyboardOutput(snapshot: snapshot).isOff()
    }

    @discardableResult
    func restore(_ backlight: Backlight, snapshot: BrightnessSnapshot) throws -> Int {
        switch backlight {
        case .display: try restoreDisplay(snapshot: snapshot)
        case .keyboard: try restoreKeyboardOutput(snapshot: snapshot)
        }
    }

    // A one-shot display write is shared by the app and the recovery process.
    private func restoreDisplay(snapshot: BrightnessSnapshot) throws -> Int {
        let saved = snapshot.display
        let device = try checkedDevice(.display, snapshot: snapshot)
        guard case let .display(writeLevel) = device.control else {
            throw BrightnessError.unavailable(.display)
        }
        let current = try device.read()
        let needsWrite = abs(current.level - saved.level) > 0.002
        if needsWrite { try writeLevel(saved.level) }

        var consecutiveMatches = 0
        for _ in 0..<(needsWrite ? 9 : 4) {
            pause(0.2)
            guard currentSession() == snapshot.session else { throw BrightnessError.sessionUnavailable }
            let actual = try device.read()
            if abs(actual.level - saved.level) <= 0.012, actual.automatic == saved.automatic {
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

    private func restoreKeyboardOutput(snapshot: BrightnessSnapshot) throws -> Int {
        guard snapshot.keyboardFactor > 0 else { return 0 }
        let output = try checkedKeyboardOutput(snapshot: snapshot)
        guard try output.readFactor() == 0 else { return 0 }

        // CoreBrightness also updates this factor when the display becomes unavailable.
        // Restore our change only when the original desktop has an active internal display.
        guard !isLidClosed() else { throw BrightnessError.unavailable(.keyboard) }
        _ = try open(.display)
        guard try output.readFactor() == 0 else { return 0 }
        guard currentSession() == snapshot.session else { throw BrightnessError.sessionUnavailable }
        try output.writeFactor(snapshot.keyboardFactor)
        guard try output.readFactor() > 0 else {
            throw BrightnessError.operationFailed("键盘背光临时控制未解除。")
        }
        return 1
    }

    private func checkedKeyboardOutput(snapshot: BrightnessSnapshot) throws -> KeyboardBacklightOutput {
        guard (0...1).contains(snapshot.keyboardFactor) else {
            throw BrightnessError.operationFailed("原键盘背光临时状态无效。")
        }
        return try checkedDevice(.keyboard, snapshot: snapshot).keyboardOutput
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
