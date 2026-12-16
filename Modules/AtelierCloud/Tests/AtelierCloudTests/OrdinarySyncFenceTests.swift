import CloudKit
import Foundation
import Testing
@testable import AtelierCloud

/// Ordinary update-only sync must only ever use an exact proven (generation, version) pair of an adopted membership,
/// and an operation whose membership was ended (or re-adopted) must neither dispatch after its check nor acknowledge.
private let key = "learner"
private let emptyLearner = Data(#"{"schema":4,"plans":[],"settings":{},"bookmarks":[]}"#.utf8)

private struct Peer {
    let client: AtelierCloudClient
    let lifecycle: LearnerRecordLifecycle
    let scope: CloudScope

    static func make(_ server: MemoryCloudServer, _ clock: TestClock) async throws -> Peer {
        let client = AtelierCloudClient(store: server)
        let scope = try #require(try await client.refreshAccount(storeID: "atelier-device-icloud-v1").scope)
        return Peer(client: client, lifecycle: LearnerRecordLifecycle(store: server, scopeVerifier: client,
                                                                      clock: { [clock] in clock.now }), scope: scope)
    }

    func observe() async throws -> LearnerRecordObservation { try await lifecycle.observe(key: key, scope: scope) }

    func enroll() async throws -> (ActiveLearnerRecord, LearnerSyncMembership) {
        if case .absent = try await observe() { _ = await lifecycle.prepare(key: key, scope: scope) }
        guard case .blank(let blank) = try await observe() else { throw CloudFailure.malformedRecord }
        let consent = try await lifecycle.grantConsent(to: .blank(blank), scope: scope)
        guard case .activated(let record, let membership) = await lifecycle.activate(
            blank, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: scope) else {
            throw CloudFailure.malformedRecord
        }
        await client.adopt(membership)
        return (record, membership)
    }

    func join() async throws -> (ActiveLearnerRecord, LearnerSyncMembership) {
        let consent = try await lifecycle.grantConsent(to: try await observe(), scope: scope)
        guard case .joined(let record, let membership) = try await lifecycle.join(consent: consent, scope: scope) else {
            throw CloudFailure.malformedRecord
        }
        await client.adopt(membership)
        return (record, membership)
    }

    func save(_ text: String, on revision: CloudRevision) async throws -> CloudSaveResult {
        try await client.save(payload: Data(text.utf8), schemaVersion: 4, key: key, scope: scope, revision: revision)
    }
}

private func fails(_ body: () async throws -> Void) async -> Bool {
    do { try await body(); return false } catch { return true }
}

// MARK: - Gap 1: the (generation, version) pair

/// An incomplete removal leaves the old generation under a new version: neither current nor removed.
private func unprovenPair(_ server: MemoryCloudServer, _ a: Peer) async throws -> ActiveLearnerRecord {
    let (g1, _) = try await a.enroll()
    await server.breakNextUpdate(.ignoreRemovals)
    _ = await a.lifecycle.clear(.active(g1), scope: a.scope)
    return g1
}

@Test func aPeerWithTheOriginalMembershipCannotSyncAnUnprovenPair() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock), d = try await Peer.make(server, clock)
    let (g1, _) = try await a.enroll()
    _ = try await d.join()
    await server.breakNextUpdate(.ignoreRemovals)
    _ = await a.lifecycle.clear(.active(g1), scope: a.scope)
    let writes = await server.dispatchedWrites
    // Not a merge base by load...
    #expect(await fails { _ = try await d.client.load(key: key, scope: d.scope) }, "load must refuse the unproven pair")
    // ...nor by conflict: D's stale save on the original revision must not receive it as the server record.
    let stale = (try? await d.save("d-offline", on: g1.versionedRecord.revision)) ?? .conflict(server: nil)
    #expect(stale == .conflict(server: nil), "conflict must not offer the unproven pair: \(stale)")
    #expect(await server.dispatchedWrites <= writes + 1)
}

@Test func aFreshDeviceCannotJoinAnUnprovenPair() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock), e = try await Peer.make(server, clock)
    _ = try await unprovenPair(server, a)
    let seen = try await e.observe()
    guard case .unrecognized = seen else {
        Issue.record("the unproven pair must not look like an active generation: \(seen)"); return
    }
}

