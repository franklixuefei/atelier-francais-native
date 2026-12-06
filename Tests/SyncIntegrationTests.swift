import XCTest
@testable import AtelierCore
@testable import AtelierCloud

private struct AuthorizedIdentity: AppleIdentityChecking {
    func credentialState(for identity: AppleIdentity) async throws -> AppleCredentialState { .authorized }
}
private actor FakePrivateStore: PrivateCloudRecordStore {
    var records: [String: VersionedRecord] = [:]
    var conflict: VersionedRecord?
    var saves = 0
    var offline = false
    var loseNextAcknowledgment = false
    var accountID = "test-icloud"
    private var holdNextLoad = false
    private var loadGate: CheckedContinuation<Void, Never>?
    private var loadObserver: CheckedContinuation<Void, Never>?
    func accountState() async throws -> ICloudAccountState { .available(accountID: accountID) }
    func load(key: String, scope: CloudScope) async throws -> VersionedRecord? {
        if offline { throw URLError(.notConnectedToInternet) }
        if holdNextLoad {
            holdNextLoad = false
            await withCheckedContinuation { continuation in
                loadGate = continuation
                loadObserver?.resume()
                loadObserver = nil
            }
        }
        return records[scope.id]
    }
    func save(payload: Data, schemaVersion: Int, key: String, scope: CloudScope, revision: CloudRevision?) async throws -> CloudSaveResult {
        if offline { throw URLError(.notConnectedToInternet) }
        saves += 1
        if let conflict {
            self.conflict = nil
            records[scope.id] = conflict
        }
        guard records[scope.id]?.revision == revision else {
            return .conflict(server: records[scope.id])
        }
        let saved = VersionedRecord(payload: payload, schemaVersion: schemaVersion,
            revision: CloudRevision(scopeID: scope.id, key: key, systemFields: Data("revision-\(saves)".utf8)))
        records[scope.id] = saved
        if loseNextAcknowledgment {
            loseNextAcknowledgment = false
            throw URLError(.networkConnectionLost)
        }
        return .saved(saved)
    }
    func record(for scope: CloudScope) -> VersionedRecord? { records[scope.id] }
    func setRecord(_ record: VersionedRecord?, for scope: CloudScope) { records[scope.id] = record }
    func setConflict(_ record: VersionedRecord) { conflict = record }
    func loseAcknowledgment() { loseNextAcknowledgment = true }
    func saveCount() -> Int { saves }
    func setOffline(_ value: Bool) { offline = value }
    func setAccountID(_ value: String) { accountID = value }
    func pauseNextLoad() { holdNextLoad = true }
    func waitForPausedLoad() async {
        if loadGate == nil { await withCheckedContinuation { loadObserver = $0 } }
    }
    func resumeLoad() {
        loadGate?.resume()
        loadGate = nil
    }
}
private actor RevocableIdentity: AppleIdentityChecking {
    var state = AppleCredentialState.authorized
    func credentialState(for identity: AppleIdentity) async throws -> AppleCredentialState { state }
    func revoke() { state = .revoked }
}
@MainActor private final class TestCredentials {
    var user: String?
    var clearFails = false

