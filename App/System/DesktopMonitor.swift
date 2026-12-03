import AppKit

@MainActor
final class DesktopMonitor {
    private let onInterrupted: @MainActor () -> Void
    private let onResumed: @MainActor () -> Void
    private var tokens: [(NotificationCenter, any NSObjectProtocol)] = []
    private var sessionInactive = false
    private var sleeping = false
    private var displayAsleep = false
    private var locked = false

    var isAvailable: Bool {
        !sessionInactive && !sleeping && !displayAsleep && !locked && DesktopSession.current() != nil
    }

    init(interrupted: @escaping @MainActor () -> Void, resumed: @escaping @MainActor () -> Void) {
        onInterrupted = interrupted
        onResumed = resumed
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionInactive = true }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionInactive = false }
        observe(workspace, NSWorkspace.willSleepNotification) { $0.sleeping = true }
        observe(workspace, NSWorkspace.didWakeNotification) { $0.sleeping = false }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.displayAsleep = true }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { $0.displayAsleep = false }

        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.locked = true }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.locked = false }
    }

    func stop() {
        for (center, token) in tokens { center.removeObserver(token) }
        tokens.removeAll()
    }

    private func observe(
        _ center: NotificationCenter, _ name: Notification.Name, change: @escaping @MainActor (DesktopMonitor) -> Void
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                change(self)
                if self.isAvailable {
                    self.onResumed()
                } else {
                    self.onInterrupted()
                }
            }
        }
        tokens.append((center, token))
    }
}
