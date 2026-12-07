import XCTest
@testable import AtelierCore
@testable import AtelierCloud

private struct AuthorizedIdentity: AppleIdentityChecking {
    func credentialState(for identity: AppleIdentity) async throws -> AppleCredentialState { .authorized }
}
private actor FakePrivateStore: PrivateCloudRecordStore {
    var record: VersionedRecord?
    var conflict: VersionedRecord?
    var saves = 0
    var deleteOnSave = false
    var offline = false
    private var iCloud: ICloudAccountState = .available(accountID: "test-icloud")
    private var accountFailure: CloudFailure?
    private var pauseNextAccountCheck = false
    private var pausedAccountCheck: CheckedContinuation<Void, Never>?
    private var accountCheckStarted: CheckedContinuation<Void, Never>?

    func accountState() async throws -> ICloudAccountState {
        let state = iCloud
        let failure = accountFailure
        if pauseNextAccountCheck {
            pauseNextAccountCheck = false
            await withCheckedContinuation {
                pausedAccountCheck = $0
                accountCheckStarted?.resume()
                accountCheckStarted = nil
            }
        }
        if let failure { throw failure }
        return state
    }

    func pauseAccountCheck() { pauseNextAccountCheck = true }
    func waitForPausedAccountCheck() async {
        if pausedAccountCheck != nil { return }
        await withCheckedContinuation { accountCheckStarted = $0 }
    }
    func resumeAccountCheck() {
        pausedAccountCheck?.resume()
        pausedAccountCheck = nil
    }
    func setICloud(_ state: ICloudAccountState) { iCloud = state }
    func setAccountFailure(_ failure: CloudFailure?) { accountFailure = failure }

    func load(key: String, scope: CloudScope) async throws -> VersionedRecord? {
        if offline { throw URLError(.notConnectedToInternet) }
        return record
    }
    func save(payload: Data, schemaVersion: Int, key: String, scope: CloudScope, revision: CloudRevision?) async throws -> CloudSaveResult {
        if offline { throw URLError(.notConnectedToInternet) }
        saves += 1
        if deleteOnSave { return .conflict(server: nil) }
        if let conflict {
            self.conflict = nil
            record = conflict
            return .conflict(server: conflict)
        }
        let saved = VersionedRecord(payload: payload, schemaVersion: schemaVersion,
            revision: CloudRevision(scopeID: scope.id, key: key, systemFields: Data("revision-\(saves)".utf8)))
        record = saved
        return .saved(saved)
    }
    func setRecord(_ record: VersionedRecord?) { self.record = record }
    func setConflict(_ record: VersionedRecord) { conflict = record }
    func setDeleteOnSave() { deleteOnSave = true }
    func saveCount() -> Int { saves }
    func setOffline(_ value: Bool) { offline = value }
}
final class SyncIntegrationTests: XCTestCase {
    @MainActor func testWelcomeUsesLocalGuestEligibilityBeforeCloudAccountCheck() async throws {
        for cachedUser in [nil, "synthetic-cached-account"] as [String?] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierWelcomeCheck-\(UUID().uuidString)")
            let suite = "AtelierWelcomeCheck-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer {
                try? FileManager.default.removeItem(at: directory)
                defaults.removePersistentDomain(forName: suite)
            }
            let store = StudyStore(directory: directory, defaults: defaults)
            let initialReplica = store.replica.entries
            let transport = FakePrivateStore()
            let client = AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport)
            let account = AccountController(client: client, configured: true, loadSavedIdentity: { cachedUser })
            var showedWelcome = false
            let failure = CloudFailure.recoverable(.accountCheck, retryAfter: nil)

            await transport.setAccountFailure(failure)
            await transport.pauseAccountCheck()
            let launch = Task { await account.attach(store) { showedWelcome = store.claimFirstLaunchWelcome() } }
            await transport.waitForPausedAccountCheck()
            XCTAssertEqual(showedWelcome, cachedUser == nil)
            XCTAssertEqual(account.signedIn, cachedUser != nil)
            XCTAssertEqual(store.replica.entries, initialReplica)

            await transport.resumeAccountCheck()
            await launch.value
            XCTAssertEqual(store.error, failure.localizedDescription, "The welcome must not suppress a genuine account failure")
            XCTAssertEqual(store.replica.entries, initialReplica)
            let saves = await transport.saveCount()
            XCTAssertEqual(saves, 0)
        }
    }

    @MainActor func testForegroundVerificationSupersedesLaunchWithoutAccountChangeAlert() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierAccountCheck-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        UserDefaults.standard.set(false, forKey: "privateSyncEnabled")
        let identity = try AppleIdentity(userID: "synthetic-launch-identity")
        let transport = FakePrivateStore()
        let client = AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport)
        let store = StudyStore(directory: directory)
        let account = AccountController(client: client, identity: identity, configured: true)

        await transport.pauseAccountCheck()
        let launch = Task { await account.attach(store) }
        await transport.waitForPausedAccountCheck()
        await account.refresh()
        let verifiedScope = store.scope
        XCTAssertNotEqual(verifiedScope, "guest")
        XCTAssertTrue(account.ready)

        await transport.resumeAccountCheck()
        await launch.value
        XCTAssertNil(store.error)
        XCTAssertTrue(account.ready)
        XCTAssertEqual(account.iCloudStatus, "Device iCloud account available")
        XCTAssertEqual(store.scope, verifiedScope)
    }

    @MainActor func testAccountNotificationStillIsolatesChangedScopeAndCurrentErrorsSurface() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierAccountCheck-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (store, account, transport, oldScope) = try await setup(directory)
        store.set("pref/theme", "dark")

        let failure = CloudFailure.recoverable(.accountCheck, retryAfter: nil)
        await transport.setAccountFailure(failure)
        await transport.pauseAccountCheck()
        let foreground = Task { await account.refresh() }
        await transport.waitForPausedAccountCheck()
        await transport.setAccountFailure(nil)
        await transport.setICloud(.available(accountID: "other-synthetic-icloud"))
        await account.accountNotification()
        let newScope = store.scope
        XCTAssertNotEqual(newScope, oldScope.id)
        XCTAssertNotEqual(newScope, "guest")
        XCTAssertEqual(store.theme, "system")

        await transport.resumeAccountCheck()
        await foreground.value
        XCTAssertNil(store.error)
        XCTAssertTrue(account.ready)
        XCTAssertEqual(store.scope, newScope)

        await transport.setAccountFailure(failure)
        await account.refresh()
        XCTAssertEqual(store.error, failure.localizedDescription)
        XCTAssertFalse(account.ready)
        XCTAssertEqual(account.iCloudStatus, "Account check unavailable")
        XCTAssertEqual(store.scope, newScope)
        try store.activate(oldScope.id)
        XCTAssertEqual(store.theme, "dark")
    }

    @MainActor func testSupersededSyncCannotInvalidateTheLatestVerification() async throws {
        for switchesAccount in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSyncAccount-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
            let (store, account, transport, oldScope) = try await setup(directory)
            store.set("pref/theme", "dark")
            await account.setEnabled(true)
            let initialWrites = await transport.saveCount()

            await transport.pauseAccountCheck()
            let previousSync = Task { await account.sync() }
            await transport.waitForPausedAccountCheck()
            if switchesAccount {
                await transport.setRecord(nil)
                await transport.setICloud(.available(accountID: "new-synthetic-icloud"))
                await account.accountNotification()
            } else {
                await account.refresh()
            }
            let verifiedScope = store.scope
            XCTAssertEqual(verifiedScope == oldScope.id, !switchesAccount)
            XCTAssertEqual(store.theme, switchesAccount ? "system" : "dark")
            XCTAssertTrue(account.ready)
            XCTAssertTrue(store.syncing)

            await transport.resumeAccountCheck()
            await previousSync.value
            XCTAssertEqual(store.scope, verifiedScope)
            XCTAssertTrue(account.ready)
            XCTAssertNil(store.error)
            XCTAssertFalse(store.syncing)
            XCTAssertTrue(store.syncMessage.hasPrefix("Synced"))
            let finalWrites = await transport.saveCount()
            XCTAssertEqual(finalWrites, initialWrites + 1)
            let savedScope = await transport.record?.revision.scopeID
            XCTAssertEqual(savedScope, verifiedScope)

            await transport.setICloud(.available(accountID: "unverified-synthetic-icloud"))
            await account.sync()
            XCTAssertEqual(store.scope, "guest")
            XCTAssertFalse(account.ready)
            XCTAssertEqual(store.error, CloudFailure.accountChanged.localizedDescription)
            let writesAfterUnverifiedChange = await transport.saveCount()
            XCTAssertEqual(writesAfterUnverifiedChange, finalWrites)
        }
    }

    @MainActor private func setup(_ directory: URL) async throws -> (StudyStore, AccountController, FakePrivateStore, CloudScope) {
        UserDefaults.standard.set(false, forKey: "privateSyncEnabled")
        let transport = FakePrivateStore()
        let identity = try AppleIdentity(userID: "test-app-identity")
        let client = AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport)
        let state = try await client.refreshAccount(identity: identity, storeID: "atelier-learner-v1")
        let scope = try XCTUnwrap(state.scope)
        let store = StudyStore(directory: directory)
        let account = AccountController(client: client, identity: identity, configured: true)
        await account.attach(store)
        XCTAssertEqual(store.scope, scope.id)
        return (store, account, transport, scope)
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
        let firstPlan = try XCTUnwrap(first.plan)
        let firstWord = firstPlan.words[0]
        let secondWord = firstPlan.words[1]
        first.set("pref/rate", 1.25)
        first.review(firstWord)
        await firstAccount.setEnabled(true)

        let second = StudyStore(directory: root.appendingPathComponent("second"), defaults: secondDefaults)
        let identity = try AppleIdentity(userID: "test-app-identity")
        let client = AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport)
        let secondAccount = AccountController(client: client, identity: identity, configured: true)
        await secondAccount.attach(second)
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
        store.set("pref/theme", "dark")
        var remote = Replica()
        try remote.set("pref/language", "zh", device: "other-device")
        await transport.setConflict(VersionedRecord(payload: try JSONEncoder().encode(remote), schemaVersion: CloudProjection.schema,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("remote".utf8))))
        await account.setEnabled(true)
        XCTAssertEqual(store.theme, "dark")
        XCTAssertEqual(store.language, "zh")
        XCTAssertTrue(store.syncMessage.hasPrefix("Synced"))
        XCTAssertNotNil(try store.loadSyncBase())
        let count = await transport.saveCount()
        XCTAssertEqual(count, 2)
        let reloaded = StudyStore(directory: directory)
        try reloaded.activate(scope.id)
        XCTAssertEqual(reloaded.theme, "dark")
        XCTAssertEqual(reloaded.language, "zh")
        XCTAssertNotNil(try reloaded.loadSyncBase())
    }
    @MainActor func testRemoteDeletionNeverRecreatesRecordOrDropsLocalWork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSyncTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let (store, account, transport, _) = try await setup(directory)
        store.set("pref/theme", "dark")
        await account.setEnabled(true)
        await transport.setRecord(nil)
        let before = await transport.saveCount()
        await account.sync()
        let after = await transport.saveCount()
        XCTAssertEqual(before, after)
        XCTAssertEqual(store.theme, "dark")
        XCTAssertTrue(store.syncMessage.hasPrefix("Not synced"))
        XCTAssertTrue(store.error?.contains("removed") == true)
    }
    @MainActor func testUnsupportedCloudSchemaIsNotOverwritten() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSyncTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.set(false, forKey: "privateSyncEnabled") }
        let (store, account, transport, scope) = try await setup(directory)
        await transport.setRecord(VersionedRecord(payload: Data("future".utf8), schemaVersion: 99,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data())))
        store.set("pref/theme", "dark")
        await account.setEnabled(true)
        let count = await transport.saveCount()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(store.theme, "dark")
        XCTAssertTrue(store.error?.contains("unsupported") == true)
    }
}
