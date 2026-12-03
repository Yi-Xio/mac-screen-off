import AppKit
import Combine
import OSLog
import SwiftUI

@MainActor
final class ApplicationController: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation, NSWindowDelegate {
    private let entry = EntryState()
    private let control = BrightnessControl()
    private let logger = Logger(subsystem: "io.github.yixio.MacScreenOff", category: "Entry")
    private var statusItem: NSStatusItem?
    private var menuStateChanges: AnyCancellable?
    private var controlWindow: NSWindow?
    private var menuTracking = false
    private var controlWindowRequested = false
    private var quitPending = false
    private var availabilityCheck: Task<Void, Never>?

    private lazy var desktop: DesktopMonitor = DesktopMonitor(interrupted: { [weak self] in
        self?.mode.requestExit(.sessionInterrupted)
        self?.refreshAvailability()
    }, resumed: { [weak self] in
        self?.refreshAvailability()
    })

    private lazy var mode: ModeCoordinator = ModeCoordinator(
        devices: BacklightTransaction(control: control),
        makeInput: { try SessionEventTap(onSignal: $0) },
        claimPower: { try IdleDisplayAssertion() },
        sessionIsAvailable: { [weak self] in self?.desktop.isAvailable == true }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = desktop
        mode.onIdle = { [weak self] in self?.didFinishMode() }
        makeMenu()
        showPanel()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if let window = controlWindow, window.isVisible, window.isOnActiveSpace {
            window.makeKey()
        }
        refreshAvailability()
    }

    func applicationShouldHandleReopen(_ application: NSApplication, hasVisibleWindows: Bool) -> Bool {
        presentControlWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard mode.phase != .idle else { return .terminateNow }
        quitPending = true
        mode.requestExit(.quit)
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        availabilityCheck?.cancel()
        desktop.stop()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
    }

    private func makeMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = NSImage(systemSymbolName: "display", accessibilityDescription: "Mac 熄屏工具")
        icon?.isTemplate = true
        item.button?.image = icon
        item.button?.toolTip = "Mac 熄屏工具"
        item.button?.setAccessibilityLabel("Mac 熄屏工具")