    var storage: AccountCredentialStorage {
        AccountCredentialStorage(load: { self.user }, save: { self.user = $0 }, clear: {
            if self.clearFails { throw CocoaError(.fileWriteNoPermission) }
            self.user = nil
        })
    }
}
final class SyncIntegrationTests: XCTestCase {
    @MainActor private func setup(_ directory: URL, transport: FakePrivateStore = FakePrivateStore(),
                                  appleID: String = "test-app-identity", verifier: any AppleIdentityChecking = AuthorizedIdentity(),
                                  credentials: TestCredentials? = nil) async throws
        -> (StudyStore, AccountController, FakePrivateStore, CloudScope) {
        UserDefaults.standard.set(false, forKey: "privateSyncEnabled")
        let identity = try AppleIdentity(userID: appleID)
        let client = AtelierCloudClient(identityProvider: verifier, store: transport)
        let state = try await client.refreshAccount(identity: identity, storeID: "atelier-learner-v1")
        let scope = try XCTUnwrap(state.scope)
        let defaultsName = "AtelierSync-\(StudyStore.digest(directory.path))"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        addTeardownBlock { UserDefaults(suiteName: defaultsName)?.removePersistentDomain(forName: defaultsName) }
        let store = StudyStore(directory: directory, defaults: defaults)
        let credentials = credentials ?? TestCredentials()
        credentials.user = appleID
        let account = AccountController(client: client, identity: identity, configured: true, credentials: credentials.storage)
        await account.attach(store)
        return (store, account, transport, scope)
    }
    @MainActor private func createFirstProfile(_ account: AccountController) async {
        await account.setEnabled(true)
        XCTAssertEqual(account.enrollment, .firstProfile)
        await enroll(account, .firstProfile)
    }
    @MainActor private func enroll(_ account: AccountController, _ choice: PrivateEnrollment) async {
        guard let confirmation = account.confirmation(for: .enroll(choice)) else {
            return XCTFail("Expected a scoped enrollment confirmation")
        }
        await account.enroll(confirmation)
    }
    @MainActor private func requestDeletion(_ account: AccountController) async {
        guard let confirmation = account.confirmation(for: .delete) else {
            return XCTFail("Expected a scoped deletion confirmation")
        }
        await account.deletePrivateProfile(confirmation)
    }
    private func recorded(_ transport: FakePrivateStore, _ scope: CloudScope) async throws -> VersionedRecord {
        let record = await transport.record(for: scope)
        return try XCTUnwrap(record)
    }
    private func assertRemote(_ transport: FakePrivateStore, _ scope: CloudScope, equals expected: VersionedRecord,
                              saves expectedSaves: Int? = nil, line: UInt = #line) async {
        let record = await transport.record(for: scope)
        XCTAssertEqual(record, expected, line: line)
        if let expectedSaves {
            let saves = await transport.saveCount()
            XCTAssertEqual(saves, expectedSaves, line: line)
        }
    }
    @MainActor func testTwoProfilesResumeSyncedProgressAndReconcileOfflineEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierRoundTrip-\(UUID().uuidString)")
        let secondDefaultsName = "AtelierRoundTrip-\(UUID().uuidString)"
        let secondDefaults = try XCTUnwrap(UserDefaults(suiteName: secondDefaultsName))
        defer {
            try? FileManager.default.removeItem(at: root)
            secondDefaults.removePersistentDomain(forName: secondDefaultsName)
            UserDefaults.standard.set(false, forKey: "privateSyncEnabled")
        }
        let (first, firstAccount, transport, scope) = try await setup(root.appendingPathComponent("first"))
        await createFirstProfile(firstAccount)
        let firstPlan = try XCTUnwrap(first.plan)
        let firstWord = firstPlan.words[0]
        let secondWord = firstPlan.words[1]
        first.set("pref/rate", 1.25)
        first.review(firstWord)
        await firstAccount.sync()

