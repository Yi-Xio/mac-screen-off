import Darwin
import Foundation
import OSLog

struct RecoveryServer {
    let control: BrightnessControl
    let owner: pid_t
    let connection: RecoveryConnection
    let logger = Logger(subsystem: "io.github.yixio.MacScreenOff", category: "Recovery")

    func run() throws {
        guard case let .prepare(snapshot)? = try connection.receive(RecoveryRequest.self, timeout: 5_000) else {
            throw RecoveryError.badMessage
        }
        try control.verifyDevices(for: snapshot)
        try connection.send(RecoveryReply.acknowledged)

        var protected: Set<Backlight> = []
        do {
            while let message = try connection.receive(RecoveryRequest.self) {
                switch message {
                case .prepare:
                    throw RecoveryError.badMessage
                case let .protect(backlight):
                    protected.insert(backlight)
                    try connection.send(RecoveryReply.acknowledged)
                case .complete:
                    try? connection.send(RecoveryReply.acknowledged)
                    return
                case let .takeOver(pending):
                    try? connection.send(RecoveryReply.acknowledged)
                    restore(protected.intersection(pending), snapshot: snapshot)
                    return
                }
            }
        } catch {
            logger.error("恢复连接中断。\(error.localizedDescription, privacy: .public)")
        }
        guard !protected.isEmpty else { return }

        // EOF can also mean that a live app closed its end of the pipe.
        // Reparenting confirms that the original parent can no longer write.
        while getppid() == owner { Thread.sleep(forTimeInterval: 0.1) }
        restore(protected, snapshot: snapshot)
    }

    private func restore(_ protected: Set<Backlight>, snapshot: BrightnessSnapshot) {
        var pending = protected
        var failures: [Backlight: Int] = [:]
        while !pending.isEmpty {
            for backlight in Backlight.allCases where pending.contains(backlight) {
                do {
                    let writes = try control.restore(backlight, snapshot: snapshot)
                    logger.notice("已接管恢复 \(backlight.rawValue, privacy: .public)，\(backlight.controlledSetting, privacy: .public)写入 \(writes) 次。")
                    pending.remove(backlight)
                } catch BrightnessError.sessionUnavailable, BrightnessError.unavailable {
                    continue
                } catch {
                    let count = failures[backlight, default: 0] + 1
                    failures[backlight] = count
                    logger.error("恢复 \(backlight.rawValue, privacy: .public) 失败。\(error.localizedDescription, privacy: .public)")
                    if count >= 3 { pending.remove(backlight) }
                }
            }
            if !pending.isEmpty { Thread.sleep(forTimeInterval: 1) }
        }
    }
}

final class RecoveryLock {
    private let descriptor: Int32

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("io.github.yixio.MacScreenOff.recovery.lock")
        let descriptor = Darwin.open(url.path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw RecoveryError.rejected("无法建立本轮恢复保护。") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            throw RecoveryError.rejected("上一轮亮度恢复仍在进行。")
        }
        self.descriptor = descriptor
    }

    deinit { Darwin.close(descriptor) }
}
