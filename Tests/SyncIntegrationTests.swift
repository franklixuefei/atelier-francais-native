import XCTest
import os
@testable import AtelierCore
@testable import AtelierCloud

private struct AuthorizedIdentity: AppleIdentityChecking {
    func credentialState(for identity: AppleIdentity) async throws -> AppleCredentialState { .authorized }
}

private actor RevocableIdentity: AppleIdentityChecking {
    private var state: AppleCredentialState = .authorized
    private var failure: CloudFailure?
    private var pauseNext = false
    private var pausedCheck: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func set(_ state: AppleCredentialState) { self.state = state }
    func setFailure(_ failure: CloudFailure?) { self.failure = failure }
    func pauseNextCheck() { pauseNext = true }
    func waitForPausedCheck() async {
        if pausedCheck != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func resumeCheck() {
        pausedCheck?.resume()
        pausedCheck = nil
    }
    func credentialState(for identity: AppleIdentity) async throws -> AppleCredentialState {
        let captured = state
        let failure = self.failure
        if pauseNext {
            pauseNext = false
            await withCheckedContinuation {
                pausedCheck = $0
                waiter?.resume()
                waiter = nil
            }
        }
        if let failure { throw failure }
        return captured
    }
}

@MainActor
private final class RevocationFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierAppleRevocation-\(UUID())")
    let transport = FakePrivateStore()
    let credentials = RevocableIdentity()
    let notifications = NotificationCenter()
    private let deliveries = OSAllocatedUnfairLock(initialState: [AccountController.AccountEventDelivery]())
    let identity: AppleIdentity
    let scope: CloudScope
    let defaults: UserDefaults
    let store: StudyStore
    private let syncKey = "privateSyncConsentScopeID"
    private(set) var cachedUser: String?
    private(set) var loadAttempts = 0
    private(set) var clearAttempts = 0
    var clearFailure: CocoaError?
    var beforeSaving: (() throws -> Void)?

    init() throws {
        identity = try AppleIdentity(userID: "synthetic-revoked-user")
        scope = CloudScope(identity: identity, iCloudAccountID: "test-icloud", storeID: "atelier-learner-v1")
        defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        cachedUser = identity.userID
        store = StudyStore(directory: root, defaults: defaults)
        defaults.set(scope.id, forKey: syncKey)
    }

    func makeAccount() -> AccountController {
        let deliveries = self.deliveries
        return AccountController(client: AtelierCloudClient(identityProvider: credentials, store: transport),
                          configured: true, loadSavedIdentity: {
            self.loadAttempts += 1
            return self.cachedUser
        }, saveIdentity: {
            try self.beforeSaving?()
            self.cachedUser = $0
        }, clearSavedIdentity: {
            self.clearAttempts += 1
            XCTAssertNil(self.defaults.object(forKey: self.syncKey))
            if let error = self.clearFailure { throw error }
            self.cachedUser = nil
        }, defaults: defaults, notifications: notifications, dispatchAccountEvent: { delivery in
            deliveries.withLock { $0.append(delivery) }
        })
    }

    func postAppleRevocation() {
        notifications.post(name: AppleIdentityProvider.credentialRevokedNotification, object: nil)
    }

    func postICloudChange() async -> Int {
        let center = notifications
        await Task.detached { center.post(name: CloudKitRecordStore.accountChangedNotification, object: nil) }.value
        return await deliverNotifications()
    }

    func deliverNotifications() async -> Int {
        let pending = deliveries.withLock { deliveries in
            let pending = deliveries
            deliveries.removeAll()
            return pending
        }
        for delivery in pending { await delivery() }
        return pending.count
    }

    func profileBytes(_ scope: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent("\(StudyStore.digest(scope)).json"))
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: root.lastPathComponent)
    }
}

private actor FakePrivateStore: PrivateCloudRecordStore {
    var record: VersionedRecord?
    var conflict: VersionedRecord?
    var saves = 0
    private(set) var loadAttempts = 0
    private(set) var saveAttempts = 0
    var deleteOnSave = false
    var offline = false
    private var writeFailure: CloudFailure?
    private var iCloud: ICloudAccountState = .available(accountID: "test-icloud")
    private var accountFailure: CloudFailure?
    private var accountChecksBeforePause: Int?
    private var pausedAccountCheck: CheckedContinuation<Void, Never>?
    private var accountCheckStarted: CheckedContinuation<Void, Never>?
    private var holdNextSave = false
    private var heldSave: (record: VersionedRecord, reply: CheckedContinuation<VersionedRecord, Never>)?
    private var saveStarted: CheckedContinuation<VersionedRecord, Never>?
    private(set) var lastSubmittedRevision: CloudRevision?

    func accountState() async throws -> ICloudAccountState {
        let state = iCloud
        let failure = accountFailure
        if let remaining = accountChecksBeforePause {
            if remaining == 0 {
                accountChecksBeforePause = nil
                await withCheckedContinuation {
                    pausedAccountCheck = $0
                    accountCheckStarted?.resume()
                    accountCheckStarted = nil
                }
            } else {
                accountChecksBeforePause = remaining - 1
            }
        }
        if let failure { throw failure }
        return state
    }

    func pauseAccountCheck(after successfulChecks: Int = 0) { accountChecksBeforePause = successfulChecks }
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
    func pauseNextSave() { holdNextSave = true }
    func waitForPausedSave() async -> VersionedRecord {
        if let heldSave { return heldSave.record }
        return await withCheckedContinuation { saveStarted = $0 }
    }
    func resumeSave(reply: VersionedRecord? = nil) {
        guard let heldSave else { return }
        self.heldSave = nil
        heldSave.reply.resume(returning: reply ?? heldSave.record)
    }

    func load(key: String, scope: CloudScope) async throws -> VersionedRecord? {
        loadAttempts += 1
        if offline { throw URLError(.notConnectedToInternet) }
        return record
    }
    func save(payload: Data, schemaVersion: Int, key: String, scope: CloudScope, revision: CloudRevision?) async throws -> CloudSaveResult {
        try Task.checkCancellation()
        saveAttempts += 1
        lastSubmittedRevision = revision
        if offline { throw URLError(.notConnectedToInternet) }
        if let writeFailure {
            self.writeFailure = nil
            throw writeFailure
        }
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
        if holdNextSave {
            holdNextSave = false
            let reply = await withCheckedContinuation { continuation in
                heldSave = (saved, continuation)
                saveStarted?.resume(returning: saved)
                saveStarted = nil
            }
            return .saved(reply)
        }
        return .saved(saved)
    }
    func setRecord(_ record: VersionedRecord?) { self.record = record }
    func setConflict(_ record: VersionedRecord) { conflict = record }
    func setDeleteOnSave() { deleteOnSave = true }
    func saveCount() -> Int { saves }
    func setOffline(_ value: Bool) { offline = value }
    func failNextWrite(with failure: CloudFailure) { writeFailure = failure }
}
final class SyncIntegrationTests: XCTestCase {
    @MainActor func testDifferentICloudPairDoesNotInheritConsentOnNotificationOrColdAttach() async throws {
        enum Path: CaseIterable { case notification, unavailableThenNotification, coldAttach }
        for path in Path.allCases {
            let f = try RevocationFixture()
            defer { f.cleanup() }
            let first = f.makeAccount()
            f.store.toggleRead(.text)
            let guest = try f.profileBytes("guest")
            await first.attach(f.store)
            await first.setEnabled(true, from: first.syncPreferenceControl)?.value
            XCTAssertTrue(first.enabled)
            f.store.set("pref/theme", "dark")
            let previous = try f.profileBytes(f.scope.id)
            let oldControl = first.syncPreferenceControl
            let loadsBefore = await f.transport.loadAttempts
            let savesBefore = await f.transport.saveAttempts
            if path == .unavailableThenNotification {
                await f.transport.setICloud(.temporarilyUnavailable)
                let delivered = await f.postICloudChange()
                XCTAssertEqual(delivered, 1)
                XCTAssertTrue(first.enabled, "Keep withdrawal available while the previous pair is unverified")
                XCTAssertFalse(first.canEnableSync)
                XCTAssertEqual(f.store.scope, "guest")
            }

            let differentID = "synthetic-other-icloud"
            let different = CloudScope(identity: f.identity, iCloudAccountID: differentID, storeID: "atelier-learner-v1")
            await f.transport.setICloud(.available(accountID: differentID))
            await f.transport.setRecord(nil) // The fake now serves the second pair's empty record.
            let account: AccountController
            let store: StudyStore
            if path == .coldAttach {
                account = f.makeAccount()
                store = StudyStore(directory: f.root, defaults: f.defaults)
                await account.attach(store)
            } else {
                account = first
                store = f.store
                let delivered = await f.postICloudChange()
                XCTAssertEqual(delivered, 1)
            }
            XCTAssertEqual(store.scope, different.id)
            XCTAssertTrue(account.signedIn)
            XCTAssertTrue(account.canEnableSync)
            XCTAssertFalse(account.enabled, "\(path) inherited the previous opt-in")
            XCTAssertNil(account.setEnabled(true, from: oldControl))
            await account.sync()
            let loadsAfter = await f.transport.loadAttempts
            let savesAfter = await f.transport.saveAttempts
            let beforeOptIn = await f.transport.record
            XCTAssertEqual([loadsAfter, savesAfter], [loadsBefore, savesBefore], "\(path) performed learner I/O for the new pair")
            XCTAssertNil(beforeOptIn, "\(path) created a learner record without fresh opt-in")
            XCTAssertEqual(try f.profileBytes("guest"), guest)
            XCTAssertEqual(try f.profileBytes(f.scope.id), previous)

            await account.setEnabled(true, from: account.syncPreferenceControl)?.value
            let fresh = await f.transport.record
            XCTAssertEqual(fresh?.revision.scopeID, different.id)
            XCTAssertTrue(account.enabled)
        }
    }

