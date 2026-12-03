import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

enum EventAuthorization: CaseIterable, Hashable, Sendable {
    case filtering
    case monitoring

    var name: String {
        switch self {
        case .filtering:
            if #available(macOS 27.3, *) { return "键盘拦截权限" }
            if #available(macOS 27, *) { return "设备控制和数据访问" }
            return "辅助功能"
        case .monitoring:
            return "输入监控"
        }
    }

    var purpose: String {
        switch self {
        case .filtering: "临时拦截键盘输入。"
        case .monitoring: "接收键盘和鼠标事件。"
        }
    }

    func request() {
        switch self {
        case .filtering:
            if AXIsProcessTrusted() {
                _ = CGRequestPostEventAccess()
            } else {
                // SDK value of kAXTrustedCheckOptionPrompt, imported as a mutable C global.
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
        case .monitoring:
            _ = CGRequestListenEventAccess()
        }
    }
}

struct EventPermissionChecks {
    let postEvents: Bool
    let accessibility: Bool
    let listenEvents: Bool

    static func current() -> Self {
        let postEvents = CGPreflightPostEventAccess()
        return Self(
            postEvents: postEvents,
            accessibility: !postEvents && AXIsProcessTrusted(),
            listenEvents: CGPreflightListenEventAccess()
        )
    }

    var requiredBeforeTap: Set<EventAuthorization> {
        postEvents || accessibility ? [] : [.filtering]
    }

    var missingAfterTapFailure: Set<EventAuthorization> {
        let control = requiredBeforeTap
        if !control.isEmpty { return control }
        var missing: Set<EventAuthorization> = []
        if !listenEvents { missing.insert(.monitoring) }
        return missing
    }
}

enum EventTapError: LocalizedError {
    case permissions(Set<EventAuthorization>)
    case notEnabled
    case cannotVerify

    var errorDescription: String? {
        switch self {
        case .permissions: "请在控制窗口完成所需的输入授权。"
        case .notEnabled: "输入监听已停用。"
        case .cannotVerify: "无法核对当前会话的输入监听。"
        }
    }
}

@MainActor
final class SessionEventTap: ModeInput {
    private static let mediaEvent = UInt32(NSEvent.EventType.systemDefined.rawValue)
    private static let requiredEvents: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved]
    private static let requiredMask = requiredEvents.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
    private static let requestedMask = requiredMask | (CGEventMask(1) << mediaEvent)

    private let onSignal: @MainActor (InputSignal) -> Void
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var identifier: UInt32?
    private var filtering = false
    private var detecting = false
    private var detector = ShakeDetector()
    private var acceptedMediaEvents = false

    var isEnabled: Bool {
        port.map { CGEvent.tapIsEnabled(tap: $0) } == true
    }

    init(onSignal: @escaping @MainActor (InputSignal) -> Void) throws {
        self.onSignal = onSignal
        let required = EventPermissionChecks.current().requiredBeforeTap
        guard required.isEmpty else { throw EventTapError.permissions(required) }
        let prior = Set(try Self.ownTaps().map(\.eventTapID))
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: Self.requestedMask, callback: Self.callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { throw Self.authorizationError() }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            throw EventTapError.cannotVerify
        }
        self.port = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        do {
            let candidates = try Self.ownTaps().filter { !prior.contains($0.eventTapID) }
            guard candidates.count == 1, let entry = candidates.first else { throw EventTapError.cannotVerify }
            identifier = entry.eventTapID
            try verify(entry)
        } catch {
            stop()
            throw error
        }
    }

    static func verifyPermission() throws {
        let probe = try Self { _ in }
        probe.stop()
    }

    func beginFiltering() throws {
        guard let identifier, let entry = try Self.ownTaps().first(where: { $0.eventTapID == identifier }) else {
            throw EventTapError.notEnabled
        }
        try verify(entry)
        filtering = true
    }

    func waitForShake() {
        detector = ShakeDetector()
        detecting = true
    }

    func stop() {
        filtering = false
        detecting = false
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
            CFMachPortInvalidate(port)
        }
        port = nil
        source = nil
        identifier = nil
    }

    private func verify(_ entry: CGEventTapInformation) throws {
        guard entry.enabled, isEnabled else { throw EventTapError.notEnabled }
        guard entry.options == .defaultTap, entry.eventsOfInterest & Self.requiredMask == Self.requiredMask else {
            throw Self.authorizationError()
        }
        acceptedMediaEvents = entry.eventsOfInterest & (1 << Self.mediaEvent) != 0
    }

    private static func authorizationError() -> EventTapError {
        let missing = EventPermissionChecks.current().missingAfterTapFailure
        return missing.isEmpty ? .cannotVerify : .permissions(missing)
    }

    private static func ownTaps() throws -> [CGEventTapInformation] {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count < 4_096 else {
            throw EventTapError.cannotVerify
        }
        guard count > 0 else { return [] }
        var entries = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &entries, &count) == .success else { throw EventTapError.cannotVerify }
        return entries.prefix(Int(count)).filter { $0.tappingProcess == getpid() }
    }

    // The event source is registered only on the main run loop.
    private nonisolated static var callback: CGEventTapCallBack {
        { _, type, event, pointer in
            guard let pointer else { return Unmanaged.passUnretained(event) }
            nonisolated(unsafe) let event = event
            let tap = Unmanaged<SessionEventTap>.fromOpaque(pointer).takeUnretainedValue()
            let discard = MainActor.assumeIsolated {
                tap.discard(type, event: event)
            }
            return discard ? nil : Unmanaged.passUnretained(event)
        }
    }

    private func discard(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            signal(.disabled)
            return false
        }
        guard filtering else { return false }
        switch type {
        case .mouseMoved:
            if detecting, detector.moved(to: Double(event.location.x), at: Double(event.timestamp) / 1_000_000_000) {
                signal(.shake)
            }
            return false
        case .keyDown, .keyUp, .flagsChanged:
            return true
        default:
            // NX_SUBTYPE_AUX_CONTROL_BUTTONS, used by the system-defined media-key events.
            return acceptedMediaEvents && type.rawValue == Self.mediaEvent && NSEvent(cgEvent: event)?.subtype.rawValue == 8
        }
    }

    private func signal(_ signal: InputSignal) {
        filtering = false
        detecting = false
        let onSignal = onSignal
        Task { @MainActor in onSignal(signal) }
    }
}
