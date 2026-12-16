import CloudKit
import Foundation
import Testing
@testable import AtelierCloud

private actor StoreStub: PrivateCloudRecordStore {
    private var state: ICloudAccountState = .available(accountID: "icloud-a")
    private var records: [String: VersionedRecord] = [:]
    private var serial = 0
    private var suspendNextLoad = false
    private var loadStarted = false
    private var loadWaiter: CheckedContinuation<Void, Never>?
    private var loadResume: CheckedContinuation<Void, Never>?
    private var changeAccountAfterNextSave = false
    private var nextSavedReply: VersionedRecord?
    private var accountFailure: CloudFailure?
    private(set) var accountChecks = 0
    private(set) var writeCount = 0

    func accountState() throws -> ICloudAccountState {
        accountChecks += 1
        if let accountFailure { throw accountFailure }
        return state
    }
    func set(_ state: ICloudAccountState) { self.state = state }
    func failAccountCheck(with error: CloudFailure) { accountFailure = error }
    func switchICloudAfterNextSave() { changeAccountAfterNextSave = true }
    func substituteNextSavedReply(_ record: VersionedRecord) { nextSavedReply = record }
    func delete(key: String, scope: CloudScope) { records.removeValue(forKey: scope.id + key) }
    @discardableResult
    func seed(scope: CloudScope, payload: Data = Data()) -> VersionedRecord {
        let record = VersionedRecord(payload: payload, schemaVersion: 1,
                                     revision: CloudRevision(scopeID: scope.id, key: "state", systemFields: Data("seed".utf8)))
        records[scope.id + "state"] = record
        return record
    }
    func pauseNextLoad() { suspendNextLoad = true }
    func waitUntilLoadStarted() async {
        if loadStarted { return }
        await withCheckedContinuation { loadWaiter = $0 }
    }
    func resumeLoad() { loadResume?.resume(); loadResume = nil }

    func load(key: String, scope: CloudScope) async -> VersionedRecord? {
        let record = records[scope.id + key]
        if suspendNextLoad {
            suspendNextLoad = false
            await withCheckedContinuation { continuation in
                loadResume = continuation
                loadStarted = true
                loadWaiter?.resume()
                loadWaiter = nil
            }
        }
        return record
    }

    func save(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
        revision: CloudRevision
    ) -> CloudSaveResult {
        let server = records[scope.id + key]
        guard revision == server?.revision else { return .conflict(server: server) }
        serial += 1
        writeCount += 1
        let saved = VersionedRecord(
            payload: payload, schemaVersion: schemaVersion,
            revision: CloudRevision(scopeID: scope.id, key: key, systemFields: Data("\(serial)".utf8))
        )
        records[scope.id + key] = saved
        if changeAccountAfterNextSave {
            changeAccountAfterNextSave = false
            state = .available(accountID: "icloud-b")
        }
        let reply = nextSavedReply ?? saved
        nextSavedReply = nil
        return .saved(reply)
    }
}

private struct Fixture {
    let store = StoreStub()
    let client: AtelierCloudClient

    init() {
        client = AtelierCloudClient(store: store)
    }

    func scope(storeID: String = "learner") async throws -> CloudScope {
        let account = try await client.refreshAccount(storeID: storeID)
        return try #require(account.scope)
    }
}

@Test func deviceICloudAvailabilityAloneDeterminesScope() async throws {
    let f = Fixture()
    await f.store.set(.noAccount)
    let account = try await f.client.refreshAccount(storeID: "learner")
    #expect(account.iCloud == .noAccount)
    #expect(account.scope == nil)
    await f.store.set(.available(accountID: "icloud-a"))
    let verified = try await f.client.refreshAccount(storeID: "learner")
    #expect(verified.scope?.iCloudAccountID == "icloud-a")
}

@Test(arguments: [
    ICloudAccountState.noAccount, .restricted, .temporarilyUnavailable, .couldNotDetermine
])
func unavailableICloudStopsWrites(state: ICloudAccountState) async throws {
    let f = Fixture()
    let scope = try await f.scope()
    let existing = await f.store.seed(scope: scope)
    await f.store.set(state)
    await #expect(throws: CloudFailure.iCloudUnavailable(state)) {
        try await f.client.save(payload: Data(), schemaVersion: 1, key: "state", scope: scope, revision: existing.revision)
    }
    #expect(await f.store.writeCount == 0)
}

@Test func failedAccountVerificationThrowsAndRetiresTheScope() async throws {
    let f = Fixture()
    let old = try await f.scope()
    let failure = CloudFailure.recoverable(.accountCheck, retryAfter: nil)
    await f.store.failAccountCheck(with: failure)
    await #expect(throws: failure) {
        try await f.client.refreshAccount(storeID: "learner")
    }
    await #expect(throws: CloudFailure.accountChanged) {
        try await f.client.load(key: "state", scope: old)
    }
}

