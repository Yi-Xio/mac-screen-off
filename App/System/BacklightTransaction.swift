import Foundation
import OSLog

actor BacklightTransaction: ModeDevices {
    private let control: BrightnessControl
    private let logger = Logger(subsystem: "io.github.yixio.MacScreenOff", category: "Mode")
    private var snapshot: BrightnessSnapshot?
    private var recovery: RecoveryClient?
    private var protected: Set<Backlight> = []

    init(control: BrightnessControl = BrightnessControl()) {
        self.control = control
    }

    func prepare() throws {
        let snapshot = try control.snapshot()
        guard snapshot.display.level > 0 else {
            throw BrightnessError.operationFailed("请在内屏亮起时开始。")
        }
        recovery = try RecoveryClient(snapshot: snapshot)
        self.snapshot = snapshot
    }

    func darken(_ backlight: Backlight) throws {
        guard let recovery, let snapshot else { throw RecoveryError.disconnected }
        do {
            try control.darken(backlight, snapshot: snapshot) {
                try recovery.protect(backlight)
                protected.insert(backlight)
            }
        } catch BrightnessError.keyboardControlChanged {
            protected.remove(.keyboard)
            throw BrightnessError.keyboardControlChanged
        }
        logger.notice("已核对 \(backlight.rawValue, privacy: .public) 归零。")
    }

    func waitingStatus() -> ModeDeviceStatus {
        guard recovery?.isRunning == true, let snapshot else { return .recoveryUnavailable }
        do {
            return try control.keyboardBacklightIsOff(snapshot: snapshot) ? .ready : .keyboardBacklightUnavailable
        } catch {
            logger.error("未能核对等待期间的键盘背光。\(error.localizedDescription, privacy: .public)")
            return .keyboardBacklightUnavailable
        }
    }

    func restore(deferred: Bool) -> String? {
        guard let snapshot else { return nil }
        defer {
            self.snapshot = nil
            recovery = nil
            protected.removeAll()
        }
        if !deferred {
            for backlight in Backlight.allCases where protected.contains(backlight) {
                do {
                    let writes = try control.restore(backlight, snapshot: snapshot)
                    logger.notice("已复核 \(backlight.rawValue, privacy: .public) 恢复，\(backlight.controlledSetting, privacy: .public)写入 \(writes) 次。")
                    protected.remove(backlight)
                } catch {
                    logger.error("恢复 \(backlight.rawValue, privacy: .public) 待核对。\(error.localizedDescription, privacy: .public)")
                }
            }
        }
        if protected.isEmpty {
            do {
                try recovery?.complete()
            } catch {
                logger.error("已恢复亮度。结束恢复保护时连接中断。")
            }
            return nil
        }
        do {
            guard let recovery else { throw RecoveryError.disconnected }
            try recovery.takeOver(protected)
            return "恢复助手正在处理尚未恢复的亮度设定。"
        } catch {
            logger.error("恢复交接失败。\(error.localizedDescription, privacy: .public)")
            return "无法确认亮度恢复。请在原桌面会话检查内屏和键盘背光。"
        }
    }
}