    @MainActor func testLegacyUnboundOptInNeverAuthorizesTheFirstVerifiedPair() async throws {
        let suite = "AtelierUnboundConsent-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        defaults.set(true, forKey: "privateSyncEnabled")
        let identity = try AppleIdentity(userID: "synthetic-legacy-user")
        let scope = CloudScope(identity: identity, iCloudAccountID: "test-icloud", storeID: "atelier-learner-v1")
        let transport = FakePrivateStore()
        let store = StudyStore(directory: directory, defaults: defaults)
        let account = AccountController(client: AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport),
                                        identity: identity, configured: true, clearSavedIdentity: {},
                                        defaults: defaults, notifications: NotificationCenter())
        await account.attach(store)
        XCTAssertEqual(store.scope, scope.id)
        XCTAssertTrue(account.canEnableSync)
        XCTAssertFalse(account.enabled)
        XCTAssertNil(defaults.object(forKey: "privateSyncEnabled"))
        XCTAssertNil(defaults.object(forKey: "privateSyncConsentScopeID"))
        let inheritedReads = await transport.loadAttempts
        let inheritedWrites = await transport.saveAttempts
        XCTAssertEqual([inheritedReads, inheritedWrites], [0, 0])
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        XCTAssertEqual(defaults.string(forKey: "privateSyncConsentScopeID"), scope.id)
        let newReads = await transport.loadAttempts
        let newWrites = await transport.saveAttempts
        XCTAssertEqual([newReads, newWrites], [1, 1])
    }

    @MainActor func testSameICloudPairResumesAfterNotificationAndNewControllerWithoutAnotherOptIn() async throws {
        let f = try RevocationFixture()
        defer { f.cleanup() }
        let first = f.makeAccount()
        await first.attach(f.store)
        await f.transport.setICloud(.temporarilyUnavailable)
        let unavailable = await f.postICloudChange()
        XCTAssertEqual(unavailable, 1)
        XCTAssertTrue(first.enabled)
        XCTAssertFalse(first.canEnableSync)
        let reads = await f.transport.loadAttempts
        let writes = await f.transport.saveAttempts
        await f.transport.setICloud(.available(accountID: "test-icloud"))
        let recovered = await f.postICloudChange()
        XCTAssertEqual(recovered, 1)
        XCTAssertTrue(first.enabled)
        XCTAssertTrue(first.ready)
        let afterRecovery = (await f.transport.loadAttempts, await f.transport.saveAttempts)
        XCTAssertEqual([afterRecovery.0, afterRecovery.1], [reads + 1, writes + 1])
        let reopened = f.makeAccount()
        let store = StudyStore(directory: f.root, defaults: f.defaults)
        await reopened.attach(store)
        XCTAssertTrue(reopened.enabled)
        XCTAssertEqual(store.scope, f.scope.id)
        let afterReopen = (await f.transport.loadAttempts, await f.transport.saveAttempts)
        XCTAssertEqual([afterReopen.0, afterReopen.1], [reads + 2, writes + 2])
    }

    @MainActor func testColdUnverifiedProfileCanWithdrawConsentEvenWhenCredentialLoadFails() async throws {
        let suite = "AtelierUnverifiedWithdrawal-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let identity = try AppleIdentity(userID: "synthetic-unverified-user")
        let scope = CloudScope(identity: identity, iCloudAccountID: "test-icloud", storeID: "atelier-learner-v1")
        let transport = FakePrivateStore()
        let client = AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport)
        let failure = CocoaError(.fileReadNoPermission)
        defaults.set(scope.id, forKey: "privateSyncConsentScopeID")
        let guest = StudyStore(directory: directory, defaults: defaults)
        let unverified = AccountController(client: client, configured: true, loadSavedIdentity: { throw failure },
                                           clearSavedIdentity: {}, defaults: defaults, notifications: NotificationCenter())
        await unverified.attach(guest)
        XCTAssertEqual(guest.error, failure.localizedDescription)
        XCTAssertEqual(guest.scope, "guest")
        XCTAssertFalse(unverified.canEnableSync)
        XCTAssertEqual(unverified.syncSettingsPresentation,
                       .preference(isOn: true, isAvailable: true, control: unverified.syncPreferenceControl))
        unverified.setEnabled(false, from: unverified.syncPreferenceControl)
        XCTAssertNil(defaults.object(forKey: "privateSyncConsentScopeID"))

        let reopened = AccountController(client: client, identity: identity, configured: true, clearSavedIdentity: {},
                                         defaults: defaults, notifications: NotificationCenter())
        let store = StudyStore(directory: directory, defaults: defaults)
        await reopened.attach(store)
        XCTAssertEqual(store.scope, scope.id)
        XCTAssertFalse(reopened.enabled)
        let reads = await transport.loadAttempts
        let writes = await transport.saveAttempts
        XCTAssertEqual([reads, writes], [0, 0])
    }

    @MainActor func testExplicitSignInRecoversLazyClientAfterCachedCredentialLoadFails() async throws {
        let suite = "AtelierRecovery-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let identity = try AppleIdentity(userID: "synthetic-lazy-recovery")
        let scope = CloudScope(identity: identity, iCloudAccountID: "test-icloud", storeID: "atelier-learner-v1")
        let transport = FakePrivateStore()
        let store = StudyStore(directory: directory, defaults: defaults)
        let failure = CocoaError(.fileReadNoPermission)
        let consentKey = "privateSyncConsentScopeID"
        defaults.set(scope.id, forKey: consentKey)
        var clients = 0
        var observers = 0
        var cachedUser: String?
        let account = AccountController(configured: true, loadSavedIdentity: { throw failure },
                                        saveIdentity: { cachedUser = $0 }, clearSavedIdentity: {},
                                        defaults: defaults, notifications: NotificationCenter(),
                                        clientFactory: {
            clients += 1
            return AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport)
        }, networkUpdates: {
            observers += 1
            return AsyncStream { $0.finish() }
        })
        await account.attach(store)
        XCTAssertEqual(store.error, failure.localizedDescription)
        XCTAssertEqual(store.scope, "guest")
        XCTAssertFalse(account.canEnableSync)
        XCTAssertEqual([clients, observers], [0, 0], "The startup error precedes lazy construction.")

        try await account.completeSignIn(with: identity)
        await account.attach(store)
        await account.refresh()
        XCTAssertEqual(cachedUser, identity.userID)
        XCTAssertEqual([clients, observers], [1, 1], "Explicit sign-in must start both just once.")
        XCTAssertTrue(account.signedIn)
        XCTAssertTrue(account.canEnableSync)
        XCTAssertEqual(store.scope, scope.id)
        XCTAssertFalse(account.enabled)
        XCTAssertNil(defaults.object(forKey: consentKey))
        let beforeOptIn = (await transport.loadAttempts, await transport.saveAttempts)
        XCTAssertEqual([beforeOptIn.0, beforeOptIn.1], [0, 0])
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        let afterOptIn = (await transport.loadAttempts, await transport.saveAttempts)
        XCTAssertEqual([afterOptIn.0, afterOptIn.1], [1, 1])
    }

    @MainActor func testLazyClientConfigurationFailureIsReportedWithoutSavingOrStartingMonitor() async throws {
        let suite = "AtelierUnconfiguredClient-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory, defaults: defaults)
        let account = AccountController(configured: true, loadSavedIdentity: { nil }, saveIdentity: { _ in
            XCTFail("Do not save a new credential when the Cloud configuration prevents sign-in.")
        }, clearSavedIdentity: {}, defaults: defaults, notifications: NotificationCenter(), clientFactory: {
            throw CloudFailure.notProvisioned
        }, networkUpdates: {
            XCTFail("A failed client factory must not start the monitor.")
            return AsyncStream { $0.finish() }
        })
        await account.attach(store)
        XCTAssertEqual(store.error, CloudFailure.notProvisioned.localizedDescription)
        let identity = try AppleIdentity(userID: "synthetic-unconfigured")
        do {
            try await account.completeSignIn(with: identity)
            XCTFail("The sign-in action must surface the configuration failure.")
        } catch {
            XCTAssertEqual(error as? CloudFailure, .notProvisioned)
        }
        XCTAssertFalse(account.signedIn)
        XCTAssertFalse(account.enabled)
        XCTAssertFalse(account.canEnableSync)
        XCTAssertEqual(store.scope, "guest")
    }

    @MainActor func testConfirmedAppleRevocationSignsOutAtStartupOrForegroundEvenIfICloudFails() async throws {
        for atStartup in [true, false] {
            let f = try RevocationFixture()
            defer { f.cleanup() }
            let account = f.makeAccount()
            f.store.toggleRead(.text)
            let guest = try f.profileBytes("guest")
            var learner: Data?
            if !atStartup {
                await account.attach(f.store)
                XCTAssertEqual(f.store.scope, f.scope.id)
                f.store.set("pref/theme", "dark")
                learner = try f.profileBytes(f.scope.id)
                await f.transport.setAccountFailure(.recoverable(.accountCheck, retryAfter: nil))
            }
            let readCount = await f.transport.loadAttempts
            let writeCount = await f.transport.saveAttempts
            await f.credentials.set(.revoked)
            if atStartup { await account.attach(f.store) } else { await account.refresh() }

            XCTAssertEqual(f.clearAttempts, 1)
            XCTAssertNil(f.cachedUser)
            XCTAssertNil(f.defaults.object(forKey: "privateSyncConsentScopeID"))
            XCTAssertFalse(account.enabled)
            XCTAssertFalse(account.signedIn)
            XCTAssertFalse(account.ready)
            XCTAssertEqual(f.store.scope, "guest")
            XCTAssertEqual(try f.profileBytes("guest"), guest)
            if let learner { XCTAssertEqual(try f.profileBytes(f.scope.id), learner) }
            let loads = await f.transport.loadAttempts
            let writes = await f.transport.saveAttempts
            XCTAssertEqual([loads, writes], [readCount, writeCount])
        }
    }

    @MainActor func testRevocationDuringHeldSaveRetiresQueuedWorkAndPreservesBothLocalProfiles() async throws {
        let f = try RevocationFixture()
        defer { f.cleanup() }
        let account = f.makeAccount()
        f.store.toggleRead(.text)
        let guest = try f.profileBytes("guest")
        await account.attach(f.store)
        let base = try XCTUnwrap(f.store.loadSyncBase())
        f.store.set("pref/theme", "dark")
        await f.transport.pauseNextSave()
        let inFlight = Task { await account.sync() }
        _ = await f.transport.waitForPausedSave()
        f.store.toggleRead(.reading)
        let learner = try f.profileBytes(f.scope.id)
        let staleControl = account.syncPreferenceControl
        let readCount = await f.transport.loadAttempts
        let writeCount = await f.transport.saveAttempts
        await account.sync()
        await f.credentials.set(.revoked)
        await f.transport.setAccountFailure(.recoverable(.accountCheck, retryAfter: nil))
        await f.transport.resumeSave()
        await inFlight.value

        XCTAssertEqual(f.clearAttempts, 1)
        XCTAssertFalse(account.enabled)
        XCTAssertFalse(account.signedIn)
        XCTAssertFalse(account.ready)
        XCTAssertNil(account.setEnabled(true, from: staleControl))
        XCTAssertEqual(f.store.scope, "guest")
        XCTAssertEqual(try f.profileBytes("guest"), guest)
        XCTAssertEqual(try f.profileBytes(f.scope.id), learner)
        let loads = await f.transport.loadAttempts
        let writes = await f.transport.saveAttempts
        XCTAssertEqual([loads, writes], [readCount, writeCount])
        try f.store.activate(f.scope.id)
        XCTAssertEqual(try f.store.loadSyncBase(), base)
    }

    @MainActor func testDuplicateAppleNotificationsSignOutOnceAndFailedRemovalCannotRestoreOnLaunch() async throws {
        let f = try RevocationFixture()
        defer { f.cleanup() }
        let account = f.makeAccount()
        f.store.set("pref/language", "zh")
        await account.attach(f.store)
        await account.attach(f.store) // A second view attaches to the same account.
        let clearFailure = CocoaError(.fileWriteNoPermission)
        f.clearFailure = clearFailure
        f.store.set("pref/theme", "dark")
        let learner = try f.profileBytes(f.scope.id)
        let writesBefore = await f.transport.saveAttempts
        let readsBefore = await f.transport.loadAttempts
        f.postAppleRevocation()
        f.postAppleRevocation()
        let duplicates = await f.deliverNotifications()
        XCTAssertEqual(duplicates, 2, "One subscription captures each notification exactly once")
        XCTAssertEqual(f.clearAttempts, 1)
        XCTAssertEqual(f.cachedUser, f.identity.userID, "Injected removal failed")
        XCTAssertEqual(f.store.error, clearFailure.localizedDescription)
        XCTAssertEqual(f.store.scope, "guest")
        XCTAssertEqual(account.appleStatus, "Apple 应用登录已撤销")
        XCTAssertTrue(f.store.syncMessage.contains("本地学习记录已保留"))
        XCTAssertFalse(account.canEnableSync)
        XCTAssertFalse(account.signedIn)
        XCTAssertFalse(account.enabled)
        XCTAssertEqual(try f.profileBytes(f.scope.id), learner)

        let restarted = f.makeAccount()
        let store = StudyStore(directory: f.root, defaults: f.defaults)
        var guestReady = false
        await restarted.attach(store) { guestReady = true }
        XCTAssertTrue(guestReady)
        XCTAssertEqual(f.loadAttempts, 1, "Do not reload a revoked local credential on startup")
        XCTAssertFalse(restarted.signedIn)
        XCTAssertFalse(restarted.canEnableSync)
        XCTAssertEqual(store.scope, "guest")
        let afterLaunch = (await f.transport.loadAttempts, await f.transport.saveAttempts)
        XCTAssertEqual([afterLaunch.0, afterLaunch.1], [readsBefore, writesBefore])

        // A new controller in this process respects the stored state, and reauthorization does not restore old consent.
        f.beforeSaving = { throw clearFailure }
        do {
            try await restarted.completeSignIn(with: f.identity)
            XCTFail("Injected credential save should fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, clearFailure.localizedDescription)
        }
        XCTAssertFalse(restarted.signedIn)
        XCTAssertEqual(store.scope, "guest")
        f.beforeSaving = nil
        try await restarted.completeSignIn(with: f.identity)
        XCTAssertEqual(store.scope, f.scope.id)
        XCTAssertTrue(restarted.canEnableSync)
        XCTAssertFalse(restarted.enabled)
        XCTAssertNil(f.defaults.object(forKey: "privateSyncConsentScopeID"))
        let writesAfterSignIn = await f.transport.saveAttempts
        XCTAssertEqual(writesAfterSignIn, writesBefore)
        await restarted.setEnabled(true, from: restarted.syncPreferenceControl)?.value
        let writesAfterOptIn = await f.transport.saveAttempts
        XCTAssertEqual(writesAfterOptIn, writesBefore + 1)
    }

    @MainActor func testLateAppleRevocationResultCannotSignOutAReplacementIdentity() async throws {
        let f = try RevocationFixture()
        defer { f.cleanup() }
        let account = f.makeAccount()
        await account.attach(f.store)
        let staleControl = account.syncPreferenceControl
        await f.credentials.set(.revoked)
        await f.credentials.pauseNextCheck()
        let oldRefresh = Task { await account.refresh() }
        await f.credentials.waitForPausedCheck()

        let replacement = try AppleIdentity(userID: "synthetic-replacement-user")
        let replacementScope = CloudScope(identity: replacement, iCloudAccountID: "test-icloud", storeID: "atelier-learner-v1")
        await f.credentials.set(.authorized)
        await f.transport.setRecord(nil) // The fake now serves the new, empty scope.
        f.beforeSaving = {
            XCTAssertFalse(account.enabled)
            XCTAssertNil(f.defaults.object(forKey: "privateSyncConsentScopeID"))
        }
        defer { f.beforeSaving = nil }
        let reads = await f.transport.loadAttempts
        let writes = await f.transport.saveAttempts
        try await account.completeSignIn(with: replacement)
        await f.credentials.resumeCheck()
        await oldRefresh.value

        XCTAssertEqual(f.clearAttempts, 0)
        XCTAssertEqual(f.cachedUser, replacement.userID)
        XCTAssertFalse(account.enabled)
        XCTAssertTrue(account.signedIn)
        XCTAssertTrue(account.ready)
        XCTAssertEqual(f.store.scope, replacementScope.id)
        XCTAssertNil(f.store.error)
        XCTAssertNil(account.setEnabled(true, from: staleControl))
        let afterReads = await f.transport.loadAttempts
        let afterWrites = await f.transport.saveAttempts
        XCTAssertEqual([afterReads, afterWrites], [reads, writes])
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        let optedIn = (await f.transport.loadAttempts, await f.transport.saveAttempts)
        let savedScope = await f.transport.record?.revision.scopeID
        XCTAssertEqual([optedIn.0, optedIn.1], [reads + 1, writes + 1])
        XCTAssertEqual(savedScope, replacementScope.id)
    }

    @MainActor func testQueuedAppleNotificationFollowsSignInLifetimeWithoutAStudyView() async throws {
        for sameIdentity in [true, false] {
            let f = try RevocationFixture()
            defer { f.cleanup() }
            let account = f.makeAccount()
            await account.attach(f.store)
            let newIdentity = sameIdentity ? f.identity : try AppleIdentity(userID: "synthetic-other-user")
            let reads = await f.transport.loadAttempts
            let writes = await f.transport.saveAttempts
            // NotificationCenter delivers to the old subscription while the new credential is being saved.
            f.beforeSaving = { f.postAppleRevocation() }
            try await account.completeSignIn(with: newIdentity)
            f.beforeSaving = nil
            let stale = await f.deliverNotifications()
            XCTAssertEqual(stale, 1)
            XCTAssertEqual(f.cachedUser, newIdentity.userID)
            XCTAssertEqual(f.clearAttempts, 0)
            XCTAssertTrue(account.signedIn)
            XCTAssertFalse(account.enabled)
            let afterSignIn = (await f.transport.loadAttempts, await f.transport.saveAttempts)
            XCTAssertEqual([afterSignIn.0, afterSignIn.1], [reads, writes])

            f.postAppleRevocation()
            await account.refresh() // Ordinary refresh is not a new sign-in.
            let current = await f.deliverNotifications()
            XCTAssertEqual(current, 1)
            XCTAssertEqual(f.clearAttempts, 1)
            XCTAssertFalse(account.signedIn)
            XCTAssertEqual(f.store.scope, "guest")
        }
    }

    @MainActor func testICloudChangeTransferAndTemporaryAppleCheckDoNotRevokeLocalConsent() async throws {
        let f = try RevocationFixture()
        defer { f.cleanup() }
        let account = f.makeAccount()
        await account.attach(f.store)
        let writes = await f.transport.saveAttempts
        await f.transport.setICloud(.noAccount)
        await account.accountNotification()
        XCTAssertEqual(f.store.scope, "guest")
        XCTAssertTrue(account.signedIn)
        XCTAssertFalse(account.ready)

        await f.credentials.setFailure(.recoverable(.identityCheck, retryAfter: nil))
        await account.refresh()
        XCTAssertTrue(account.signedIn)
        XCTAssertEqual(f.store.error, CloudFailure.recoverable(.identityCheck, retryAfter: nil).localizedDescription)

        await f.credentials.setFailure(nil)
        await f.credentials.set(.transferred)
        await account.refresh()
        XCTAssertFalse(account.signedIn)
        XCTAssertTrue(account.appleStatus.contains("ownership changed"))
        XCTAssertTrue(account.enabled)
        XCTAssertEqual(f.defaults.string(forKey: "privateSyncConsentScopeID"), f.scope.id)
        XCTAssertEqual(f.cachedUser, f.identity.userID)
        XCTAssertEqual(f.clearAttempts, 0)
        let after = await f.transport.saveAttempts
        XCTAssertEqual(after, writes)
    }

    @MainActor func testCloudOffStartupUsesGuestStudyWithoutLoadingAppleIdentity() async throws {
        let suite = "AtelierLocalOnly-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = StudyStore(directory: directory, defaults: defaults)
        let plan = try XCTUnwrap(store.plan)
        let notifications = NotificationCenter()
        let account = AccountController(configured: false, loadSavedIdentity: {
            XCTFail("Cloud-off startup should not access Apple identity")
            return nil
        }, saveIdentity: { _ in
            XCTFail("Cloud-off must not save an Apple identity")
        }, clearSavedIdentity: {
            XCTFail("Cloud-off startup should not access Apple identity")
        }, notifications: notifications, dispatchAccountEvent: { _ in
            XCTFail("Cloud-off startup should not observe Apple revocation")
        }, clientFactory: {
            XCTFail("Cloud-off must not construct an iCloud client")
            throw CloudFailure.notProvisioned
        }, networkUpdates: {
            XCTFail("Cloud-off must not start a network monitor")
            return AsyncStream { $0.finish() }
        })

        var guestReady = false
        await account.attach(store) { guestReady = true }
        try await account.completeSignIn(with: AppleIdentity(userID: "synthetic-unused"))
        notifications.post(name: AppleIdentityProvider.credentialRevokedNotification, object: nil)
        notifications.post(name: CloudKitRecordStore.accountChangedNotification, object: nil)

        XCTAssertTrue(guestReady)
        XCTAssertEqual(store.scope, "guest")
        XCTAssertEqual(store.plan, plan)
        XCTAssertNil(store.error)
    }

    @MainActor func testNetworkFailureWithRetryAfterKeepsOfflineEditAndReportsPending() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierOffline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
        var now = ContinuousClock().now
        let (store, account, transport, scope) = try await setup(directory, now: { now })
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        account.networkAvailabilityChanged(false)
        store.set("pref/theme", "dark")
        let attemptsBefore = await transport.saveAttempts
        await transport.pauseAccountCheck(after: 2)
        await transport.failNextWrite(with: .recoverable(.network, retryAfter: 12))
        let inFlight = Task { await account.sync() }
        await transport.waitForPausedAccountCheck()
        await account.sync()
        await transport.resumeAccountCheck()
        await inFlight.value
        XCTAssertEqual(store.theme, "dark")
        XCTAssertEqual(store.scope, scope.id)
        XCTAssertTrue(store.syncMessage.contains("changes saved here"))
        XCTAssertTrue(store.syncMessage.contains("try Sync now later"))
        XCTAssertNil(store.error, "A known network interruption does not need a blocking alert")

        let attempts = await transport.saveAttempts
        XCTAssertEqual(attempts, attemptsBefore + 1, "A queued sync must not retry before the supplied delay")
        XCTAssertNil(account.networkAvailabilityChanged(true), "Reconnecting must not ignore the supplied retry delay")
        account.setEnabled(false, from: account.syncPreferenceControl)
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        let afterFreshOptIn = await transport.saveAttempts
        XCTAssertEqual(afterFreshOptIn, attempts, "A fresh opt-in must still honor the server retry delay.")
        await account.refresh()
        let afterReconnect = await transport.saveAttempts
        XCTAssertEqual(afterReconnect, attempts)
        XCTAssertTrue(store.syncMessage.contains("try Sync now later"))
        now = now.advanced(by: .seconds(12))
        await account.refresh()
        let afterDelay = await transport.saveAttempts
        XCTAssertEqual(afterDelay, attempts + 1)
        XCTAssertTrue(store.syncMessage.hasPrefix("Synced"))
    }

    @MainActor func testWelcomeUsesLocalGuestEligibilityBeforeCloudAccountCheck() async throws {
        let previousSyncSetting = UserDefaults.standard.object(forKey: "privateSyncEnabled")
        UserDefaults.standard.set(true, forKey: "privateSyncEnabled")
        defer { UserDefaults.standard.set(previousSyncSetting, forKey: "privateSyncEnabled") }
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

            account.networkAvailabilityChanged(false)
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
            await transport.setAccountFailure(nil)
            XCTAssertNil(account.networkAvailabilityChanged(true), "A first launch without a verified scope must not auto-sync")
            XCTAssertFalse(account.ready)
            XCTAssertEqual(store.scope, "guest")
            let saves = await transport.saveCount()
            XCTAssertEqual(saves, 0)
        }
    }

    @MainActor func testPendingWriteUploadsOnReconnectBeforeReceiverForeground() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierReconnect-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
        let (sender, account, transport, _) = try await setup(root.appendingPathComponent("sender"))
        sender.set("pref/theme", "dark")
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        let identity = try AppleIdentity(userID: "test-app-identity")
        let receiver = StudyStore(directory: root.appendingPathComponent("receiver"))
        let receivingAccount = AccountController(client: AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport),
                                                 identity: identity, configured: true)
        await receivingAccount.attach(receiver)
        XCTAssertEqual(receiver.theme, "dark")

        account.networkAvailabilityChanged(false)
        await transport.failNextWrite(with: .recoverable(.network, retryAfter: nil))
        sender.set("pref/theme", "light")
        await account.sync()
        XCTAssertEqual(sender.theme, "light")
        XCTAssertTrue(sender.syncMessage.contains("will retry on reconnect"))
        XCTAssertNil(sender.error)
        let beforeReconnect = await transport.saveCount()
        await account.networkAvailabilityChanged(true)?.value
        XCTAssertNil(account.networkAvailabilityChanged(true))

        let afterReconnect = await transport.saveCount()
        XCTAssertEqual(afterReconnect, beforeReconnect + 1, "One connectivity restoration should upload once without foregrounding the sender")
        XCTAssertEqual(receiver.theme, "dark", "The receiver does not subscribe to live updates")
        await receivingAccount.refresh()
        XCTAssertEqual(receiver.theme, "light", "The receiver should pull the acknowledged edit when foregrounded")
    }

    @MainActor func testReconnectBeforeTheWriteFailureReturnsStillRetriesOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierReconnect-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
        let (store, account, transport, _) = try await setup(directory)
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        store.set("pref/theme", "dark")
        let initialAttempts = await transport.saveAttempts
        account.networkAvailabilityChanged(false)
        await transport.pauseAccountCheck()
        await transport.failNextWrite(with: .recoverable(.network, retryAfter: nil))
        let inFlight = Task { await account.sync() }
        await transport.waitForPausedAccountCheck()
        XCTAssertNil(account.networkAvailabilityChanged(true), "The first failure has not returned yet")
        await transport.resumeAccountCheck()
        await inFlight.value
        XCTAssertTrue(store.syncMessage.hasPrefix("Synced"))
        XCTAssertNil(store.error)
        let attempts = await transport.saveAttempts
        XCTAssertEqual(attempts, initialAttempts + 2, "One failed operation and one successful retry")
    }

    @MainActor func testReconnectReverifiesAfterOfflineForegroundCheckFails() async throws {
        for accountChanged in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierReconnect-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
            let (store, account, transport, scope) = try await setup(directory)
            await account.setEnabled(true, from: account.syncPreferenceControl)?.value
            account.networkAvailabilityChanged(false)
            await transport.failNextWrite(with: .recoverable(.network, retryAfter: nil))
            store.set("pref/theme", "dark")
            await account.sync()
            let attempts = await transport.saveAttempts

            await transport.setAccountFailure(.recoverable(.identityCheck, retryAfter: nil))
            await account.refresh()
            XCTAssertFalse(account.ready)
            XCTAssertEqual(store.theme, "dark")
            await transport.setAccountFailure(nil)
            if accountChanged { await transport.setICloud(.available(accountID: "new-synthetic-icloud")) }
            await account.networkAvailabilityChanged(true)?.value

            let finalAttempts = await transport.saveAttempts
            if accountChanged {
                XCTAssertEqual(finalAttempts, attempts)
                XCTAssertFalse(account.ready)
                XCTAssertEqual(store.scope, "guest")
                XCTAssertEqual(store.error, CloudFailure.accountChanged.localizedDescription)
                try store.activate(scope.id)
            } else {
                XCTAssertEqual(finalAttempts, attempts + 1)
                XCTAssertTrue(account.ready)
                XCTAssertEqual(store.scope, scope.id)
                XCTAssertTrue(store.syncMessage.hasPrefix("Synced"))
                XCTAssertNil(store.error)
            }
            XCTAssertEqual(store.theme, "dark")
        }
    }

    @MainActor func testPausingDuringReconnectVerificationStopsThePendingWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierReconnect-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
        let (store, account, transport, _) = try await setup(directory)
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        account.networkAvailabilityChanged(false)
        await transport.failNextWrite(with: .recoverable(.network, retryAfter: nil))
        store.set("pref/theme", "dark")
        await account.sync()
        let attempts = await transport.saveAttempts

        await transport.pauseAccountCheck(after: 2)
        let retry = try XCTUnwrap(account.networkAvailabilityChanged(true))
        await transport.waitForPausedAccountCheck()
        account.setEnabled(false, from: account.syncPreferenceControl)
        await transport.resumeAccountCheck()
        await retry.value

        let finalAttempts = await transport.saveAttempts
        XCTAssertEqual(finalAttempts, attempts, "The pre-write verification must see cancellation")
        XCTAssertEqual(store.theme, "dark")
        XCTAssertTrue(store.syncMessage.hasPrefix("Sync paused"))
        XCTAssertNil(store.error)
    }

    @MainActor func testReconnectRetryDoesNotWriteAfterPauseSignOutAccountSwitchOrPermanentError() async throws {
        enum Scenario: CaseIterable { case pause, signOut, accountSwitch, permissionDenied }
        for scenario in Scenario.allCases {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierReconnect-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
            let (store, account, transport, scope) = try await setup(directory)
            await account.setEnabled(true, from: account.syncPreferenceControl)?.value
            account.networkAvailabilityChanged(false)
            let failure = scenario == .permissionDenied ? CloudFailure.permissionDenied : .recoverable(.network, retryAfter: nil)
            await transport.failNextWrite(with: failure)
            store.set("pref/theme", "dark")
            await account.sync()
            let attempts = await transport.saveAttempts
            switch scenario {
            case .pause: account.setEnabled(false, from: account.syncPreferenceControl)
            case .signOut: await account.signOut()
            case .accountSwitch: await transport.setICloud(.available(accountID: "other-synthetic-icloud"))
            case .permissionDenied: break
            }
            await account.networkAvailabilityChanged(true)?.value
            let finalAttempts = await transport.saveAttempts
            XCTAssertEqual(finalAttempts, attempts, "\(scenario) must not permit a retry write")
            switch scenario {
            case .pause:
                XCTAssertFalse(account.enabled)
                XCTAssertEqual(store.scope, scope.id)
            case .signOut:
                XCTAssertFalse(account.signedIn)
                XCTAssertEqual(store.scope, "guest")
            case .accountSwitch:
                XCTAssertFalse(account.ready)
                XCTAssertEqual(store.scope, "guest")
                XCTAssertEqual(store.error, CloudFailure.accountChanged.localizedDescription)
            case .permissionDenied:
                XCTAssertEqual(store.error, failure.localizedDescription)
            }
            try store.activate(scope.id)
            XCTAssertEqual(store.theme, "dark", "\(scenario) must preserve the original profile's saved edit")
        }
    }

    @MainActor func testSignOutRevokesBeforeCredentialClearAndRejectsLateSettingsControl() async throws {
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer { UserDefaults.standard.set(previous, forKey: syncKey) }
        let clearFailure = CocoaError(.fileWriteNoPermission)
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        for clearingFails in [false, true] {
            let suite = "AtelierSignOutRevocation-\(UUID().uuidString)"
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer {
                try? FileManager.default.removeItem(at: root)
                defaults.removePersistentDomain(forName: suite)
            }
            defaults.set("synthetic-sign-out-device", forKey: "replicaDevice")
            UserDefaults.standard.removeObject(forKey: syncKey)
            let identity = try AppleIdentity(userID: "synthetic-sign-out-x")
            let scope = CloudScope(identity: identity, iCloudAccountID: "test-icloud", storeID: "atelier-learner-v1")
            let transport = FakePrivateStore()
            await transport.setRecord(try existingConsentFixtureRecord(for: scope))
            let client = AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport)
            var revokedBeforeClear = false
            let account = AccountController(client: client, identity: identity, configured: true, clearSavedIdentity: {
                revokedBeforeClear = UserDefaults.standard.object(forKey: syncKey) == nil
                if clearingFails { throw clearFailure }
            })
            let store = StudyStore(directory: root, defaults: defaults, now: { day })
            store.toggleRead(.text)
            let guest = root.appendingPathComponent("\(StudyStore.digest("guest")).json")
            let guestBytes = try Data(contentsOf: guest)
            await account.attach(store)
            XCTAssertEqual(store.scope, scope.id)
            await account.setEnabled(true, from: account.syncPreferenceControl)?.value
            XCTAssertTrue(account.enabled)
            let initialSaves = await transport.saveAttempts
            XCTAssertEqual(initialSaves, 1)

            let staleControl = account.syncPreferenceControl
            store.toggleRead(.reading)
            let profile = root.appendingPathComponent("\(StudyStore.digest(scope.id)).json")
            let profileBytes = try Data(contentsOf: profile)
            account.schedule()
            account.networkAvailabilityChanged(false)
            await transport.failNextWrite(with: .recoverable(.network, retryAfter: nil))
            await account.sync()
            await transport.pauseAccountCheck(after: 2)
            let retry = try XCTUnwrap(account.networkAvailabilityChanged(true))
            await transport.waitForPausedAccountCheck()
            await account.sync() // Queue a second pass while the reconnect waits before save.
            let beforeSignOut = (await transport.loadAttempts, await transport.saveAttempts)
            let saved = await transport.record
            let appleStatus = account.appleStatus
            let wasReady = account.ready

            await account.signOut()
            XCTAssertNil(account.setEnabled(true, from: staleControl))
            await transport.resumeAccountCheck()
            await retry.value
            XCTAssertTrue(revokedBeforeClear)
            XCTAssertNil(UserDefaults.standard.object(forKey: syncKey))
            XCTAssertFalse(account.enabled)
            XCTAssertEqual(account.signedIn, clearingFails)
            XCTAssertEqual(store.scope, clearingFails ? scope.id : "guest")
            XCTAssertEqual(store.error, clearingFails ? clearFailure.localizedDescription : nil)
            if clearingFails {
                XCTAssertEqual(account.appleStatus, appleStatus)
                XCTAssertEqual(account.ready, wasReady)
            }
            let afterSignOut = (await transport.loadAttempts, await transport.saveAttempts)
            let afterRecord = await transport.record
            XCTAssertEqual(afterSignOut.0, beforeSignOut.0)
            XCTAssertEqual(afterSignOut.1, beforeSignOut.1)
            XCTAssertEqual(afterRecord, saved)

            if clearingFails {
                let changedScope = CloudScope(identity: identity, iCloudAccountID: "changed-test-icloud", storeID: "atelier-learner-v1")
                await transport.setRecord(try existingConsentFixtureRecord(for: changedScope))
                await transport.setICloud(.available(accountID: "changed-test-icloud"))
                await account.refresh()
                XCTAssertEqual(store.scope, changedScope.id)
                XCTAssertNil(account.setEnabled(true, from: staleControl))
                XCTAssertFalse(account.enabled)
                let laterAttempts = await transport.saveAttempts
                XCTAssertEqual(laterAttempts, beforeSignOut.1)
            }

            let successor = try AppleIdentity(userID: "synthetic-sign-out-y")
            let laterScope = CloudScope(identity: successor, iCloudAccountID: "next-test-icloud", storeID: "atelier-learner-v1")
            let laterTransport = FakePrivateStore()
            let laterRecord = try existingConsentFixtureRecord(for: laterScope)
            await laterTransport.setICloud(.temporarilyUnavailable)
            await laterTransport.setRecord(laterRecord)
            let laterClient = AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: laterTransport)
            let later = AccountController(client: laterClient, identity: successor, configured: true)
            let reopened = StudyStore(directory: root, defaults: defaults, now: { day })
            await later.attach(reopened)
            XCTAssertFalse(later.ready)
            XCTAssertEqual(reopened.scope, "guest")
            XCTAssertNil(later.setEnabled(true, from: later.syncPreferenceControl))
            XCTAssertFalse(later.enabled, "An unverified guest must not turn sync on.")
            await laterTransport.setICloud(.available(accountID: "next-test-icloud"))
            await later.refresh()
            XCTAssertTrue(later.ready)
            XCTAssertEqual(reopened.scope, laterScope.id)
            XCTAssertFalse(later.enabled)
            let laterLoads = await laterTransport.loadAttempts
            let laterSaves = await laterTransport.saveAttempts
            let afterRecoveryRecord = await laterTransport.record
            XCTAssertEqual(laterLoads, 0)
            XCTAssertEqual(laterSaves, 0)
            XCTAssertEqual(afterRecoveryRecord, laterRecord)
            XCTAssertEqual(try Data(contentsOf: guest), guestBytes)
            XCTAssertEqual(try Data(contentsOf: profile), profileBytes)

            await later.setEnabled(true, from: later.syncPreferenceControl)?.value
            let explicitSaves = await laterTransport.saveAttempts
            XCTAssertEqual(explicitSaves, 1, "The freshly verified profile can still opt in explicitly.")
        }
    }

    @MainActor func testCurrentOfflineSwitchCanWithdrawSavedSync() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierOfflineWithdrawal-\(UUID().uuidString)")
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.set(previous, forKey: syncKey)
        }
        let (store, account, transport, scope) = try await setup(directory)
        await transport.setRecord(try existingConsentFixtureRecord(for: scope))
        store.toggleRead(.text)
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        let profile = directory.appendingPathComponent("\(StudyStore.digest(scope.id)).json")
        let bytes = try Data(contentsOf: profile)
        let initialLoads = await transport.loadAttempts
        let initialSaves = await transport.saveAttempts
        XCTAssertEqual(initialSaves, 1)

        await transport.setICloud(.temporarilyUnavailable)
        await account.refresh()
        XCTAssertTrue(account.enabled)
        XCTAssertFalse(account.canEnableSync)
        XCTAssertEqual(store.scope, "guest")
        XCTAssertNil(account.setEnabled(false, from: account.syncPreferenceControl))
        XCTAssertNil(UserDefaults.standard.object(forKey: syncKey))
        await transport.setICloud(.available(accountID: "test-icloud"))
        await account.refresh()
        XCTAssertFalse(account.enabled)
        XCTAssertTrue(account.canEnableSync)
        XCTAssertTrue(store.completed(.text))
        let finalLoads = await transport.loadAttempts
        let finalSaves = await transport.saveAttempts
        XCTAssertEqual(finalLoads, initialLoads)
        XCTAssertEqual(finalSaves, initialSaves)
        XCTAssertEqual(try Data(contentsOf: profile), bytes)
    }

    @MainActor func testEarlierOffControlWithdrawsSameDecisionAfterGuestFallback() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDelayedOff-\(UUID().uuidString)")
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.set(previous, forKey: syncKey)
        }
        let (store, account, transport, scope) = try await setup(directory)
        await transport.setRecord(try existingConsentFixtureRecord(for: scope))
        store.toggleRead(.text)
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        let oldControl = account.syncPreferenceControl
        let initialLoads = await transport.loadAttempts
        let initialSaves = await transport.saveAttempts
        XCTAssertEqual(initialSaves, 1)

        await transport.setICloud(.temporarilyUnavailable)
        await account.refresh()
        XCTAssertEqual(store.scope, "guest")
        XCTAssertNotEqual(account.syncPreferenceControl, oldControl)
        XCTAssertTrue(account.enabled)
        XCTAssertNil(account.setEnabled(false, from: oldControl))
        XCTAssertNil(UserDefaults.standard.object(forKey: syncKey), "The displayed off action must still withdraw the same saved decision.")
        await transport.setICloud(.available(accountID: "test-icloud"))
        await account.refresh()
        XCTAssertFalse(account.enabled)
        XCTAssertEqual(store.scope, scope.id)
        XCTAssertTrue(store.completed(.text))
        let afterRecoveryLoads = await transport.loadAttempts
        let afterRecoverySaves = await transport.saveAttempts
        XCTAssertEqual(afterRecoveryLoads, initialLoads)
        XCTAssertEqual(afterRecoverySaves, initialSaves)
        guard !account.enabled else { return }

        XCTAssertNil(account.setEnabled(true, from: oldControl))
        XCTAssertFalse(account.enabled, "The retired control cannot enable sync after revocation.")
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        XCTAssertTrue(account.enabled)
        XCTAssertNil(account.setEnabled(false, from: oldControl))
        XCTAssertTrue(account.enabled, "The retired control cannot withdraw a later explicit opt-in.")
    }

    @MainActor func testFreshOptInDoesNotAuthorizeChangingPairDuringVerification() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierOptInPair-\(UUID().uuidString)")
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.set(previous, forKey: syncKey)
        }
        let (store, account, transport, original) = try await setup(directory)
        store.toggleRead(.text)
        let originalFile = directory.appendingPathComponent("\(StudyStore.digest(original.id)).json")
        let originalBytes = try Data(contentsOf: originalFile)
        let displayedControl = account.syncPreferenceControl
        let newICloud = "different-synthetic-icloud"
        let identity = try AppleIdentity(userID: "test-app-identity")
        let other = CloudScope(identity: identity, iCloudAccountID: newICloud, storeID: "atelier-learner-v1")
        let existing = try existingConsentFixtureRecord(for: other)

        // Settings still shows A, but the next account verification will observe B.
        await transport.setRecord(existing)
        await transport.setICloud(.available(accountID: newICloud))
        await transport.pauseAccountCheck()
        XCTAssertEqual(store.scope, original.id)
        XCTAssertTrue(account.canEnableSync)
        let enable = try XCTUnwrap(account.setEnabled(true, from: displayedControl))
        await transport.waitForPausedAccountCheck()
        XCTAssertNotNil(pendingCancelID(account))
        await transport.resumeAccountCheck()
        await enable.value
        XCTAssertEqual(store.scope, other.id)
        XCTAssertTrue(account.ready)
        XCTAssertEqual(account.syncSettingsPresentation,
                       .preference(isOn: false, isAvailable: true, control: account.syncPreferenceControl))
        XCTAssertFalse(account.enabled, "An opt-in shown for A must not authorize B.")
        XCTAssertNil(UserDefaults.standard.object(forKey: syncKey))
        let changedLoads = await transport.loadAttempts
        let changedSaves = await transport.saveAttempts
        let afterVerification = await transport.record
        XCTAssertEqual(changedLoads, 0)
        XCTAssertEqual(changedSaves, 0)
        XCTAssertEqual(afterVerification, existing)
        XCTAssertEqual(try Data(contentsOf: originalFile), originalBytes)
        guard !account.enabled else { return }

        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        XCTAssertTrue(account.enabled)
        let explicitSaves = await transport.saveAttempts
        XCTAssertEqual(explicitSaves, 1, "B can still opt in explicitly after it is verified.")
    }

    @MainActor func testPresentedPendingOptInCanBeCanceledWhileVerificationIsHeld() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierOptInRevoked-\(UUID().uuidString)")
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.set(previous, forKey: syncKey)
        }
        let (store, account, transport, scope) = try await setup(directory)
        await transport.setRecord(try existingConsentFixtureRecord(for: scope))
        await transport.pauseAccountCheck()
        guard case .preference(false, true, let control) = account.syncSettingsPresentation else {
            return XCTFail("The verified off switch must be available.")
        }
        let enable = try XCTUnwrap(account.setEnabled(true, from: control))
        let visibleCancel = pendingCancelID(account)
        XCTAssertNotNil(visibleCancel, "The request must be visible before the verification task runs.")
        await transport.waitForPausedAccountCheck()
        XCTAssertEqual(visibleCancel, pendingCancelID(account))
        XCTAssertFalse(account.enabled, "Opt-in must not take effect before verification.")
        XCTAssertNil(UserDefaults.standard.object(forKey: syncKey))
        if let visibleCancel { account.cancelSyncOptIn(visibleCancel) }
        XCTAssertEqual(account.syncSettingsPresentation,
                       .preference(isOn: false, isAvailable: false, control: account.syncPreferenceControl))
        await transport.resumeAccountCheck()
        await enable.value

        XCTAssertTrue(account.ready)
        XCTAssertEqual(store.scope, scope.id)
        XCTAssertEqual(account.syncSettingsPresentation,
                       .preference(isOn: false, isAvailable: true, control: account.syncPreferenceControl))
        XCTAssertNil(UserDefaults.standard.object(forKey: syncKey))
        let finalLoads = await transport.loadAttempts
        let finalSaves = await transport.saveAttempts
        XCTAssertEqual(finalLoads, 0)
        XCTAssertEqual(finalSaves, 0)
    }

    @MainActor func testPresentedPendingOptInEndsOnVerificationErrorOrSuccess() async throws {
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer { UserDefaults.standard.set(previous, forKey: syncKey) }
        let failure = CloudFailure.permissionDenied
        for fail in [true, false] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierPendingOutcome-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let (store, account, transport, scope) = try await setup(directory)
            await transport.setRecord(try existingConsentFixtureRecord(for: scope))
            await transport.setAccountFailure(fail ? failure : nil)
            await transport.pauseAccountCheck()
            guard case .preference(false, true, let control) = account.syncSettingsPresentation else {
                return XCTFail("The verified off display must offer opt-in.")
            }
            let enable = try XCTUnwrap(account.setEnabled(true, from: control))
            await transport.waitForPausedAccountCheck()
            let oldCancel = pendingCancelID(account)
            XCTAssertNotNil(oldCancel)
            XCTAssertFalse(account.enabled)
            await transport.resumeAccountCheck()
            await enable.value

            if let oldCancel { account.cancelSyncOptIn(oldCancel) }
            XCTAssertEqual(account.syncSettingsPresentation,
                           .preference(isOn: !fail, isAvailable: !fail, control: account.syncPreferenceControl))
            XCTAssertEqual(UserDefaults.standard.string(forKey: syncKey), fail ? nil : scope.id)
            XCTAssertEqual(store.error, fail ? failure.localizedDescription : nil)
            let loads = await transport.loadAttempts
            let saves = await transport.saveAttempts
            XCTAssertEqual(loads, fail ? 0 : 1)
            XCTAssertEqual(saves, fail ? 0 : 1)
        }
    }

    @MainActor func testCompetingVerificationOrSignOutRetiresOnlyItsOwnPendingControl() async throws {
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer { UserDefaults.standard.set(previous, forKey: syncKey) }
        for signOut in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierPendingSuperseded-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let (store, account, transport, scope) = try await setup(directory)
            await transport.setRecord(try existingConsentFixtureRecord(for: scope))
            await transport.pauseAccountCheck()
            let original = try XCTUnwrap(account.setEnabled(true, from: account.syncPreferenceControl))
            await transport.waitForPausedAccountCheck()
            let staleCancel = pendingCancelID(account)
            XCTAssertNotNil(staleCancel)
            if signOut { await account.signOut() } else { await account.refresh() }
            XCTAssertEqual(account.syncSettingsPresentation,
                           .preference(isOn: false, isAvailable: !signOut, control: account.syncPreferenceControl))

            if !signOut {
                let later = account.setEnabled(true, from: account.syncPreferenceControl)
                XCTAssertNotNil(later)
                let currentCancel = pendingCancelID(account)
                XCTAssertNotNil(currentCancel)
                XCTAssertNotEqual(currentCancel, staleCancel)
                if let staleCancel { account.cancelSyncOptIn(staleCancel) }
                XCTAssertEqual(pendingCancelID(account), currentCancel)
                await later?.value
            }
            await transport.resumeAccountCheck()
            await original.value
            if let staleCancel { account.cancelSyncOptIn(staleCancel) }

            XCTAssertEqual(store.scope, signOut ? "guest" : scope.id)
            XCTAssertEqual(account.syncSettingsPresentation,
                           .preference(isOn: !signOut, isAvailable: !signOut, control: account.syncPreferenceControl))
            XCTAssertEqual(UserDefaults.standard.string(forKey: syncKey), signOut ? nil : scope.id)
            let saves = await transport.saveAttempts
            XCTAssertEqual(saves, signOut ? 0 : 1)
        }
    }

    @MainActor private func pendingCancelID(_ account: AccountController) -> UUID? {
        guard case .verifying(let cancelID) = account.syncSettingsPresentation else { return nil }
        return cancelID
    }

    private func existingConsentFixtureRecord(for scope: CloudScope) throws -> VersionedRecord {
        VersionedRecord(payload: try JSONEncoder().encode(Replica()), schemaVersion: CloudProjection.schema,
                        revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("existing".utf8)))
    }

    @MainActor func testForegroundVerificationSupersedesLaunchWithoutAccountChangeAlert() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierAccountCheck-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID")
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
            defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
            let (store, account, transport, oldScope) = try await setup(directory)
            store.set("pref/theme", "dark")
            await account.setEnabled(true, from: account.syncPreferenceControl)?.value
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
            if switchesAccount {
                XCTAssertFalse(account.enabled)
                let writesBeforeOptIn = await transport.saveCount()
                let remoteBeforeOptIn = await transport.record
                XCTAssertEqual(writesBeforeOptIn, initialWrites)
                XCTAssertNil(remoteBeforeOptIn)
                await account.setEnabled(true, from: account.syncPreferenceControl)?.value
            }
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

    @MainActor private func setup(_ directory: URL, now: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now })
        async throws -> (StudyStore, AccountController, FakePrivateStore, CloudScope) {
        UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID")
        let transport = FakePrivateStore()
        let identity = try AppleIdentity(userID: "test-app-identity")
        let client = AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport)
        let state = try await client.refreshAccount(identity: identity, storeID: "atelier-learner-v1")
        let scope = try XCTUnwrap(state.scope)
        let store = StudyStore(directory: directory)
        let account = AccountController(client: client, identity: identity, configured: true, clearSavedIdentity: {}, now: now)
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
            UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID")
        }
        let (first, firstAccount, transport, scope) = try await setup(root.appendingPathComponent("first"))
        let firstPlan = try XCTUnwrap(first.plan)
        let firstWord = firstPlan.words[0]
        let secondWord = firstPlan.words[1]
        first.set("pref/rate", 1.25)
        first.review(firstWord)
        await firstAccount.setEnabled(true, from: firstAccount.syncPreferenceControl)?.value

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
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
        let (store, account, transport, scope) = try await setup(directory)
        store.set("pref/theme", "dark")
        var remote = Replica()
        try remote.set("pref/language", "zh", device: "other-device")
        await transport.setConflict(VersionedRecord(payload: try JSONEncoder().encode(remote), schemaVersion: CloudProjection.schema,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("remote".utf8))))
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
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

    @MainActor func testMismatchedSaveReplyLeavesTheAcknowledgedBaseUnchanged() async throws {
        enum Reply: CaseIterable { case futureSchema, matchesLaterEdit, differentProgress }
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer { UserDefaults.standard.set(previous, forKey: syncKey) }
        for variant in Reply.allCases {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSaveReply-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let (store, account, transport, scope) = try await setup(directory)
            let course = try XCTUnwrap(store.curriculum)
            await transport.setRecord(try existingConsentFixtureRecord(for: scope))
            await account.setEnabled(true, from: account.syncPreferenceControl)?.value
            let priorBase = try XCTUnwrap(store.loadSyncBase())
            let initialAttempts = await transport.saveAttempts
            XCTAssertEqual(initialAttempts, 1)

            store.set("pref/theme", "dark")
            await transport.pauseNextSave()
            let pending = Task { await account.sync() }
            let sent = await transport.waitForPausedSave()
            let reply: VersionedRecord
            do {
                switch variant {
                case .futureSchema:
                    reply = VersionedRecord(payload: sent.payload, schemaVersion: sent.schemaVersion + 1, revision: sent.revision)
                case .matchesLaterEdit:
                    store.set("pref/language", "zh")
                    let later = try CloudProjection.export(store.replica, curriculum: course)
                    reply = VersionedRecord(payload: try JSONEncoder().encode(later), schemaVersion: sent.schemaVersion, revision: sent.revision)
                case .differentProgress:
                    var other = try JSONDecoder().decode(Replica.self, from: sent.payload)
                    try other.set("pref/language", "zh", device: "fixture")
                    reply = VersionedRecord(payload: try JSONEncoder().encode(other), schemaVersion: sent.schemaVersion, revision: sent.revision)
                }
            } catch {
                await transport.resumeSave()
                await pending.value
                throw error
            }
            let local = store.replica.entries
            await transport.resumeSave(reply: reply)
            await pending.value
            let attempts = await transport.saveAttempts
            XCTAssertEqual(attempts, initialAttempts + 1, "\(variant) must not drive a retry")
            XCTAssertEqual(try store.loadSyncBase(), priorBase, "\(variant) must not advance the base")
            XCTAssertEqual(store.replica.entries, local, "\(variant) must preserve local edits")
            XCTAssertEqual(store.syncMessage, "Not synced · local changes remain pending", "\(variant)")
            XCTAssertEqual(store.error, CloudFailure.malformedRecord.localizedDescription, "\(variant)")
        }
    }

    @MainActor func testRejectedSaveReplyDiscardsQueuedSyncButAllowsFreshExplicitSync() async throws {
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer { UserDefaults.standard.set(previous, forKey: syncKey) }
        for wrongKey in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierQueuedSave-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let (store, account, transport, scope) = try await setup(directory)
            await transport.setRecord(try existingConsentFixtureRecord(for: scope))
            await account.setEnabled(true, from: account.syncPreferenceControl)?.value
            let priorBase = try XCTUnwrap(store.loadSyncBase())
            let initialReads = await transport.loadAttempts
            let initialWrites = await transport.saveAttempts

            store.set("pref/theme", "dark")
            await transport.pauseNextSave()
            let pending = Task { await account.sync() }
            let sent = await transport.waitForPausedSave()
            store.set("pref/language", "zh")
            let local = store.replica.entries
            await account.sync()
            let reply = wrongKey
                ? VersionedRecord(payload: sent.payload, schemaVersion: sent.schemaVersion,
                                  revision: CloudRevision(scopeID: scope.id, key: "wrong-key", systemFields: sent.revision.systemFields))
                : VersionedRecord(payload: sent.payload, schemaVersion: sent.schemaVersion + 1, revision: sent.revision)
            await transport.resumeSave(reply: reply)
            await pending.value

            let failure: CloudFailure = wrongKey ? .revisionMismatch : .malformedRecord
            let rejectedReads = await transport.loadAttempts
            let rejectedWrites = await transport.saveAttempts
            XCTAssertEqual([rejectedReads, rejectedWrites], [initialReads + 1, initialWrites + 1],
                           "\(failure) must not drain the queued sync")
            XCTAssertEqual(try store.loadSyncBase(), priorBase, "\(failure) must not advance the base")
            XCTAssertEqual(store.replica.entries, local)
            XCTAssertEqual(store.syncMessage, "Not synced · local changes remain pending")
            XCTAssertEqual(store.error, failure.localizedDescription)

            await account.sync()
            let freshReads = await transport.loadAttempts
            let freshWrites = await transport.saveAttempts
            let server = await transport.record
            let saved = try XCTUnwrap(server)
            let final = try JSONDecoder().decode(Replica.self, from: saved.payload)
            XCTAssertEqual([freshReads, freshWrites], [rejectedReads + 1, rejectedWrites + 1])
            XCTAssertEqual(try final.get("pref/theme", as: String.self), "dark")
            XCTAssertEqual(try final.get("pref/language", as: String.self), "zh")
            XCTAssertNotEqual(try store.loadSyncBase(), priorBase)
            XCTAssertTrue(store.syncMessage.hasPrefix("Synced"))
        }
    }

    @MainActor func testExactSaveReplyRetriesWithARealEditMadeWhileSaving() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierConcurrentSave-\(UUID().uuidString)")
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.set(previous, forKey: syncKey)
        }
        let (store, account, transport, scope) = try await setup(directory)
        await transport.setRecord(try existingConsentFixtureRecord(for: scope))
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        let initialAttempts = await transport.saveAttempts
        store.set("pref/theme", "dark")
        await transport.pauseNextSave()
        let pending = Task { await account.sync() }
        let first = await transport.waitForPausedSave()
        store.set("pref/language", "zh") // The transport already received the earlier snapshot.
        await transport.resumeSave()
        await pending.value

        let attempts = await transport.saveAttempts
        let revisionUsed = await transport.lastSubmittedRevision
        let result = await transport.record
        let firstPayload = try JSONDecoder().decode(Replica.self, from: first.payload)
        XCTAssertNil(try firstPayload.get("pref/language", as: String.self))
        XCTAssertEqual(attempts, initialAttempts + 2)
        XCTAssertEqual(revisionUsed, first.revision)
        let saved = try XCTUnwrap(result)
        let final = try JSONDecoder().decode(Replica.self, from: saved.payload)
        XCTAssertEqual(try final.get("pref/theme", as: String.self), "dark")
        XCTAssertEqual(try final.get("pref/language", as: String.self), "zh")
        let base = try XCTUnwrap(store.loadSyncBase())
        struct Acknowledged: Decodable { let payload: Data; let revision: CloudRevision }
        let acknowledged = try JSONDecoder().decode(Acknowledged.self, from: base)
        XCTAssertEqual(acknowledged.payload, saved.payload)
        XCTAssertEqual(acknowledged.revision, saved.revision)
        XCTAssertTrue(store.syncMessage.hasPrefix("Synced"))
        XCTAssertNil(store.error)
    }

    @MainActor func testRemoteDeletionNeverRecreatesRecordOrDropsLocalWork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSyncTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
        let (store, account, transport, _) = try await setup(directory)
        store.set("pref/theme", "dark")
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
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
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
        let (store, account, transport, scope) = try await setup(directory)
        await transport.setRecord(VersionedRecord(payload: Data("future".utf8), schemaVersion: 99,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data())))
        store.set("pref/theme", "dark")
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        let count = await transport.saveCount()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(store.theme, "dark")
        XCTAssertTrue(store.error?.contains("unsupported") == true)
    }

    @MainActor func testInvalidReloadedActiveProgressNeverReachesSave() async throws {
        let suite = "AtelierOutboundMetadataSync-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let syncKey = "privateSyncConsentScopeID"
        let previousEnabled = UserDefaults.standard.object(forKey: syncKey)
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
            UserDefaults.standard.set(previousEnabled, forKey: syncKey)
        }
        defaults.set("legacy-outbound-metadata", forKey: "replicaDevice")
        UserDefaults.standard.removeObject(forKey: syncKey)

        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let transport = FakePrivateStore()
        let identity = try AppleIdentity(userID: "synthetic-outbound-metadata")
        func controller() -> AccountController {
            let client = AtelierCloudClient(identityProvider: AuthorizedIdentity(), store: transport)
            return AccountController(client: client, identity: identity, configured: true, loadSavedIdentity: {
                XCTFail("The test already supplied a synthetic identity.")
                return nil
            }, clearSavedIdentity: {})
        }
        let store = StudyStore(directory: directory, defaults: defaults, now: { day })
        let account = controller()
        await account.attach(store)
        XCTAssertTrue(account.ready)
        let scope = store.scope
        XCTAssertNotEqual(scope, "guest")
        store.resetProgress(expectedGeneration: store.generation)
        XCTAssertNotEqual(store.epoch, "initial")
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        let initialAttempts = await transport.saveAttempts
        XCTAssertEqual(initialAttempts, 1)
        let acknowledged = try XCTUnwrap(store.loadSyncBase())
        let remote = await transport.record

        let plan = try XCTUnwrap(store.plan)
        XCTAssertEqual(plan.pathID, "original/a1")
        store.review(try XCTUnwrap(plan.words.first))
        let position = "\(store.prefix)/position/\(plan.pathID)"
        store.set(position, PathPosition(lessonID: "original/a2-01", date: nil))
        let entries = store.replica.entries
        let profile = directory.appendingPathComponent("\(StudyStore.digest(scope)).json")
        let bytes = try Data(contentsOf: profile)

        let reopened = StudyStore(directory: directory, defaults: defaults, now: { day })
        let resumed = controller()
        await resumed.attach(reopened)
        let attemptsAfterReload = await transport.saveAttempts
        let remoteAfterReload = await transport.record
        XCTAssertTrue(resumed.ready)
        XCTAssertTrue(resumed.enabled)
        XCTAssertEqual(attemptsAfterReload, initialAttempts, "Rejected metadata must never reach the save transport.")
        XCTAssertEqual(remoteAfterReload, remote)
        XCTAssertEqual(reopened.syncMessage, "Not synced · local changes remain pending")
        XCTAssertEqual(reopened.error, ContentError.invalid.localizedDescription)
        XCTAssertFalse(reopened.syncing)
        XCTAssertEqual(reopened.plan, plan)
        XCTAssertEqual(reopened.replica.entries, entries)
        XCTAssertEqual(try Data(contentsOf: profile), bytes)
        XCTAssertEqual(try reopened.loadSyncBase(), acknowledged)
    }
}