@Test func deviceScopesAreStableAndDisjointFromLegacyPairs() async throws {
    let f = Fixture()
    let first = try await f.scope()
    await f.store.seed(scope: first, payload: Data("first".utf8))
    let legacyScopeID = digest(["scope-v1", digest(["apple", "legacy-app-user"]), "icloud-a", "learner"])
    #expect(first.id != legacyScopeID)
    #expect(CloudRecordCodec.recordID(key: "state", scope: first).recordName != digest(["record-v1", legacyScopeID, "state"]))
    let secondStore = try await f.scope(storeID: "another-store")
    #expect(secondStore != first)
    #expect(try await f.client.load(key: "state", scope: secondStore) == nil)
    await #expect(throws: CloudFailure.accountChanged) {
        try await f.client.load(key: "state", scope: first)
    }
    let restored = try await f.scope()
    #expect(restored == first)
    await f.store.set(.available(accountID: "icloud-b"))
    await #expect(throws: CloudFailure.accountChanged) {
        try await f.client.load(key: "state", scope: first)
    }
    let changed = try await f.scope()
    #expect(changed.iCloudAccountID != first.iCloudAccountID)
}

@Test func cloudKitIdentityIsContainerScoped() {
    let a = CloudKitRecordStore.accountFingerprint(containerIdentifier: "container-a", recordName: "opaque-a")
    #expect(a == CloudKitRecordStore.accountFingerprint(containerIdentifier: "container-a", recordName: "opaque-a"))
    #expect(a != CloudKitRecordStore.accountFingerprint(containerIdentifier: "container-b", recordName: "opaque-a"))
    #expect(a != CloudKitRecordStore.accountFingerprint(containerIdentifier: "container-a", recordName: "opaque-b"))
}

@Test func updatesRequireAnExistingRecordAndExactRevision() async throws {
    let f = Fixture()
    let scope = try await f.scope()
    let base = await f.store.seed(scope: scope, payload: Data("base".utf8))
    let next = try await f.client.save(
        payload: Data("other-device".utf8), schemaVersion: 2, key: "state",
        scope: scope, revision: base.revision
    )
    guard case let .saved(server) = next else { Issue.record("Expected conditional save"); return }
    let stale = try await f.client.save(
        payload: Data("offline".utf8), schemaVersion: 1, key: "state",
        scope: scope, revision: base.revision
    )
    #expect(stale == .conflict(server: server))
    #expect(try await f.client.load(key: "state", scope: scope) == server)
    #expect(await f.store.writeCount == 1)
    await f.store.delete(key: "state", scope: scope)
    let deleted = try await f.client.save(
        payload: Data("offline".utf8), schemaVersion: 1, key: "state",
        scope: scope, revision: server.revision
    )
    #expect(deleted == .conflict(server: nil))
}

@Test func revisionCannotBeReusedForAnotherKeyOrScope() async throws {
    let f = Fixture()
    let scope = try await f.scope()
    let record = await f.store.seed(scope: scope)
    await #expect(throws: CloudFailure.revisionMismatch) {
        try await f.client.save(
            payload: Data(), schemaVersion: 1, key: "other", scope: scope, revision: record.revision
        )
    }
    let otherScope = try await f.scope(storeID: "other")
    await #expect(throws: CloudFailure.revisionMismatch) {
        try await f.client.save(
            payload: Data(), schemaVersion: 1, key: "state", scope: otherScope, revision: record.revision
        )
    }
}

@Test func saveRejectsMismatchedScopeKeySchemaAndOpaqueBytesInSuccessReplies() async throws {
    let f = Fixture()
    let scope = try await f.scope()
    await f.store.seed(scope: scope)
    let payload = Data("[1]".utf8)
    let tag = Data("opaque".utf8)
    let key = "state"
    let schema = 3
    let cases: [(VersionedRecord, CloudFailure)] = [
        (.init(payload: payload, schemaVersion: schema,
               revision: .init(scopeID: "different-scope", key: key, systemFields: tag)), .revisionMismatch),
        (.init(payload: payload, schemaVersion: schema,
               revision: .init(scopeID: scope.id, key: "different-key", systemFields: tag)), .revisionMismatch),
        (.init(payload: payload, schemaVersion: 4,
               revision: .init(scopeID: scope.id, key: key, systemFields: tag)), .malformedRecord),
        (.init(payload: Data("[ 1 ]".utf8), schemaVersion: schema,
               revision: .init(scopeID: scope.id, key: key, systemFields: tag)), .malformedRecord)
    ]
    for (reply, error) in cases {
        let prior = try #require(try await f.client.load(key: key, scope: scope))
        await f.store.substituteNextSavedReply(reply)
        await #expect(throws: error) {
            try await f.client.save(payload: payload, schemaVersion: schema, key: key, scope: scope, revision: prior.revision)
        }
    }
    #expect(await f.store.writeCount == cases.count)
}

