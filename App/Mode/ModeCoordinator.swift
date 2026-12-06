import Combine
import Foundation

enum InputSignal: Equatable, Sendable {
    case shake
    case disabled
}

@MainActor
protocol ModeInput: AnyObject {
    var isEnabled: Bool { get }
    func beginFiltering() throws
    func waitForShake()
    func stop()
}

@MainActor
protocol DisplayAssertion: AnyObject {
    func release()
}

enum ModeDeviceStatus: Sendable {
    case ready
    case recoveryUnavailable
    case keyboardBacklightUnavailable
}

protocol ModeDevices: Sendable {
    func prepare() async throws
    func darken(_ backlight: Backlight) async throws
    func restore(deferred: Bool) async -> String?
    func waitingStatus() async -> ModeDeviceStatus
}

@MainActor
final class ModeCoordinator: ObservableObject {
    enum Phase: Equatable {
        case idle
        case preparing
        case waiting
        case restoring
    }

    enum ExitReason: Equatable {
        case shake
        case sessionInterrupted
        case inputUnavailable
        case recoveryUnavailable
        case keyboardBacklightUnavailable
        case quit

        var message: String? {
            switch self {
            case .inputUnavailable: "输入监听已停止，熄屏模式已退出。"
            case .recoveryUnavailable: "恢复助手已停止，熄屏模式已退出。"
            case .keyboardBacklightUnavailable: "键盘背光临时控制已失效，熄屏模式已退出。"
            case .shake, .sessionInterrupted, .quit: nil
            }
        }
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var message: String?
    var onIdle: (() -> Void)?

    private let devices: any ModeDevices
    private let makeInput: (@escaping @MainActor (InputSignal) -> Void) throws -> any ModeInput
    private let claimPower: () throws -> any DisplayAssertion
    private let sessionIsAvailable: () -> Bool
    private let monitorInterval: Duration
    private var run: UUID?
    private var exitReason: ExitReason?
    private var input: (any ModeInput)?
    private var power: (any DisplayAssertion)?
    private var monitor: Task<Void, Never>?

    init(
        devices: any ModeDevices,
        makeInput: @escaping (@escaping @MainActor (InputSignal) -> Void) throws -> any ModeInput,
        claimPower: @escaping () throws -> any DisplayAssertion,
        sessionIsAvailable: @escaping () -> Bool,
        monitorInterval: Duration = .seconds(1)
    ) {
        self.devices = devices
        self.makeInput = makeInput
        self.claimPower = claimPower
        self.sessionIsAvailable = sessionIsAvailable
        self.monitorInterval = monitorInterval
    }

    func start() {
        guard phase == .idle else { return }
        let run = UUID()
        self.run = run
        message = nil
        phase = .preparing
        Task { await prepare(run) }
    }

    func requestExit(_ reason: ExitReason) {
        guard let run else { return }
        if exitReason == nil || reason == .sessionInterrupted { exitReason = reason }
        input?.stop()
        input = nil
        if reason == .sessionInterrupted { releasePower() }
        guard phase == .waiting else { return }
        phase = .restoring
        Task { await restore(run, error: nil) }
    }

    private func prepare(_ run: UUID) async {
        do {
            try verifyReadyToProceed()
            let listening = try makeInput { [weak self] signal in
                guard let self, self.run == run else { return }
                self.requestExit(signal == .shake ? .shake : .inputUnavailable)
            }
            input = listening
            try await devices.prepare()
            try verifyReadyToProceed()
            power = try claimPower()
            try listening.beginFiltering()
            try await devices.darken(.keyboard)
            try verifyReadyToProceed()
            guard listening.isEnabled else { throw EventTapError.notEnabled }
            try await devices.darken(.display)
            try verifyReadyToProceed()
            guard listening.isEnabled else { throw EventTapError.notEnabled }
            phase = .waiting
            listening.waitForShake()
            monitor = Task { [weak self] in await self?.monitorWaiting(run) }
        } catch {
            phase = .restoring
            await restore(run, error: error is CancellationError ? nil : error.localizedDescription)
        }
    }

    private func verifyReadyToProceed() throws {
        guard exitReason == nil else { throw CancellationError() }
        guard sessionIsAvailable() else {
            exitReason = .sessionInterrupted
            throw BrightnessError.sessionUnavailable
        }
    }

    private func monitorWaiting(_ run: UUID) async {
        while !Task.isCancelled, self.run == run, phase == .waiting {
            do {
                try await Task.sleep(for: monitorInterval)
            } catch {
                return
            }
            guard !Task.isCancelled, self.run == run, phase == .waiting else { return }
            guard sessionIsAvailable() else {
                requestExit(.sessionInterrupted)
                return
            }
            guard input?.isEnabled == true else {
                requestExit(.inputUnavailable)
                return
            }
            let status = await devices.waitingStatus()
            guard !Task.isCancelled, self.run == run, phase == .waiting else { return }
            switch status {
            case .ready:
                continue
            case .recoveryUnavailable:
                requestExit(.recoveryUnavailable)
                return
            case .keyboardBacklightUnavailable:
                requestExit(.keyboardBacklightUnavailable)
                return
            }
        }
    }

    private func restore(_ run: UUID, error: String?) async {
        guard self.run == run else { return }
        monitor?.cancel()
        monitor = nil
        input?.stop()
        input = nil
        let deferred = exitReason == .sessionInterrupted || !sessionIsAvailable()
        if deferred { releasePower() }
        let restorationMessage = await devices.restore(deferred: deferred)
        releasePower()
        message = restorationMessage ?? error ?? exitReason?.message
        self.run = nil
        exitReason = nil
        phase = .idle
        onIdle?()
    }

    private func releasePower() {
        power?.release()
        power = nil
    }
}
