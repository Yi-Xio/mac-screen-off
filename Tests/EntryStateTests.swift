import Testing

@MainActor
struct EntryStateTests {
    @Test func staysDisabledUntilPermissionIsRechecked() {
        let entry = EntryState()
        #expect(!entry.canEnter(in: .idle))
        for authorization in [EventAuthorization.filtering, .monitoring] {
            entry.availability = .needsPermissions([authorization])
            #expect(!entry.canEnter(in: .idle))
        }
        entry.availability = .ready
        #expect(entry.canEnter(in: .idle))
        #expect(!entry.intentPending)
    }

    @Test func disablesRepeatedEntryWhileScheduledOrRunning() {
        let entry = EntryState()
        entry.availability = .ready
        entry.intentPending = true
        #expect(!entry.canEnter(in: .idle))
        entry.intentPending = false
        #expect(!entry.canEnter(in: .preparing))
        #expect(!entry.canEnter(in: .waiting))
        #expect(!entry.canEnter(in: .restoring))
        #expect(entry.canEnter(in: .idle))
    }

    @Test func permissionButtonsAcknowledgeOnlyTheirOwnRequests() {
        let entry = EntryState()
        entry.availability = .needsPermissions([.filtering])
        #expect(!entry.recordAuthorizationRequest(.monitoring, in: .idle))
        #expect(entry.requestedPermissions.isEmpty)

        let needed = EntryAvailability.needsPermissions([.filtering, .monitoring])
        entry.availability = needed
        #expect(entry.recordAuthorizationRequest(.filtering, in: .idle))
        entry.availability = needed
        #expect(entry.requestedPermissions == [.filtering])
        #expect(!entry.canEnter(in: .idle))

        #expect(entry.recordAuthorizationRequest(.monitoring, in: .idle))
        entry.availability = .needsPermissions([.monitoring])
        #expect(entry.requestedPermissions == [.monitoring])
    }

    @Test func requestsMonitoringOnlyAfterTheControlGrantAndATapFailure() {
        let access = EventPermissionChecks(postEvents: false, accessibility: true, listenEvents: false)
        #expect(access.requiredBeforeTap.isEmpty)
        #expect(access.missingAfterTapFailure == [.monitoring])

        let denied = EventPermissionChecks(postEvents: false, accessibility: false, listenEvents: false)
        #expect(denied.requiredBeforeTap == [.filtering])
        #expect(denied.missingAfterTapFailure == [.filtering])
    }
}
