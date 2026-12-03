import Combine

extension ModeCoordinator.Phase {
    var entryTitle: String {
        switch self {
        case .idle: "进入熄屏模式"
        case .preparing: "正在准备熄屏…"
        case .waiting: "等待晃动鼠标"
        case .restoring: "正在恢复…"
        }
    }
}

enum EntryAvailability: Equatable, Sendable {
    case checking
    case ready
    case needsPermissions(Set<EventAuthorization>)
    case unavailable(String)

    var missingPermissions: Set<EventAuthorization> {
        if case let .needsPermissions(permissions) = self { return permissions }
        return []
    }
}

@MainActor
final class EntryState: ObservableObject {
    @Published var availability = EntryAvailability.checking {
        didSet {
            if availability != oldValue {
                requestedPermissions.formIntersection(availability.missingPermissions)
            }
        }
    }
    @Published var intentPending = false
    @Published private(set) var requestedPermissions: Set<EventAuthorization> = []

    func canEnter(in phase: ModeCoordinator.Phase) -> Bool {
        phase == .idle && availability == .ready && !intentPending
    }

    func recordAuthorizationRequest(_ authorization: EventAuthorization, in phase: ModeCoordinator.Phase) -> Bool {
        guard phase == .idle, availability.missingPermissions.contains(authorization), !intentPending else { return false }
        requestedPermissions.insert(authorization)
        return true
    }
}
