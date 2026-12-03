import Foundation
import IOKit.pwr_mgt

@MainActor
final class IdleDisplayAssertion: DisplayAssertion {
    private var identifier: IOPMAssertionID

    init() throws {
        var identifier = IOPMAssertionID(kIOPMNullAssertionID)
        let status = IOPMAssertionCreateWithName(
            "PreventUserIdleDisplaySleep" as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "MacScreenOff 等待鼠标晃动" as CFString,
            &identifier
        )
        guard status == kIOReturnSuccess else {
            throw BrightnessError.operationFailed("无法暂缓系统空闲熄屏。")
        }
        self.identifier = identifier
    }

    func release() {
        guard identifier != kIOPMNullAssertionID else { return }
        IOPMAssertionRelease(identifier)
        identifier = IOPMAssertionID(kIOPMNullAssertionID)
    }
}