        let second = StudyStore(directory: root.appendingPathComponent("second"), defaults: secondDefaults)
        let identity = try AppleIdentity(userID: "test-app-identity")
        let client = AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport)
        let secondAccount = AccountController(client: client, identity: identity, configured: true,
                                              credentials: TestCredentials().storage)
        await secondAccount.attach(second)
        XCTAssertEqual(secondAccount.enrollment, .join)
        await enroll(secondAccount, .join)
        XCTAssertEqual(second.scope, scope.id)
        XCTAssertEqual(second.rate, 1.25)
        XCTAssertEqual(second.plan?.id, firstPlan.id)
        XCTAssertTrue(second.isReviewed(firstWord))
        XCTAssertFalse(second.isReviewed(secondWord))

        await transport.setOffline(true)
        first.toggleRead(.text)
        second.review(secondWord)
        await firstAccount.sync()
        XCTAssertTrue(first.syncMessage.hasPrefix("Not synced"))
        XCTAssertTrue(first.completed(.text))
        await transport.setOffline(false)
        await secondAccount.sync()
        await firstAccount.sync()
        await secondAccount.sync()
        XCTAssertTrue(first.isReviewed(secondWord))
        XCTAssertTrue(second.completed(.text))
    }
    @MainActor func testConflictRetriesMergedReplicaAndPersistsAcknowledgedBase() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSyncTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let (store, account, transport, scope) = try await setup(directory)
        await createFirstProfile(account)
        let generation = try XCTUnwrap(store.cloudGeneration())
        let before = await transport.saveCount()
        store.set("pref/theme", "dark")
        var remote = Replica()
        try remote.set("pref/language", "zh", device: "other-device")
        await transport.setConflict(VersionedRecord(payload: try PrivateCloudProfile.active(generation, remote).payload(),
            schemaVersion: PrivateCloudProfile.schema,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("remote".utf8))))
        await account.sync()
        XCTAssertEqual(store.theme, "dark")
        XCTAssertEqual(store.language, "zh")
        XCTAssertTrue(store.syncMessage.hasPrefix("Synced"))
        XCTAssertNotNil(try store.loadSyncBase())
        let count = await transport.saveCount()
        XCTAssertEqual(count - before, 2)
        let reloaded = StudyStore(directory: directory)
        try reloaded.activate(scope.id)
        XCTAssertEqual(reloaded.theme, "dark")
        XCTAssertEqual(reloaded.language, "zh")
        XCTAssertNotNil(try reloaded.loadSyncBase())
    }
    @MainActor func testRemoteDeletionNeverRecreatesRecordOrDropsLocalWork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSyncTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let (store, account, transport, scope) = try await setup(directory)
        await createFirstProfile(account)
        store.set("pref/theme", "dark")
        await transport.setRecord(nil, for: scope)
        let before = await transport.saveCount()
        await account.sync()
        let after = await transport.saveCount()
        XCTAssertEqual(before, after)
        XCTAssertEqual(store.theme, "dark")
        XCTAssertTrue(store.syncMessage.hasPrefix("Not synced"))
        XCTAssertTrue(store.error?.contains("missing") == true)
    }
    @MainActor func testUnsupportedCloudSchemaIsNotOverwritten() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSyncTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let (store, account, transport, scope) = try await setup(directory)
        await transport.setRecord(VersionedRecord(payload: Data("future".utf8), schemaVersion: 99,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data())), for: scope)
        store.set("pref/theme", "dark")
        await account.setEnabled(true)
        let count = await transport.saveCount()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(store.theme, "dark")
        XCTAssertTrue(store.error?.contains("unsupported") == true)
    }

    @MainActor func testLostDeletionAcknowledgmentAndStaleDevicesCannotOverwriteFreshEnrollment() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let ownerCredentials = TestCredentials()
        let ownerDir = root.appendingPathComponent("owner")
        let (owner, ownerAccount, transport, scope) = try await setup(ownerDir, credentials: ownerCredentials)
        await createFirstProfile(ownerAccount)
        let originalGeneration = try XCTUnwrap(owner.cloudGeneration())
        let word = try XCTUnwrap(owner.plan?.words.first)
        owner.review(word)
        owner.save(word)
        owner.set("pref/theme", "dark")
        owner.setVoicePreference("old-voice")
        await ownerAccount.sync()

        let (bound, boundAccount, _, _) = try await setup(root.appendingPathComponent("bound"), transport: transport)
        await boundAccount.setEnabled(true)
        await enroll(boundAccount, .join)
        XCTAssertEqual(try bound.cloudGeneration(), originalGeneration)
        XCTAssertNotNil(try bound.loadSyncBase())
        let (unboundBefore, beforeAccount, _, _) = try await setup(root.appendingPathComponent("unbound-before"), transport: transport)
        let (unboundAfter, afterAccount, _, _) = try await setup(root.appendingPathComponent("unbound-after"), transport: transport)

        await transport.setOffline(true)
        // Both never-acknowledged devices had real work cached before deletion.
        for stale in [unboundBefore, unboundAfter] {
            stale.review(word)
            stale.save(word)
            stale.setVoicePreference("old-voice")
            XCTAssertNil(try stale.loadSyncBase())
            XCTAssertNil(try stale.cloudGeneration())
        }
        await requestDeletion(ownerAccount)
        XCTAssertEqual(ownerAccount.deletionStatus, .pending)
        XCTAssertEqual(owner.scope, "guest")
        XCTAssertNotNil(try owner.pendingDeletion(for: scope.id))
        XCTAssertEqual(ownerCredentials.user, "test-app-identity")

        await transport.setOffline(false)
        await transport.loseAcknowledgment()
        await ownerAccount.retryPrivateProfileDeletion()
        XCTAssertEqual(ownerAccount.deletionStatus, .pending)
        let marker = try await recorded(transport, scope)
        let object = try JSONSerialization.jsonObject(with: marker.payload) as? [String: String]
        XCTAssertEqual(object, ["state": "deleted"])
        XCTAssertFalse(CloudProjection.readableSchemas.contains(marker.schemaVersion), "Legacy app rejects the same record key")
        let savesBeforeObservation = await transport.saveCount()
        await beforeAccount.setEnabled(true)
        XCTAssertEqual(beforeAccount.enrollment, .startAfterDeletion)
        XCTAssertEqual(unboundBefore.scope, "guest")
        await assertRemote(transport, scope, equals: marker, saves: savesBeforeObservation)
        try unboundBefore.activate(scope.id)
        XCTAssertFalse(unboundBefore.isSaved(word))
        XCTAssertFalse(unboundBefore.isReviewed(word))
        XCTAssertEqual(unboundBefore.localVoiceID, "")
        XCTAssertNil(try unboundBefore.loadSyncBase())
        try unboundBefore.activate("guest")

        let (fresh, freshAccount, _, _) = try await setup(root.appendingPathComponent("fresh"), transport: transport)
        fresh.review(word)
        fresh.save(word)
        fresh.set("pref/theme", "dark")
        fresh.setVoicePreference("prior-voice")
        XCTAssertTrue(fresh.isSaved(word))
        XCTAssertEqual(fresh.theme, "dark")
        await freshAccount.setEnabled(true)
        XCTAssertEqual(freshAccount.enrollment, .startAfterDeletion)
        await assertRemote(transport, scope, equals: marker, saves: savesBeforeObservation)
        await enroll(freshAccount, .startAfterDeletion)
        let created = try await recorded(transport, scope)
        guard case .active(let nextGeneration, let initialPayload) = try PrivateCloudProfile(record: created) else {
            return XCTFail("Expected new private profile")
        }
        XCTAssertNotEqual(nextGeneration, originalGeneration)
        XCTAssertTrue(initialPayload.entries.isEmpty)
        XCTAssertFalse(CloudProjection.readableSchemas.contains(created.schemaVersion))
        XCTAssertFalse(fresh.isSaved(word))
        XCTAssertFalse(fresh.isReviewed(word))
        XCTAssertEqual(fresh.theme, "system")
        XCTAssertEqual(fresh.localVoiceID, "")

        let afterEnrollment = await transport.saveCount()
        await enroll(beforeAccount, .startAfterDeletion)
        await afterAccount.setEnabled(true)
        await boundAccount.sync()
        XCTAssertEqual(afterAccount.enrollment, .join)
        XCTAssertEqual(boundAccount.enrollment, .join)
        await assertRemote(transport, scope, equals: created, saves: afterEnrollment)

        let (restored, restoredAccount, _, _) = try await setup(ownerDir, transport: transport, credentials: ownerCredentials)
        XCTAssertEqual(restored.scope, "guest")
        XCTAssertEqual(restoredAccount.deletionStatus, .pending)
        await restoredAccount.retryPrivateProfileDeletion()
        XCTAssertEqual(restoredAccount.deletionStatus, .superseded)
        XCTAssertNil(try restored.pendingDeletion(for: scope.id))
        XCTAssertNil(try restored.loadSyncBase(for: scope.id))
        XCTAssertNil(ownerCredentials.user)
        await assertRemote(transport, scope, equals: created, saves: afterEnrollment)
    }

    @MainActor func testConfirmedDeletionResumesLocalCleanupWithoutAnotherCloudWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let credentials = TestCredentials()
        let (store, account, transport, scope) = try await setup(root, credentials: credentials)
        await createFirstProfile(account)
        let generation = try XCTUnwrap(store.cloudGeneration())
        store.resetProgress()
        XCTAssertEqual(try store.cloudGeneration(), generation)
        await account.sync()
        try store.activate("guest")
        store.set("pref/theme", "dark")
        try store.activate(scope.id)
        store.setVoicePreference("private-voice")
        credentials.clearFails = true

        let record = try await recorded(transport, scope)
        let racingRevision = VersionedRecord(payload: record.payload, schemaVersion: record.schemaVersion,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("same-incarnation".utf8)))
        await transport.setConflict(racingRevision)
        await requestDeletion(account)
        XCTAssertEqual(account.deletionStatus, .localCleanup)
        XCTAssertEqual(try store.pendingDeletion(for: scope.id)?.resolution, .deleted)
        XCTAssertEqual(store.theme, "dark")
        XCTAssertNil(try store.cloudGeneration(for: scope.id))
        XCTAssertNil(try store.loadSyncBase(for: scope.id))
        let saves = await transport.saveCount()
        credentials.clearFails = false
        await account.retryPrivateProfileDeletion()
        XCTAssertEqual(account.deletionStatus, .deleted)
        XCTAssertNil(credentials.user)
        XCTAssertNil(try store.pendingDeletion(for: scope.id))
        let after = await transport.saveCount()
        XCTAssertEqual(after, saves)

        try store.activate(scope.id)
        XCTAssertEqual(store.localVoiceID, "")
        XCTAssertEqual(store.theme, "system")
    }

    @MainActor func testRevocationAndOtherICloudPartitionDoNotDeleteRemoteProfiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let credentials = TestCredentials()
        let verifier = RevocableIdentity()
        let (first, firstAccount, transport, firstScope) = try await setup(root.appendingPathComponent("first"),
                                                                          verifier: verifier, credentials: credentials)
        await createFirstProfile(firstAccount)
        let firstRecord = try await recorded(transport, firstScope)
        await transport.setAccountID("second-icloud")
        let (second, secondAccount, _, secondScope) = try await setup(root.appendingPathComponent("second"), transport: transport)
        await createFirstProfile(secondAccount)
        XCTAssertNotEqual(firstScope.id, secondScope.id)
        let secondRecord = try await recorded(transport, secondScope)
        XCTAssertEqual(second.scope, secondScope.id)

        let (_, otherAppleAccount, _, otherAppleScope) = try await setup(root.appendingPathComponent("third"), transport: transport,
                                                                        appleID: "different-apple-user")
        // Keep the alternate scope's record independent even in the same iCloud partition.
        let otherRecord = VersionedRecord(payload: try PrivateCloudProfile.active(UUID(), Replica()).payload(),
            schemaVersion: PrivateCloudProfile.schema,
            revision: CloudRevision(scopeID: otherAppleScope.id, key: "learner", systemFields: Data("other-apple".utf8)))
        await transport.setRecord(otherRecord, for: otherAppleScope)
        XCTAssertFalse(otherAppleAccount.enabled)
        XCTAssertNotEqual(otherAppleScope.id, secondScope.id)

        await requestDeletion(firstAccount)
        XCTAssertEqual(firstAccount.deletionStatus, .pending)
        await assertRemote(transport, firstScope, equals: firstRecord)
        await assertRemote(transport, secondScope, equals: secondRecord)
        await verifier.revoke()
        await firstAccount.accountNotification()
        XCTAssertEqual(firstAccount.deletionStatus, .revoked)
        XCTAssertEqual(first.scope, "guest")
        XCTAssertNil(credentials.user)
        XCTAssertNil(try first.cloudGeneration(for: firstScope.id))
        XCTAssertNotNil(try first.pendingDeletion(for: firstScope.id), "Revocation is not cloud acknowledgment")
        await assertRemote(transport, firstScope, equals: firstRecord)
        await assertRemote(transport, secondScope, equals: secondRecord)
        await assertRemote(transport, otherAppleScope, equals: otherRecord)

        let staleConfirmation = try XCTUnwrap(secondAccount.confirmation(for: .delete))
        await transport.setAccountID("third-icloud")
        await secondAccount.refresh()
        let saves = await transport.saveCount()
        await secondAccount.deletePrivateProfile(staleConfirmation)
        await assertRemote(transport, secondScope, equals: secondRecord, saves: saves)
    }

    @MainActor func testKnownLostMarkerAndCompetingNewEnrollmentRequireNewConsent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let (store, account, transport, scope) = try await setup(root)
        let marker = VersionedRecord(payload: try PrivateCloudProfile.deleted.payload(), schemaVersion: PrivateCloudProfile.schema,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("marker".utf8)))
        await transport.setRecord(marker, for: scope)
        await account.setEnabled(true)
        XCTAssertEqual(account.enrollment, .startAfterDeletion)
        let approval = try XCTUnwrap(account.confirmation(for: .enroll(.startAfterDeletion)))
        await transport.setRecord(nil, for: scope)
        await account.enroll(approval)
        await account.refresh()
        XCTAssertNil(account.enrollment)
        XCTAssertTrue(store.error?.contains("missing") == true)
        let writesAfterLoss = await transport.saveCount()
        XCTAssertEqual(writesAfterLoss, 0)

        await transport.setRecord(marker, for: scope)
        await account.refresh()
        let winner = VersionedRecord(payload: try PrivateCloudProfile.active(UUID(), Replica()).payload(),
            schemaVersion: PrivateCloudProfile.schema,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("winner".utf8)))
        await transport.setConflict(winner)
        await enroll(account, .startAfterDeletion)
        await assertRemote(transport, scope, equals: winner, saves: 1)
        XCTAssertNil(try store.cloudGeneration(for: scope.id), "Losing a race must not silently join")
        await account.refresh()
        XCTAssertEqual(account.enrollment, .join)
    }

    @MainActor func testCrashWindowAfterRemoteCreationCannotUploadUnboundCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let (store, account, transport, scope) = try await setup(root)
        let word = try XCTUnwrap(store.plan?.words.first)
        store.save(word)
        store.set("pref/theme", "dark")
        await account.setEnabled(true)
        let path = root.appendingPathComponent("\(StudyStore.digest(scope.id)).json")
        let oldLocal = try Data(contentsOf: path)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        await enroll(account, .firstProfile)
        let acknowledged = try await recorded(transport, scope)
        guard case .active(let generation, let projection) = try PrivateCloudProfile(record: acknowledged) else {
            return XCTFail("Expected accepted remote creation")
        }
        XCTAssertTrue(projection.entries.isEmpty)
        XCTAssertNil(try store.cloudGeneration())
        XCTAssertTrue(store.isSaved(word), "Failed local adoption must not partially change the in-memory replica")

        try FileManager.default.removeItem(at: path)
        try oldLocal.write(to: path)
        let (restarted, restartedAccount, _, _) = try await setup(root, transport: transport)
        await restartedAccount.setEnabled(true)
        await assertRemote(transport, scope, equals: acknowledged, saves: 1)
        XCTAssertEqual(restartedAccount.enrollment, .join)
        await enroll(restartedAccount, .join)
        XCTAssertEqual(try restarted.cloudGeneration(), generation)
        XCTAssertFalse(restarted.isSaved(word))
        XCTAssertEqual(restarted.theme, "system")
        await assertRemote(transport, scope, equals: acknowledged, saves: 1)
    }

    @MainActor func testLegacyDeletionRetryDoesNotEraseAnotherDevicesFreshProfile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let credentials = TestCredentials()
        let (store, account, transport, scope) = try await setup(root.appendingPathComponent("legacy"), credentials: credentials)
        let word = try XCTUnwrap(store.plan?.words.first)
        store.save(word)
        let legacy = VersionedRecord(payload: try JSONEncoder().encode(Replica()), schemaVersion: CloudProjection.schema,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("legacy".utf8)))
        await transport.setRecord(legacy, for: scope)
        await transport.loseAcknowledgment()
        await requestDeletion(account)
        XCTAssertEqual(account.deletionStatus, .pending)
        XCTAssertEqual(try store.pendingDeletion(for: scope.id)?.target, .legacy)
        let marker = try await recorded(transport, scope)
        guard case .deleted = try PrivateCloudProfile(record: marker) else { return XCTFail("Expected marker") }

        let (newcomerStore, newcomer, _, _) = try await setup(root.appendingPathComponent("newcomer"), transport: transport)
        await newcomer.setEnabled(true)
        await enroll(newcomer, .startAfterDeletion)
        XCTAssertNotNil(try newcomerStore.cloudGeneration())
        let fresh = try await recorded(transport, scope)
        await account.retryPrivateProfileDeletion()
        XCTAssertEqual(account.deletionStatus, .superseded)
        XCTAssertNil(try store.pendingDeletion(for: scope.id))
        XCTAssertNil(credentials.user)
        try store.activate(scope.id)
        XCTAssertFalse(store.isSaved(word))
        await assertRemote(transport, scope, equals: fresh, saves: 2)
    }

    @MainActor func testAccountNotificationDuringDeletionCheckRefreshesAfterOperation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let (store, account, transport, originalScope) = try await setup(root)
        let confirmation = try XCTUnwrap(account.confirmation(for: .delete))
        await transport.pauseNextLoad()
        let request = Task { await account.deletePrivateProfile(confirmation) }
        await transport.waitForPausedLoad()
        XCTAssertEqual(account.deletionStatus, .checking)
        await transport.setAccountID("new-icloud")
        await account.accountNotification()
        await transport.resumeLoad()
        await request.value
        XCTAssertEqual(account.deletionStatus, .notStarted)
        XCTAssertTrue(account.ready)
        XCTAssertNotEqual(store.scope, "guest")
        XCTAssertNotEqual(store.scope, originalScope.id)
        XCTAssertNil(try store.pendingDeletion(for: originalScope.id))
        let saves = await transport.saveCount()
        XCTAssertEqual(saves, 0)
    }

    @MainActor func testDeletionOfMissingProfileDoesNotEraseConcurrentLegacyCreation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let credentials = TestCredentials()
        let (store, account, transport, scope) = try await setup(root, credentials: credentials)
        var projection = Replica()
        try projection.set("pref/theme", "dark", device: "legacy-device")
        let legacy = VersionedRecord(payload: try JSONEncoder().encode(projection), schemaVersion: CloudProjection.schema,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("legacy".utf8)))
        await transport.setConflict(legacy)
        await requestDeletion(account)
        XCTAssertEqual(account.deletionStatus, .superseded)
        XCTAssertNil(try store.pendingDeletion(for: scope.id))
        XCTAssertNil(credentials.user)
        await assertRemote(transport, scope, equals: legacy, saves: 1)
    }

    @MainActor func testRevocationDuringFencePurgesOnlyKnownLocalCopiesWithoutAcknowledgingCloud() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let verifier = RevocableIdentity()
        let credentials = TestCredentials()
        let (store, account, transport, firstScope) = try await setup(root, verifier: verifier, credentials: credentials)
        await createFirstProfile(account)
        let word = try XCTUnwrap(store.plan?.words.first)
        store.save(word)
        await account.sync()
        let first = try await recorded(transport, firstScope)
        await transport.setAccountID("second-icloud")
        await account.accountNotification()
        await enroll(account, .firstProfile)
        let transportClient = AtelierCloudClient(identityProvider: verifier, store: transport)
        let verified = try await transportClient.refreshAccount(identity: AppleIdentity(userID: "test-app-identity"),
                                                                 storeID: "atelier-learner-v1")
        let secondScope = try XCTUnwrap(verified.scope)
        let second = try await recorded(transport, secondScope)
        let unrelated = String(repeating: "a", count: 64)
        try store.activate(unrelated)
        store.save(word)
        store.rememberVerifiedProfile(scope: unrelated, appleID: "another-apple-user")
        try store.activate(secondScope.id)

        let confirmation = try XCTUnwrap(account.confirmation(for: .delete))
        await transport.pauseNextLoad()
        let request = Task { await account.deletePrivateProfile(confirmation) }
        await transport.waitForPausedLoad()
        XCTAssertEqual(account.deletionStatus, .pending)
        await verifier.revoke()
        await transport.resumeLoad()
        await request.value

        XCTAssertEqual(account.deletionStatus, .revoked)
        XCTAssertNil(credentials.user)
        XCTAssertNil(try store.cloudGeneration(for: firstScope.id))
        XCTAssertNil(try store.cloudGeneration(for: secondScope.id))
        XCTAssertNil(try store.loadSyncBase(for: firstScope.id))
        XCTAssertNil(try store.loadSyncBase(for: secondScope.id))
        XCTAssertNotNil(try store.pendingDeletion(for: secondScope.id))
        try store.activate(unrelated)
        XCTAssertTrue(store.isSaved(word))
        await assertRemote(transport, firstScope, equals: first)
        await assertRemote(transport, secondScope, equals: second)
    }
}
