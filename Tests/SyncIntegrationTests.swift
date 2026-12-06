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
    func accountState() async throws -> ICloudAccountState { .available(accountID: "test-icloud") }
    func load(key: String, scope: CloudScope) async throws -> VersionedRecord? { record }
    func save(payload: Data, schemaVersion: Int, key: String, scope: CloudScope, revision: CloudRevision?) async throws -> CloudSaveResult {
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
}
final class SyncIntegrationTests: XCTestCase {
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