@Test func aSavedReplyWhoseVersionChangedIsNeverAcknowledged() async throws {
    for fault in [MemoryCloudServer.Fault.replaceVersionOnNormalSave, .dropVersionOnNormalSave] {
        let server = MemoryCloudServer(), clock = TestClock()
        let a = try await Peer.make(server, clock)
        let (g1, _) = try await a.enroll()
        await server.failNextWrite(fault)
        #expect(await fails { _ = try await a.save("p", on: g1.versionedRecord.revision) }, "\(fault) acknowledged")
    }
}

@Test func anyStoreReplyOrConflictWithAnotherPairIsRefused() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock)
    let (g1, _) = try await a.enroll()
    let otherVersion = LearnerRecordLifecycle.freshIdentifier()
    for pair in [(g1.generation, otherVersion), (g1.generation, nil), (nil, nil)] as [(String?, String?)] {
        let base = try #require(try await a.client.load(key: key, scope: a.scope))
        await server.failNextWrite(.scriptedNormalReply(generation: pair.0, version: pair.1))
        await #expect(throws: CloudFailure.malformedRecord, "reply \(pair)") { _ = try await a.save("p", on: base.revision) }
        let fresh = try #require(try await a.client.load(key: key, scope: a.scope))
        _ = try await a.save("q", on: fresh.revision)
        await server.failNextWrite(.scriptedNormalConflict(generation: pair.0, version: pair.1))
        #expect(try await a.save("stale", on: fresh.revision) == .conflict(server: nil), "conflict \(pair)")
    }
    // The same exact pair in a conflict is still the ordinary merge base.
    let current = try #require(try await a.client.load(key: key, scope: a.scope))
    _ = try await a.save("r", on: current.revision)
    guard case .conflict(let server?) = try await a.save("stale-same", on: current.revision) else { Issue.record(); return }
    #expect(server.generation == g1.generation && server.recordVersion == g1.version)
}

@Test func theAdoptedGenerationUnderAnotherVersionIsNeverAdmitted() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock)
    let (g1, membership) = try await a.enroll()
    let otherVersion = LearnerRecordLifecycle.freshIdentifier()
    // From any store, not only the CloudKit codec: a load with the right generation but another version is refused...
    await server.failNextWrite(.scriptedNormalLoad(generation: g1.generation, version: otherVersion))
    await #expect(throws: CloudFailure.revisionMismatch) { _ = try await a.client.load(key: key, scope: a.scope) }
    // ...and so is a save based on such a revision, before dispatch.
    let forged = CloudRevision(scopeID: a.scope.id, key: key, systemFields: g1.revision.systemFields,
                               generation: g1.generation, version: otherVersion)
    let writes = await server.dispatchedWrites
    await #expect(throws: CloudFailure.revisionMismatch) { _ = try await a.save("p", on: forged) }
    #expect(await server.dispatchedWrites == writes)
    #expect(!membership.covers(VersionedRecord(payload: Data(), schemaVersion: 4, revision: forged)))
    #expect(membership.covers(g1.versionedRecord))
}

@Test func aLoadWhoseMembershipEndsWhileItRunsReturnsNothing() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock), d = try await Peer.make(server, clock)
    _ = try await a.enroll()
    let (_, membership) = try await d.join()
    await server.suspendNextNormalLoad()
    let pending = Task { try await d.client.load(key: key, scope: d.scope) }
    await server.waitUntilSuspended()
    await d.client.endMembership(scopeID: d.scope.id, key: key)
    await d.client.adopt(membership)
    await server.resumeSuspended()
    await #expect(throws: CloudFailure.revisionMismatch) { _ = try await pending.value }
}

@Test func anUnversionedRecordIsNotAuthorizedForAnActiveLifecycleScope() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock)
    let (g1, _) = try await a.enroll()
    await server.deleteExternally(key: key, scope: a.scope)
    await server.seedLegacy(payload: Data("legacy".utf8), key: key, scope: a.scope)
    #expect(await fails { _ = try await a.client.load(key: key, scope: a.scope) }, "legacy record loaded into a lifecycle scope")
    _ = g1
    // Unrelated callers: with no membership adopted, the legacy path is unchanged.
    let legacy = try await Peer.make(server, clock)
    let loaded = try #require(try await legacy.client.load(key: key, scope: legacy.scope))
    guard case .saved = try await legacy.save("legacy-2", on: loaded.revision) else { Issue.record("legacy save"); return }
}

