import Darwin
import Foundation

let owner = getppid()
guard owner > 1 else { exit(EXIT_FAILURE) }
let connection = RecoveryConnection(input: .standardInput, output: .standardOutput)
do {
    let lock = try RecoveryLock()
    defer { withExtendedLifetime(lock) {} }
    try RecoveryServer(control: BrightnessControl(), owner: owner, connection: connection).run()
} catch {
    try? connection.send(RecoveryReply.rejected(error.localizedDescription))
    exit(EXIT_FAILURE)
}
