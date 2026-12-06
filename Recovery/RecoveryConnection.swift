import Darwin
import Foundation

enum RecoveryRequest: Codable {
    case prepare(BrightnessSnapshot)
    case protect(Backlight)
    case complete
    case takeOver(Set<Backlight>)
}

enum RecoveryReply: Codable, Equatable {
    case acknowledged
    case rejected(String)
}

enum RecoveryError: LocalizedError {
    case missingHelper
    case disconnected
    case timedOut
    case badMessage
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .missingHelper: "恢复助手不可用。"
        case .disconnected: "恢复助手连接已中断。"
        case .timedOut: "恢复助手未及时响应。"
        case .badMessage: "恢复助手收到了无效的交接消息。"
        case let .rejected(reason): reason
        }
    }
}

final class RecoveryConnection {
    private let input: FileHandle
    private let output: FileHandle
    private var buffer = Data()
    private let maxMessageSize = 4_096

    init(input: FileHandle, output: FileHandle) {
        self.input = input
        self.output = output
    }

    func send<Message: Encodable>(_ message: Message) throws {
        var data = try JSONEncoder().encode(message)
        guard data.count < maxMessageSize else { throw RecoveryError.badMessage }
        data.append(10)
        guard fcntl(output.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw RecoveryError.disconnected
        }
        do {
            try output.write(contentsOf: data)
        } catch {
            throw RecoveryError.disconnected
        }
    }

    func receive<Message: Decodable>(_ type: Message.Type, timeout: Int32 = -1) throws -> Message? {
        let deadline = timeout >= 0 ? ProcessInfo.processInfo.systemUptime + Double(timeout) / 1_000 : nil
        while true {
            if let end = buffer.firstIndex(of: 10) {
                guard buffer.distance(from: buffer.startIndex, to: end) < maxMessageSize else {
                    throw RecoveryError.badMessage
                }
                let message = try JSONDecoder().decode(type, from: buffer.prefix(upTo: end))
                buffer.removeSubrange(...end)
                return message
            }
            guard buffer.count < maxMessageSize else { throw RecoveryError.badMessage }
            var descriptor = pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let remaining = deadline.map { max(0, Int32(ceil(($0 - ProcessInfo.processInfo.systemUptime) * 1_000))) } ?? -1
            let ready = poll(&descriptor, 1, remaining)
            if ready < 0, errno == EINTR { continue }
            if ready == 0 { throw RecoveryError.timedOut }
            guard ready > 0 else { throw RecoveryError.disconnected }

            var bytes = [UInt8](repeating: 0, count: 512)
            let count = bytes.withUnsafeMutableBytes { read(input.fileDescriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw RecoveryError.disconnected }
            if count == 0 {
                guard buffer.isEmpty else { throw RecoveryError.badMessage }
                return nil
            }
            buffer.append(contentsOf: bytes.prefix(count))
        }
    }

    func close() {
        try? output.close()
        try? input.close()
    }
}
