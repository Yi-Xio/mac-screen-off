import CoreGraphics
import Darwin
import Foundation
import Security

enum Backlight: String, CaseIterable, Codable, Sendable {
    case display
    case keyboard

    var controlledSetting: String {
        switch self {
        case .display: "亮度"
        case .keyboard: "背光临时控制"
        }
    }
}

struct DesktopSession: Codable, Equatable, Sendable {
    let user: UInt32
    let id: UInt32

    static func current() -> Self? {
        var securitySession = SecuritySessionId()
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any],
              (info["kCGSSessionOnConsoleKey"] as? Bool) == true,
              (info["kCGSessionLoginDoneKey"] as? Bool) == true,
              (info["CGSSessionScreenIsLocked"] as? Bool) != true,
              let user = (info["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value,
              user == getuid(),
              SessionGetInfo(callerSecuritySession, &securitySession, nil) == errSecSuccess,
              securitySession != 0
        else { return nil }
        return Self(user: user, id: securitySession)
    }
}

struct BrightnessSetting: Codable, Equatable, Sendable {
    let device: UInt64
    let level: Float
    let automatic: Bool

    var isValid: Bool { (0...1).contains(level) }
}

struct BrightnessSnapshot: Codable, Equatable, Sendable {
    let session: DesktopSession
    let display: BrightnessSetting
    let keyboard: BrightnessSetting
    let keyboardFactor: Double

    subscript(_ backlight: Backlight) -> BrightnessSetting {
        switch backlight {
        case .display: display
        case .keyboard: keyboard
        }
    }
}

enum BrightnessError: LocalizedError, Equatable {
    case sessionUnavailable
    case unavailable(Backlight)
    case deviceChanged(Backlight)
    case keyboardControlChanged
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .sessionUnavailable: "当前桌面会话不可用。"
        case .unavailable(.display): "未找到可用的内建显示器。"
        case .unavailable(.keyboard): "未找到可用的内建键盘背光。"
        case .deviceChanged(.display): "内建显示器与原设定快照不一致。"
        case .deviceChanged(.keyboard): "内建键盘背光与原设定快照不一致。"
        case .keyboardControlChanged: "键盘背光临时状态已变化，请重新开始。"
        case let .operationFailed(message): message
        }
    }
}