@Test func exactAcknowledgmentCanRetainTheOpaqueRevision() async throws {
    let f = Fixture()
    let scope = try await f.scope()
    let payload = Data("unchanged".utf8)
    let first = await f.store.seed(scope: scope, payload: payload)
    await f.store.substituteNextSavedReply(first)
    let same = try await f.client.save(payload: payload, schemaVersion: 1, key: "state", scope: scope, revision: first.revision)
    #expect(same == .saved(first))
}

@Test func inFlightLoadCannotBecomeNewAccountsLocalState() async throws {
    let f = Fixture()
    let scope = try await f.scope()
    await f.store.seed(scope: scope, payload: Data("private-a".utf8))
    await f.store.pauseNextLoad()
    let pending = Task { try await f.client.load(key: "state", scope: scope) }
    await f.store.waitUntilLoadStarted()
    await f.store.set(.available(accountID: "icloud-b"))
    _ = try await f.scope()
    await f.store.resumeLoad()
    await #expect(throws: CloudFailure.accountChanged) { try await pending.value }
}

@Test func accountNotificationInvalidatesEvenSameAccountInFlightResults() async throws {
    let f = Fixture()
    let scope = try await f.scope()
    await f.store.pauseNextLoad()
    let pending = Task { try await f.client.load(key: "state", scope: scope) }
    await f.store.waitUntilLoadStarted()
    await f.client.invalidateAccount()
    await f.store.resumeLoad()
    await #expect(throws: CloudFailure.accountChanged) { try await pending.value }
}

@Test func changedAccountAfterCommittedWriteDoesNotReturnAcknowledgement() async throws {
    let f = Fixture()
    let scope = try await f.scope()
    let base = await f.store.seed(scope: scope)
    await f.store.switchICloudAfterNextSave()
    await #expect(throws: CloudFailure.accountChanged) {
        try await f.client.save(
            payload: Data("pending-local-work".utf8), schemaVersion: 1,
            key: "state", scope: scope, revision: base.revision
        )
    }
    // The app must retain its outbox: failed acknowledgement does not imply no server commit.
    #expect(await f.store.writeCount == 1)
}

@Test func malformedRevisionIsRejectedWithoutCloudAccess() async throws {
    let f = Fixture()
    let scope = try await f.scope()
    let revision = CloudRevision(scopeID: scope.id, key: "state", systemFields: Data("invalid".utf8))
    #expect(throws: CloudFailure.revisionMismatch) { try CloudRecordCodec.restore(revision) }
}

@Test func unreadableServerRecordsCannotBeMistakenForEmptyProgress() async throws {
    let f = Fixture()
    let scope = try await f.scope()
    let record = CKRecord(
        recordType: CloudKitRecordStore.recordType, recordID: CloudRecordCodec.recordID(key: "state", scope: scope)
    )
    #expect(throws: CloudFailure.malformedRecord) {
        try CloudRecordCodec.decode(record, key: "state", scope: scope)
    }
}

@Test func invalidContainerAccountFingerprintCannotReceiveAScope() async throws {
    let f = Fixture()
    await f.store.set(.available(accountID: ""))
    await #expect(throws: CloudFailure.recoverable(.accountCheck, retryAfter: nil)) {
        try await f.scope()
    }
}

@Test func invalidPayloadAndSchemaDoNotReachStore() async throws {
    let f = Fixture()
    let scope = try await f.scope()
    let base = await f.store.seed(scope: scope)
    await #expect(throws: CloudFailure.payloadTooLarge) {
        try await f.client.save(
            payload: Data(count: 512 * 1_024 + 1), schemaVersion: 1, key: "state", scope: scope, revision: base.revision
        )
    }
    await #expect(throws: CloudFailure.invalidSchemaVersion) {
        try await f.client.save(payload: Data(), schemaVersion: 0, key: "state", scope: scope, revision: base.revision)
    }
    #expect(await f.store.writeCount == 0)
}

@Test func cloudKitFailuresAreExplicitAndRetainRetryDelay() throws {
    let rateLimited = CKError(
        .requestRateLimited, userInfo: [CKErrorRetryAfterKey: 12.0, NSLocalizedDescriptionKey: "sensitive"]
    )
    let failure = try #require(mappedFailure(rateLimited) as? CloudFailure)
    #expect(failure == .recoverable(.rateLimited, retryAfter: 12))
    #expect(!failure.localizedDescription.contains("sensitive"))
    #expect(mappedFailure(CKError(.missingEntitlement)) as? CloudFailure == .notProvisioned)
    #expect(mappedFailure(CKError(.notAuthenticated)) as? CloudFailure == .iCloudUnavailable(.noAccount))
    #expect(mappedFailure(CKError(.permissionFailure)) as? CloudFailure == .permissionDenied)
}