// MARK: - Gap 2: ending or re-adopting a membership during an operation

@Test func endingTheMembershipDuringTheAccountCheckStopsDispatch() async throws {
    for rejoin in [false, true] {
        let server = MemoryCloudServer(), clock = TestClock()
        let a = try await Peer.make(server, clock), d = try await Peer.make(server, clock)
        let (g1, _) = try await a.enroll()
        let (_, membership) = try await d.join()
        let writes = await server.dispatchedWrites
        await server.suspendNextAccountCheck()
        let pending = Task { try await d.save("withdrawn", on: g1.versionedRecord.revision) }
        await server.waitUntilSuspended()
        await d.client.endMembership(scopeID: d.scope.id, key: key)
        if rejoin { await d.client.adopt(membership) }   // same generation, but a later consent
        await server.resumeSuspended()
        #expect(await fails { _ = try await pending.value }, "rejoin=\(rejoin): the withdrawn save went through")
        #expect(await server.dispatchedWrites == writes, "rejoin=\(rejoin): dispatched after the membership ended")
    }
}

@Test func aLoadAdmittedUnderAnEndedMembershipReturnsNothing() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock), d = try await Peer.make(server, clock)
    _ = try await a.enroll()
    let (_, membership) = try await d.join()
    await server.suspendNextAccountCheck()
    let pending = Task { try await d.client.load(key: key, scope: d.scope) }
    await server.waitUntilSuspended()
    await d.client.endMembership(scopeID: d.scope.id, key: key)
    await d.client.adopt(membership)
    await server.resumeSuspended()
    await #expect(throws: CloudFailure.revisionMismatch) { _ = try await pending.value }
    #expect(try await d.client.load(key: key, scope: d.scope) != nil, "a new load under the later membership works")
}

@Test func anInFlightSaveNeverAcknowledgesIntoALaterConsent() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock), d = try await Peer.make(server, clock)
    let (g1, _) = try await a.enroll()
    let (_, membership) = try await d.join()
    await server.suspendNextNormalSaveAfterCommit()
    let pending = Task { try await d.save("in-flight", on: g1.versionedRecord.revision) }
    await server.waitUntilSuspended()
    await d.client.endMembership(scopeID: d.scope.id, key: key)
    await d.client.adopt(membership)
    await server.resumeSuspended()
    #expect(await fails { _ = try await pending.value }, "acknowledged into the later consent")
}

@Test func invalidationRefreshAndRejoinStillBehave() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock), d = try await Peer.make(server, clock)
    let (g1, _) = try await a.enroll()
    let (_, membership) = try await d.join()
    // Account invalidation during the check: refused as before.
    await server.suspendNextAccountCheck()
    let invalidated = Task { try await d.save("x", on: g1.versionedRecord.revision) }
    await server.waitUntilSuspended()
    await d.client.invalidateAccount()
    await server.resumeSuspended()
    await #expect(throws: CloudFailure.accountChanged) { _ = try await invalidated.value }
    // A normal refresh of the same account keeps the membership usable.
    _ = try await d.client.refreshAccount(storeID: "atelier-device-icloud-v1")
    guard case .saved(let saved) = try await d.save("after-refresh", on: g1.versionedRecord.revision) else {
        Issue.record("save after refresh"); return
    }
    // Ending and then rejoining before a new operation: the new operation works.
    await d.client.endMembership(scopeID: d.scope.id, key: key)
    #expect(await fails { _ = try await d.client.load(key: key, scope: d.scope) })
    await d.client.adopt(membership)
    guard case .saved = try await d.save("after-rejoin", on: saved.revision) else { Issue.record("save after rejoin"); return }
    // A different account never matches the membership.
    await server.set(account: .available(accountID: "icloud-b"))
    let other = try #require(try await d.client.refreshAccount(storeID: "atelier-device-icloud-v1").scope)
    #expect(other != d.scope)
    await #expect(throws: (any Error).self) { _ = try await d.client.load(key: key, scope: d.scope) }
}