        let menu = NSMenu(title: "Mac 熄屏工具")
        menu.delegate = self
        menu.addItem(menuItem(ModeCoordinator.Phase.idle.entryTitle, action: #selector(enterFromMenu)))
        menu.addItem(menuItem("打开控制面板…", action: #selector(showPanel)))
        menu.addItem(.separator())
        menu.addItem(menuItem("退出", action: #selector(quit)))
        item.menu = menu
        statusItem = item

        menuStateChanges = Publishers.CombineLatest3(
            mode.$phase.removeDuplicates(),
            entry.$availability.removeDuplicates(),
            entry.$intentPending.removeDuplicates()
        ).sink { [weak self] _, _, _ in
            // Read the published state after it is stored, also during menu tracking.
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated { self?.updateMenuEntry() }
            }
        }
    }

    private func updateMenuEntry() {
        guard let menu = statusItem?.menu,
              let item = menu.items.first(where: { $0.action == #selector(enterFromMenu) })
        else { return }
        let title = mode.phase.entryTitle
        if item.title != title { item.title = title }
        menu.update()
    }

    private func menuItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(enterFromMenu) { return entry.canEnter(in: mode.phase) && !quitPending }
        return true
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuTracking = true
        refreshAvailability()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuTracking = false
        openControlWindowAfterMenu()
        enterAfterPresentationEnds()
    }

    @objc private func enterFromMenu() {
        requestEntry()
    }

    @objc private func showPanel() {
        controlWindowRequested = true
        openControlWindowAfterMenu()
    }

    private func openControlWindowAfterMenu() {
        guard controlWindowRequested, !menuTracking else { return }
        controlWindowRequested = false
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.quitPending else { return }
            self.presentControlWindow()
            guard !NSApp.isActive else { return }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { [weak self] _, error in
                guard let error else { return }
                Task { @MainActor [weak self] in
                    self?.logger.error("Launch Services 未能激活控制窗口（\(error.localizedDescription, privacy: .public)）。")
                    NSApp.activate()
                }
            }
        }
    }

    private func presentControlWindow() {
        refreshAvailability()
        let window = controlWindow ?? makeControlWindow()
        if window.isVisible, !window.isOnActiveSpace { window.orderOut(nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    private func makeControlWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Mac 熄屏工具"
        window.collectionBehavior = [.managed, .moveToActiveSpace]
        window.isReleasedWhenClosed = false
        window.delegate = self
        let host = NSHostingController(rootView: ControlPanel(
            entry: entry,
            mode: mode,
            enter: { [weak self] in self?.requestEntry() },
            quit: { [weak self] in self?.quit() },
            requestAuthorization: { [weak self] in self?.requestAuthorization($0) },
            resize: { [weak self] size in
                DispatchQueue.main.async { self?.resizeControlWindow(to: size) }
            }
        ))
        host.sizingOptions = []
        window.contentViewController = host
        let proposedSize = CGSize(width: ControlPanel.contentWidth, height: .greatestFiniteMagnitude)
        window.setContentSize(host.sizeThatFits(in: proposedSize))
        window.center()
        controlWindow = window
        return window
    }

    private func resizeControlWindow(to size: CGSize) {
        guard let window = controlWindow, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return }
        let fittedSize = CGSize(width: ceil(size.width), height: ceil(size.height))
        let contentSize = window.contentRect(forFrameRect: window.frame).size
        guard contentSize != fittedSize else { return }
        window.setContentSize(fittedSize)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshAvailability()
    }

    private func requestEntry() {
        guard entry.canEnter(in: mode.phase), !quitPending else { return }
        entry.intentPending = true
        if !menuTracking { enterAfterPresentationEnds() }
    }

    private func enterAfterPresentationEnds() {
        guard entry.intentPending else { return }
        controlWindow?.orderOut(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.entry.intentPending, !self.menuTracking else { return }
            self.entry.intentPending = false
            if self.entry.canEnter(in: self.mode.phase), !self.quitPending { self.mode.start() }
        }
    }

    private func refreshAvailability() {
        guard mode.phase == .idle, !entry.intentPending, !quitPending else { return }
        availabilityCheck?.cancel()
        guard desktop.isAvailable else {
            entry.availability = .unavailable("请在本机已解锁的桌面会话使用。")
            return
        }
        do {
            try SessionEventTap.verifyPermission()
        } catch let EventTapError.permissions(permissions) {
            let status = EntryAvailability.needsPermissions(permissions)
            if entry.availability != status { logger.notice("输入监听尚未获得所需授权。") }
            entry.availability = status
            return
        } catch {
            entry.availability = .unavailable(error.localizedDescription)
            return
        }

        if entry.availability != .ready { entry.availability = .checking }
        let control = control
        availabilityCheck = Task { [weak self] in
            let result = await Task.detached {
                do {
                    let snapshot = try control.snapshot()
                    guard snapshot.display.level > 0 else { return EntryAvailability.unavailable("请先调亮内屏。") }
                    guard Bundle.main.url(forAuxiliaryExecutable: "MacScreenOffRecovery") != nil else {
                        return EntryAvailability.unavailable("恢复助手不可用。")
                    }
                    return EntryAvailability.ready
                } catch {
                    return EntryAvailability.unavailable(error.localizedDescription)
                }
            }.value
            guard let self, !Task.isCancelled, self.mode.phase == .idle else { return }
            self.entry.availability = result
        }
    }

    private func requestAuthorization(_ authorization: EventAuthorization) {
        guard !quitPending, entry.recordAuthorizationRequest(authorization, in: mode.phase) else { return }
        logger.notice("从控制面板发起系统授权请求。")
        authorization.request()
        refreshAvailability()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func didFinishMode() {
        if quitPending {
            NSApp.reply(toApplicationShouldTerminate: true)
        } else {
            refreshAvailability()
        }
    }
}
