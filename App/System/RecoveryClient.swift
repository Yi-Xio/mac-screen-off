import Foundation

final class RecoveryClient {
    private let process: Process
    private let connection: RecoveryConnection

    var isRunning: Bool { process.isRunning }

    init(snapshot: BrightnessSnapshot, executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "MacScreenOffRecovery")) throws {
        guard let executable else { throw RecoveryError.missingHelper }
        let toHelper = Pipe()
        let fromHelper = Pipe()
        let process = Process()
        process.executableURL = executable
        process.standardInput = toHelper
        process.standardOutput = fromHelper
        self.process = process
        connection = RecoveryConnection(input: fromHelper.fileHandleForReading, output: toHelper.fileHandleForWriting)
        do {
            try process.run()
            try exchange(.prepare(snapshot))
        } catch {
            connection.close()
            throw error
        }
    }

    deinit { connection.close() }

    func protect(_ backlight: Backlight) throws {
        try exchange(.protect(backlight))
    }

    func complete() throws {
        defer { connection.close() }
        do {
            try exchange(.complete)
        } catch {
            // The caller has already verified restoration. Retire a helper
            // that missed completion before it can apply a stale snapshot.
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    func takeOver(_ pending: Set<Backlight>) throws {
        defer { connection.close() }
        try exchange(.takeOver(pending))
    }

    private func exchange(_ request: RecoveryRequest) throws {
        try connection.send(request)
        guard let reply = try connection.receive(RecoveryReply.self, timeout: 2_500) else {
            throw RecoveryError.disconnected
        }
        if case let .rejected(reason) = reply { throw RecoveryError.rejected(reason) }
    }
}
