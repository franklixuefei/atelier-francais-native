import CloudKit
import Combine
import XCTest
import os
#if os(macOS)
import AppKit
#endif
@testable import AtelierCore
@testable import AtelierCloud

func fixtureServerVersion(_ tag: String, key: String, scope: CloudScope) -> ServerRecordVersion? {
    let record = CKRecord(recordType: CloudKitRecordStore.recordType, recordID: CloudRecordCodec.recordID(key: key, scope: scope))
    return CloudRecordCodec.serverVersion(of: record, changeTag: tag)
}

private func lifecycleFixtureRecord(scope: CloudScope, payload: Data = Data(#"{"entries":{}}"#.utf8),
                                    schema: Int = CloudProjection.appleCourseSchema) -> VersionedRecord {
    let version = LearnerRecordLifecycle.freshIdentifier()
    return VersionedRecord(payload: payload, schemaVersion: schema,
                           revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data(version.utf8),
                                                   generation: LearnerRecordLifecycle.freshGeneration(boundTo: version), version: version,
                                                   serverVersion: fixtureServerVersion(version, key: "learner", scope: scope)))
}

@MainActor
private func lifecycleController(_ transport: FakePrivateStore, client injected: AtelierCloudClient? = nil,
                                 defaults: UserDefaults = .standard, relaunchConsentStore: SyncRelaunchConsentStore? = nil,
                                 notifications: NotificationCenter = .default,
                                 dispatchAccountEvent: @escaping @Sendable (@escaping AccountController.AccountEventDelivery) -> Void = { action in
                                     Task { await action() }
                                 }, now: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now }) -> AccountController {
    let client = injected ?? AtelierCloudClient(store: transport)
    return AccountController(client: client, lifecycle: LearnerRecordLifecycle(store: transport, scopeVerifier: client),
                             configured: true, defaults: defaults, relaunchConsentStore: relaunchConsentStore, notifications: notifications,
                             dispatchAccountEvent: dispatchAccountEvent, networkUpdates: { AsyncStream { _ in } }, now: now)
}

private final class RelaunchKeychainFixture: Sendable {
    enum Failure: Error { case locked }

    final class Gate: Sendable {
        let entered = XCTestExpectation(description: "Consent storage entered the held operation")
        private let semaphore = DispatchSemaphore(value: 0)

        func hold() {
            entered.fulfill()
            XCTAssertEqual(semaphore.wait(timeout: .now() + .seconds(5)), .success)
        }

        func release() { semaphore.signal() }
    }

    private struct State: Sendable {
        var data: Data?
        var locked = false
        var refuseInsertion = false
        var installation = "fixture-installation"
        var readGate: (gate: Gate, remaining: Int)?
        var insertGate: Gate?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    var data: Data? {
        get { state.withLock { $0.data } }
        set { state.withLock { $0.data = newValue } }
    }
    var locked: Bool {
        get { state.withLock { $0.locked } }
        set { state.withLock { $0.locked = newValue } }
    }
    var refuseInsertion: Bool {
        get { state.withLock { $0.refuseInsertion } }
        set { state.withLock { $0.refuseInsertion = newValue } }
    }
    var installation: String {
        get { state.withLock { $0.installation } }
        set { state.withLock { $0.installation = newValue } }
    }

    func holdRead(after reads: Int = 0) -> Gate {
        let gate = Gate()
        state.withLock { $0.readGate = (gate, reads) }
        return gate
    }

    func holdInsertion() -> Gate {
        let gate = Gate()
        state.withLock { $0.insertGate = gate }
        return gate
    }

    func adapter() -> SyncRelaunchConsentStore {
        .init(secure: .init(read: {
            XCTAssertFalse(Thread.isMainThread)
            let gate = self.state.withLock { state -> Gate? in
                guard let pending = state.readGate else { return nil }
                if pending.remaining > 0 {
                    state.readGate = (pending.gate, pending.remaining - 1)
                    return nil
                }
                state.readGate = nil
                return pending.gate
            }
            gate?.hold()
            return try self.state.withLock {
                if $0.locked { throw Failure.locked }
                return $0.data
            }
        }, insert: { data in
            XCTAssertFalse(Thread.isMainThread)
            let gate = self.state.withLock { state -> Gate? in
                defer { state.insertGate = nil }
                return state.insertGate
            }
            gate?.hold()
            try self.state.withLock {
                if $0.refuseInsertion { throw Failure.locked }
                $0.data = data
            }
        }, remove: {
            XCTAssertFalse(Thread.isMainThread)
            try self.state.withLock {
                if $0.locked { throw Failure.locked }
                $0.data = nil
            }
        }), installationIdentity: { self.installation })
    }

    @MainActor
    func controller(in fixture: ICloudFixture) -> AccountController {
        lifecycleController(fixture.transport, defaults: fixture.defaults, relaunchConsentStore: adapter(),
                            notifications: NotificationCenter())
    }
}

@MainActor
private func confirmExistingJoin(_ account: AccountController) async {
    guard let action = account.learnerAction, action.action == .join else { return }
    await account.confirmLearnerAction(action)?.value
}

@MainActor
private func discoverAndJoin(_ account: AccountController) async {
    await account.setEnabled(true, from: account.syncPreferenceControl)?.value
    await confirmExistingJoin(account)
}

private final class ConsentRemovalFailingDefaults: UserDefaults, @unchecked Sendable {
    private let removalFailure = OSAllocatedUnfairLock(initialState: false)
    var refusesRemoval: Bool {
        get { removalFailure.withLock { $0 } }
        set { removalFailure.withLock { $0 = newValue } }
    }

    override func removeObject(forKey defaultName: String) {
        if defaultName == "privateSyncConsentScopeID", refusesRemoval { return }
        super.removeObject(forKey: defaultName)
    }
}

@MainActor
private final class ICloudFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierICloudAccount-\(UUID())")
    let transport: FakePrivateStore
    let notifications = NotificationCenter()
    private let deliveries = OSAllocatedUnfairLock(initialState: [AccountController.AccountEventDelivery]())
    let scope: CloudScope
    let defaults: UserDefaults
    let store: StudyStore
    private let syncKey = "privateSyncConsentScopeID"
    init(transport: FakePrivateStore = FakePrivateStore(), now: @escaping () -> Date = Date.init) throws {
        self.transport = transport
        scope = CloudScope(iCloudAccountID: "test-icloud", storeID: AccountController.storeID)
        defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        store = StudyStore(directory: root, defaults: defaults, now: now)
        defaults.set("old-pair-preference", forKey: syncKey)
    }

    func makeAccount(now: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now }) -> AccountController {
        let deliveries = self.deliveries
        return lifecycleController(transport, defaults: defaults, notifications: notifications, dispatchAccountEvent: { delivery in
            deliveries.withLock { $0.append(delivery) }
        }, now: now)
    }

    func postICloudChange() async -> Int {
        let center = notifications
        await Task.detached { center.post(name: CloudKitRecordStore.accountChangedNotification, object: nil) }.value
        return await deliverNotifications()
    }

    #if os(macOS)
    func activateApplication() async -> Int {
        notifications.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        return await deliverNotifications()
    }
    #endif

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

private actor FakePrivateStore: PrivateCloudRecordStore, LearnerRecordStore {
    private var learner: LearnerRecordSnapshot?
    var record: VersionedRecord? {
        guard let learner, let payload = learner.fields.payload, let schema = learner.fields.schemaVersion else { return nil }
        return VersionedRecord(payload: payload, schemaVersion: schema,
                               revision: CloudRevision(scopeID: learner.revision.scopeID, key: learner.revision.key,
                                                       systemFields: learner.revision.systemFields, generation: learner.fields.generation,
                                                       version: learner.fields.version, serverVersion: learner.revision.serverVersion))
    }
    var learnerSnapshot: LearnerRecordSnapshot? { learner }
    private(set) var learnerFetches = 0
    private(set) var learnerCreates = 0
    private(set) var learnerUpdates = 0
    private var losesNextLifecycleReply = false
    private var holdNextLifecycleReply = false
    private var heldLifecycleReply: CheckedContinuation<Void, Never>?
    private var lifecycleReplyStarted: CheckedContinuation<Void, Never>?
    var conflict: VersionedRecord?
    var saves = 0
    private(set) var loadAttempts = 0
    private(set) var lastLoadedScopeID: String?
    private(set) var saveAttempts = 0
    var deleteOnSave = false
    var offline = false
    private var writeFailure: CloudFailure?
    private var nextDispatchRefusal: CloudFailure?
    private var losesNextOrdinaryReply = false
    private var olderLoadReply: VersionedRecord?
    private var varyReadArchives = false
    private var archiveRead = 0
    private var ignoresWriteCancellation = false
    private var iCloud: ICloudAccountState = .available(accountID: "test-icloud")
    private(set) var accountChecks = 0
    private var accountFailure: CloudFailure?
    private var accountChecksBeforePause: Int?
    private var pausedAccountCheck: CheckedContinuation<Void, Never>?
    private var accountCheckStarted: CheckedContinuation<Void, Never>?
    private var holdNextSave = false
    private var heldSave: (record: VersionedRecord, reply: CheckedContinuation<VersionedRecord, Never>)?
    private var saveStarted: CheckedContinuation<VersionedRecord, Never>?
    private var holdNextCommit = false
    private var submittedSave: CheckedContinuation<Bool, Never>?
    private var submittedSaveStarted: CheckedContinuation<Void, Never>?
    private(set) var lastSubmittedRevision: CloudRevision?
    private(set) var lastOrdinaryReadRevision: CloudRevision?
    private(set) var lastConditionalConflict: (revision: CloudRevision, server: VersionedRecord)?

    func accountState() async throws -> ICloudAccountState {
        accountChecks += 1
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
    func pauseNextSubmittedSave() { holdNextCommit = true }
    @discardableResult
    func waitForSubmittedSave() async -> Bool {
        if submittedSave != nil { return true }
        guard holdNextCommit else { return false }
        await withCheckedContinuation { submittedSaveStarted = $0 }
        return submittedSave != nil
    }
    func finishUnsubmittedSaveProbe() {
        guard holdNextCommit else { return }
        holdNextCommit = false
        submittedSaveStarted?.resume()
        submittedSaveStarted = nil
    }
    func resumeSubmittedSave(commit: Bool) {
        submittedSave?.resume(returning: commit)
        submittedSave = nil
    }

    func load(key: String, scope: CloudScope) async throws -> VersionedRecord? {
        loadAttempts += 1
        lastLoadedScopeID = scope.id
        if offline { throw URLError(.notConnectedToInternet) }
        if let olderLoadReply {
            self.olderLoadReply = nil
            return olderLoadReply
        }
        if learner != nil, record == nil { throw CloudFailure.malformedRecord }
        guard let record else { lastOrdinaryReadRevision = nil; return nil }
        guard varyReadArchives else {
            lastOrdinaryReadRevision = record.revision
            return record
        }
        let revision = record.revision
        let variant = VersionedRecord(payload: record.payload, schemaVersion: record.schemaVersion, revision:
            CloudRevision(scopeID: revision.scopeID, key: revision.key, systemFields: nextReadArchive(revision.systemFields),
                          generation: revision.generation, version: revision.version, serverVersion: revision.serverVersion))
        lastOrdinaryReadRevision = variant.revision
        return variant
    }
    func save(payload: Data, schemaVersion: Int, key: String, scope: CloudScope, revision: CloudRevision) async throws -> CloudSaveResult {
        if !ignoresWriteCancellation { try Task.checkCancellation() }
        saveAttempts += 1
        lastSubmittedRevision = revision
        if holdNextCommit {
            holdNextCommit = false
            let commit = await withCheckedContinuation { continuation in
                submittedSave = continuation
                submittedSaveStarted?.resume()
                submittedSaveStarted = nil
            }
            if !commit { throw CloudFailure.recoverable(.network, retryAfter: nil) }
        }
        if offline { throw URLError(.notConnectedToInternet) }
        if let writeFailure {
            self.writeFailure = nil
            throw writeFailure
        }
        saves += 1
        if deleteOnSave { return .conflict(server: nil) }
        if let conflict {
            self.conflict = nil
            setRecord(conflict)
            return .conflict(server: conflict)
        }
        guard let record else { return .conflict(server: nil) }
        guard record.revision.isSameVersion(as: revision) else {
            lastConditionalConflict = (revision, record)
            return .conflict(server: record)
        }
        let tag = "revision-\(saves)"
        let saved = VersionedRecord(payload: payload, schemaVersion: schemaVersion,
            revision: CloudRevision(scopeID: scope.id, key: key, systemFields: Data(tag.utf8),
                                    generation: revision.generation, version: revision.version,
                                    serverVersion: fixtureServerVersion(tag, key: key, scope: scope)))
        setRecord(saved)
        if losesNextOrdinaryReply {
            losesNextOrdinaryReply = false
            throw CloudFailure.recoverable(.network, retryAfter: nil)
        }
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
    func saveReportingDispatch(payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
                               revision: CloudRevision) async throws -> CloudSaveResult {
        if let nextDispatchRefusal {
            self.nextDispatchRefusal = nil
            throw CloudSaveNotDispatched(nextDispatchRefusal)
        }
        return try await save(payload: payload, schemaVersion: schemaVersion, key: key, scope: scope, revision: revision)
    }
    func setRecord(_ record: VersionedRecord?) {
        guard let record else { learner = nil; return }
        let revision = record.revision
        let hasLifecycle = revision.generation != nil || revision.version != nil
        learner = LearnerRecordSnapshot(
            revision: .init(scopeID: revision.scopeID, key: revision.key, systemFields: revision.systemFields,
                            presentKeys: hasLifecycle ? Array(LearnerRecordField.activeKeys) : ["schemaVersion", "payload"],
                            serverVersion: revision.serverVersion),
            fields: .init(format: hasLifecycle ? LearnerRecordLifecycle.format : nil, version: revision.version,
                          generation: revision.generation, schemaVersion: record.schemaVersion, payload: record.payload))
    }

    func fetchLearnerRecord(key: String, scope: CloudScope) async throws -> LearnerRecordSnapshot? {
        try Task.checkCancellation()
        learnerFetches += 1
        if offline { throw CloudFailure.recoverable(.network, retryAfter: nil) }
        guard let learner, varyReadArchives else { return learner }
        let revision = learner.revision
        return LearnerRecordSnapshot(revision: .init(scopeID: revision.scopeID, key: revision.key,
                                                     systemFields: nextReadArchive(revision.systemFields), presentKeys: revision.presentKeys,
                                                     serverVersion: revision.serverVersion), fields: learner.fields)
    }

    func createLearnerRecord(_ change: LearnerRecordChange, key: String, scope: CloudScope) async throws -> LearnerWriteResult {
        try Task.checkCancellation()
        if offline { throw LearnerWriteError.notSent(.recoverable(.network, retryAfter: nil)) }
        learnerCreates += 1
        if let learner { return .conflict(learner) }
        return try await applyLifecycleChange(change, on: nil, key: key, scope: scope)
    }

    func updateLearnerRecord(_ change: LearnerRecordChange, revision: LearnerRecordRevision, key: String, scope: CloudScope,
                             dispatchIf: @escaping @Sendable () -> Bool) async throws -> LearnerWriteResult {
        try Task.checkCancellation()
        guard dispatchIf() else { throw LearnerWriteError.dispatchRefused }
        if offline { throw LearnerWriteError.notSent(.recoverable(.network, retryAfter: nil)) }
        learnerUpdates += 1
        guard let learner else { return .missing }
        guard let serverVersion = revision.serverVersion, serverVersion == learner.revision.serverVersion
        else { return .conflict(learner) }
        return try await applyLifecycleChange(change, on: learner, key: key, scope: scope)
    }

    private func applyLifecycleChange(_ change: LearnerRecordChange, on current: LearnerRecordSnapshot?, key: String,
                                      scope: CloudScope) async throws -> LearnerWriteResult {
        var fields = current?.fields ?? LearnerRecordFields()
        for key in change.removedKeys {
            switch key {
            case LearnerRecordField.generation: fields.generation = nil
            case LearnerRecordField.schemaVersion: fields.schemaVersion = nil
            case LearnerRecordField.payload: fields.payload = nil
            default: break
            }
        }
        fields.format = change.format ?? fields.format
        fields.version = change.version ?? fields.version
        fields.generation = change.generation ?? fields.generation
        fields.schemaVersion = change.schemaVersion ?? fields.schemaVersion
        fields.payload = change.payload ?? fields.payload
        let names = [fields.format == nil ? nil : LearnerRecordField.format,
                     fields.version == nil ? nil : LearnerRecordField.version,
                     fields.generation == nil ? nil : LearnerRecordField.generation,
                     fields.schemaVersion == nil ? nil : LearnerRecordField.schemaVersion,
                     fields.payload == nil ? nil : LearnerRecordField.payload].compactMap { $0 }
        let tag = UUID().uuidString
        let snapshot = LearnerRecordSnapshot(
            revision: .init(scopeID: scope.id, key: key, systemFields: Data(tag.utf8), presentKeys: names,
                            serverVersion: fixtureServerVersion(tag, key: key, scope: scope)),
            fields: fields)
        learner = snapshot
        if holdNextLifecycleReply {
            holdNextLifecycleReply = false
            await withCheckedContinuation {
                heldLifecycleReply = $0
                lifecycleReplyStarted?.resume()
                lifecycleReplyStarted = nil
            }
        }
        if losesNextLifecycleReply {
            losesNextLifecycleReply = false
            throw LearnerWriteError.uncertain(.recoverable(.network, retryAfter: nil))
        }
        return .saved(snapshot)
    }

    func loseNextLifecycleReply() { losesNextLifecycleReply = true }
    func lifecycleCounts() -> [Int] { [learnerFetches, learnerCreates, learnerUpdates, loadAttempts, saveAttempts] }
    func pauseNextLifecycleReply() { holdNextLifecycleReply = true }
    func waitForLifecycleReply() async {
        if heldLifecycleReply != nil { return }
        await withCheckedContinuation { lifecycleReplyStarted = $0 }
    }
    func resumeLifecycleReply() {
        heldLifecycleReply?.resume()
        heldLifecycleReply = nil
    }
    func setConflict(_ record: VersionedRecord) { conflict = record }
    func setDeleteOnSave() { deleteOnSave = true }
    func saveCount() -> Int { saves }
    func setOffline(_ value: Bool) { offline = value }
    func failNextWrite(with failure: CloudFailure) { writeFailure = failure }
    func refuseNextDispatch(with failure: CloudFailure) { nextDispatchRefusal = failure }
    func loseNextOrdinaryReply() { losesNextOrdinaryReply = true }
    func returnPreviousRecordOnNextLoad(_ record: VersionedRecord) { olderLoadReply = record }
    func varySystemFieldsOnRead() { varyReadArchives = true }

    private func nextReadArchive(_ original: Data) -> Data {
        archiveRead += 1
        return original + Data("/read-\(archiveRead)".utf8)
    }
    func ignoreWriteCancellation() { ignoresWriteCancellation = true }
}
final class SyncIntegrationTests: XCTestCase {
    @MainActor private final class AppleCourseFixture {
        let transport = FakePrivateStore()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("atelier-apple-courses-\(UUID().uuidString)")
        let scope = CloudScope(iCloudAccountID: "test-icloud", storeID: AccountController.storeID)
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        private var suites: [String] = []

        func seed() async throws -> VersionedRecord {
            let record = lifecycleFixtureRecord(scope: scope)
            await transport.setRecord(record)
            return record
        }

        func install(named name: String = "atelier-apple-" + UUID().uuidString,
                     now: (() -> Date)? = nil, onProfileChange: @escaping @MainActor () -> Void = {}) throws -> (StudyStore, AccountController) {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            suites.append(name)
            let study = StudyStore(directory: root.appendingPathComponent(name), defaults: defaults,
                                   now: now ?? { [unowned self] in date }, onProfileChange: onProfileChange)
            let controller = lifecycleController(transport, defaults: defaults)
            return (study, controller)
        }

        func optIn(_ study: StudyStore, _ controller: AccountController) async {
            await controller.attach(study)
            XCTAssertEqual(study.scope, "guest")
            XCTAssertFalse(controller.enabled)
            await discoverAndJoin(controller)
            XCTAssertTrue(controller.enabled)
            XCTAssertTrue(study.usesAppleCourseRecord)
            XCTAssertNil(study.error)
        }

        func checkedRecord(for study: StudyStore) async throws -> CourseRecordPayload.Checked {
            let snapshot = await transport.learnerSnapshot
            guard case .active(let active) = LearnerRecordLifecycle.classify(try XCTUnwrap(snapshot)) else {
                throw ContentError.invalid
            }
            let curriculum = try XCTUnwrap(study.curriculum)
            let bundled = try XCTUnwrap(study.bundledCourses)
            return try CourseRecordPayload.checked(active.versionedRecord, membership: LearnerSyncMembership(active, scope: scope),
                                                   curriculum: curriculum, apple: CloudProjection.AppleCatalog(curriculum: curriculum, bundled: bundled))
        }

        func cleanup() {
            for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
            try? FileManager.default.removeItem(at: root)
        }
    }

    @MainActor private func reviewShare(_ account: AccountController, settingsReviewOwner: UUID? = nil,
                                        selecting isSelected: (EarlierShareRow) -> Bool) async throws -> EarlierShareFlow.Review {
        let live = try XCTUnwrap(account.earlierShareAuthority())
        await account.earlierShare.review(live, settingsReviewOwner: settingsReviewOwner)?.value
        guard case .select(let selection) = account.earlierShare.stage else {
            XCTFail("No selection was offered: \(account.earlierShare.message ?? "none")")
            throw ContentError.invalid
        }
        let ids = Set(selection.rows.filter(isSelected).map(\.id))
        XCTAssertFalse(ids.isEmpty)
        await account.earlierShare.reviewSelection(ids, draftID: selection.id, live: live)?.value
        guard case .review(let review) = account.earlierShare.stage else {
            XCTFail("No exact review was offered: \(account.earlierShare.message ?? "none")")
            throw ContentError.invalid
        }
        return review
    }

    #if os(macOS)
    @MainActor func testMacActivationRecoversUnreadyConsentAndReceivesPeerEdit() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        await f.optIn(source, sender)
        let plan = try XCTUnwrap(source.plan)
        XCTAssertTrue(source.setRequestedSpeed(.moderatelyFast))
        for word in plan.words.prefix(2) { source.review(word) }
        await sender.sync()

        let mac = try ICloudFixture(transport: f.transport, now: { f.date })
        defer { mac.cleanup() }
        var clock = ContinuousClock().now
        let receiver = mac.makeAccount(now: { clock })
        let store = mac.store
        await receiver.attach(store)
        await discoverAndJoin(receiver)
        receiver.networkAvailabilityChanged(true)
        let receivedPlan = try XCTUnwrap(store.plan)
        XCTAssertEqual(store.rate, 1.25)
        let profile = store.scope

        await f.transport.setICloud(.temporarilyUnavailable)
        await receiver.refresh()
        XCTAssertTrue(receiver.enabled)
        XCTAssertFalse(receiver.ready)
        XCTAssertEqual(receiver.iCloudStatus, store.t("iCloud is temporarily unavailable", "iCloud 暂时不可用"))

        await f.transport.setICloud(.available(accountID: "test-icloud"))
        XCTAssertTrue(source.setRequestedSpeed(.normal))
        await sender.sync()
        let record = await f.transport.record
        XCTAssertEqual(try CourseRecordPayload.decode(XCTUnwrap(record).payload).get("pref/rate", as: Double.self), 1)
        _ = await mac.activateApplication()
        XCTAssertTrue(receiver.ready)
        XCTAssertTrue(receiver.enabled)
        XCTAssertEqual(store.scope, profile)
        XCTAssertEqual(store.rate, 1)
        XCTAssertEqual(store.plan, receivedPlan)
        XCTAssertEqual(store.nextWordIndex(in: receivedPlan), 2)
        XCTAssertNil(store.error)

        await f.transport.setAccountFailure(.recoverable(.network, retryAfter: 12))
        await receiver.refresh()
        XCTAssertFalse(receiver.ready)
        XCTAssertTrue(receiver.enabled)
        await f.transport.setAccountFailure(nil)
        await f.transport.setICloud(.available(accountID: "different-test-icloud"))
        let checks = await f.transport.accountChecks
        let ledger = await f.transport.lifecycleCounts()
        _ = await mac.activateApplication()
        let delayedChecks = await f.transport.accountChecks
        XCTAssertEqual(delayedChecks, checks, "Activation must respect the unexpired retry delay")
        XCTAssertTrue(receiver.enabled)
        clock = clock.advanced(by: .seconds(12))
        _ = await mac.activateApplication()
        let afterMismatch = await f.transport.lifecycleCounts()
        XCTAssertEqual(afterMismatch, ledger, "A different account must not read or write the learner record")
        XCTAssertFalse(receiver.enabled)
        XCTAssertEqual(store.scope, "guest")
        XCTAssertEqual(store.rate, 1)
    }

    @MainActor func testMacActivationDoesNotCompeteWithAttachAndCanRecoverGuestAvailability() async throws {
        let mac = try ICloudFixture()
        defer { mac.cleanup() }
        let account = mac.makeAccount()
        await mac.transport.setICloud(.temporarilyUnavailable)
        await mac.transport.pauseAccountCheck()
        let attaching = Task { await account.attach(mac.store) }
        await mac.transport.waitForPausedAccountCheck()
        let whileAttaching = await mac.transport.accountChecks
        _ = await mac.activateApplication()
        let afterActivation = await mac.transport.accountChecks
        XCTAssertEqual(afterActivation, whileAttaching)
        await mac.transport.resumeAccountCheck()
        await attaching.value
        XCTAssertFalse(account.ready)
        XCTAssertFalse(account.enabled)

        let before = await mac.transport.lifecycleCounts()
        await mac.transport.setICloud(.available(accountID: "test-icloud"))
        _ = await mac.activateApplication()
        let after = await mac.transport.lifecycleCounts()
        XCTAssertEqual(after, before, "Availability recovery cannot read or write a learner record while off")
        XCTAssertTrue(account.ready)
        XCTAssertTrue(account.canEnableSync)
        XCTAssertFalse(account.enabled)
        XCTAssertEqual(mac.store.scope, "guest")
        XCTAssertNil(account.learnerAction)
        XCTAssertNil(mac.store.error)
    }

    @MainActor func testMacActivationReceivesPeerSpeedWithoutASceneChangeOrReplacingToday() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        await f.optIn(source, sender)
        let plan = try XCTUnwrap(source.plan)
        XCTAssertGreaterThan(plan.words.count, 2)
        XCTAssertTrue(source.setRequestedSpeed(.moderatelyFast))
        for word in plan.words.prefix(2) { source.review(word) }
        await sender.sync()

        let mac = try ICloudFixture(transport: f.transport, now: { f.date })
        defer { mac.cleanup() }
        let receiver = mac.makeAccount()
        // Settings and any number of study windows all attach the same controller.
        await receiver.attach(mac.store)
        await receiver.attach(mac.store)
        await discoverAndJoin(receiver)
        XCTAssertTrue(receiver.enabled)
        let receivedPlan = try XCTUnwrap(mac.store.plan)
        XCTAssertEqual(receivedPlan.id, plan.id)
        XCTAssertEqual(mac.store.requestedSpeed, .moderatelyFast)
        XCTAssertEqual(mac.store.nextWordIndex(in: receivedPlan), 2)
        let hold = try mac.store.appleRejoinHold()

        XCTAssertTrue(source.setRequestedSpeed(.normal))
        await sender.sync()
        let record = await f.transport.record
        let wire = try CourseRecordPayload.decode(XCTUnwrap(record).payload)
        XCTAssertEqual(try wire.get("pref/rate", as: Double.self), 1)
        XCTAssertEqual(mac.store.rate, 1.25, "An already-active scene alone does not pull the peer edit")
        let reads = await f.transport.loadAttempts
        let writes = await f.transport.saveAttempts

        let observers = await mac.activateApplication()
        let afterReads = await f.transport.loadAttempts
        let afterWrites = await f.transport.saveAttempts
        XCTAssertEqual(observers, 1, "Multiple attachments share one process-level observer")
        XCTAssertEqual(afterReads, reads + 1)
        XCTAssertEqual(afterWrites, writes)
        XCTAssertEqual(mac.store.requestedSpeed, .normal)
        XCTAssertEqual(mac.store.plan, receivedPlan)
        XCTAssertEqual(receivedPlan.words.filter(mac.store.isReviewed), Array(plan.words.prefix(2)))
        XCTAssertEqual(mac.store.nextWordIndex(in: receivedPlan), 2)
        XCTAssertEqual(try mac.store.appleRejoinHold(), hold)
        XCTAssertNil(mac.store.error)
    }

    @MainActor func testMacActivationIsInertWhileOffOrConfirmingJoinAndAfterWithdrawal() async throws {
        let mac = try ICloudFixture()
        defer { mac.cleanup() }
        await mac.transport.setRecord(lifecycleFixtureRecord(scope: mac.scope))
        let account = mac.makeAccount()
        await account.attach(mac.store)
        let before = await mac.transport.lifecycleCounts()
        _ = await mac.activateApplication()
        let off = await mac.transport.lifecycleCounts()
        XCTAssertEqual(off, before)
        XCTAssertFalse(account.enabled)

        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        let offer = try XCTUnwrap(account.learnerAction)
        XCTAssertEqual(offer.action, .join)
        let presented = await mac.transport.lifecycleCounts()
        _ = await mac.activateApplication()
        XCTAssertEqual(account.learnerAction, offer)
        let afterOffer = await mac.transport.lifecycleCounts()
        XCTAssertEqual(afterOffer, presented)

        await mac.transport.pauseAccountCheck()
        let joining = try XCTUnwrap(account.confirmLearnerAction(offer))
        await mac.transport.waitForPausedAccountCheck()
        _ = await mac.activateApplication()
        XCTAssertFalse(account.enabled)
        await mac.transport.resumeAccountCheck()
        await joining.value
        XCTAssertTrue(account.enabled)
        XCTAssertNil(mac.store.error)

        let activeProfile = mac.store.scope
        account.setEnabled(false, from: account.syncPreferenceControl)
        XCTAssertTrue(mac.store.setRequestedSpeed(.moderatelyFast))
        let afterWithdrawal = await mac.transport.lifecycleCounts()
        _ = await mac.activateApplication()
        let afterReturn = await mac.transport.lifecycleCounts()
        XCTAssertEqual(afterReturn, afterWithdrawal)
        XCTAssertFalse(account.enabled)
        XCTAssertEqual(mac.store.scope, activeProfile)
        XCTAssertEqual(mac.store.requestedSpeed, .moderatelyFast)
        let record = await mac.transport.record
        XCTAssertNil(try CourseRecordPayload.decode(XCTUnwrap(record).payload).get("pref/rate", as: Double.self))

        let relaunched = try ICloudFixture(transport: mac.transport)
        defer { relaunched.cleanup() }
        let restarted = relaunched.makeAccount()
        let restoredStore = StudyStore(directory: mac.root, defaults: mac.defaults)
        await restarted.attach(restoredStore)
        _ = await relaunched.activateApplication()
        let afterRestart = await mac.transport.lifecycleCounts()
        XCTAssertEqual(afterRestart, afterWithdrawal)
        XCTAssertFalse(restarted.enabled)
        XCTAssertEqual(restoredStore.scope, "guest")
    }

    @MainActor func testMacActivationPreservesExactSetupAndCanceledJoinStaysOff() async throws {
        let mac = try ICloudFixture()
        defer { mac.cleanup() }
        await mac.transport.setRecord(lifecycleFixtureRecord(scope: mac.scope))
        let account = mac.makeAccount()
        await account.attach(mac.store)

        func assertActivationIsInert(for setup: AccountController.SyncSetupPresentation?) async {
            let checks = await mac.transport.accountChecks
            let requests = await mac.transport.lifecycleCounts()
            account.settingsReviewDidClose(UUID())
            let deliveries = await mac.activateApplication()
            let afterChecks = await mac.transport.accountChecks
            let afterRequests = await mac.transport.lifecycleCounts()
            XCTAssertEqual(deliveries, 1)
            XCTAssertEqual(afterChecks, checks)
            XCTAssertEqual(afterRequests, requests)
            XCTAssertEqual(account.syncSetupPresentation, setup)
            XCTAssertFalse(account.enabled)
        }

        await mac.transport.pauseAccountCheck()
        let discovery = try XCTUnwrap(account.setEnabled(true, from: account.syncPreferenceControl))
        let checking = try XCTUnwrap(account.syncSetupPresentation)
        await mac.transport.waitForPausedAccountCheck()
        await assertActivationIsInert(for: checking)
        await mac.transport.resumeAccountCheck()
        await discovery.value

        let offer = try XCTUnwrap(account.syncSetupPresentation)
        let join = try XCTUnwrap(account.learnerAction)
        XCTAssertEqual(offer.id, checking.id)
        XCTAssertEqual(offer.step, .confirmation(join))
        XCTAssertEqual(join.action, .join)
        await assertActivationIsInert(for: offer)

        await mac.transport.pauseAccountCheck()
        let joining = try XCTUnwrap(account.confirmLearnerAction(join))
        let pendingJoin = try XCTUnwrap(account.syncSetupPresentation)
        XCTAssertEqual(pendingJoin.id, offer.id)
        await mac.transport.waitForPausedAccountCheck()
        await assertActivationIsInert(for: pendingJoin)
        account.cancelSyncSetup(pendingJoin)
        XCTAssertNil(account.syncSetupPresentation)
        await mac.transport.resumeAccountCheck()
        await joining.value

        XCTAssertNil(account.learnerAction)
        XCTAssertNil(account.confirmLearnerAction(join), "A stale Join cannot reauthorize canceled setup.")
        XCTAssertEqual(mac.store.scope, "guest")
        let writes = await mac.transport.saveAttempts
        let updates = await mac.transport.learnerUpdates
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(updates, 0)
        await assertActivationIsInert(for: nil)
    }

    @MainActor private func assertMacActivationReads(_ count: Int, on mac: ICloudFixture,
                                                    file: StaticString = #filePath, line: UInt = #line) async {
        let before = await mac.transport.loadAttempts
        let observers = await mac.activateApplication()
        let after = await mac.transport.loadAttempts
        XCTAssertEqual(observers, 1, file: file, line: line)
        XCTAssertEqual(after - before, count, file: file, line: line)
    }

    @MainActor func testMacSettingsWindowCloseTracksReplacementAndReuse() {
        let notifications = NotificationCenter()
        let lifetime = MacSettingsReviewLifetime(notifications: notifications)
        let previous = NSObject(), current = NSObject()
        let first = lifetime.owner
        var closed: [UUID] = []
        lifetime.attach(to: previous) { closed.append($0) }
        lifetime.attach(to: current) { closed.append($0) }
        lifetime.attach(to: current) { closed.append($0) }

        notifications.post(name: NSWindow.willCloseNotification, object: previous)
        notifications.post(name: NSWindow.willCloseNotification, object: nil)
        notifications.post(name: NSWindow.didResignKeyNotification, object: current)
        XCTAssertTrue(closed.isEmpty)
        XCTAssertEqual(lifetime.owner, first)

        notifications.post(name: NSWindow.willCloseNotification, object: current)
        XCTAssertEqual(closed, [first], "Repeated view updates must not add observers.")
        let reopened = lifetime.owner
        XCTAssertNotEqual(reopened, first)
        notifications.post(name: NSWindow.willCloseNotification, object: previous)
        XCTAssertEqual(lifetime.owner, reopened)
        notifications.post(name: NSWindow.willCloseNotification, object: current)
        XCTAssertEqual(closed, [first, reopened], "A cached Settings window can close again without a new attachment.")
    }

    @MainActor func testMacSettingsWindowCloseDoesNotRetainWindowOrLifetime() throws {
        let notifications = NotificationCenter()
        var lifetime: MacSettingsReviewLifetime? = MacSettingsReviewLifetime(notifications: notifications)
        var window: NSObject? = NSObject()
        weak var attachedWindow = window
        weak var attachedLifetime = lifetime
        lifetime?.attach(to: try XCTUnwrap(window)) { _ in XCTFail("No close was expected.") }
        window = nil
        XCTAssertNil(attachedWindow)

        let replacement = NSObject()
        lifetime?.attach(to: replacement) { _ in XCTFail("A released presenter cannot receive closes.") }
        lifetime = nil
        XCTAssertNil(attachedLifetime)
        notifications.post(name: NSWindow.willCloseNotification, object: replacement)
    }

    @MainActor func testMacClosedSettingsReleasesOnlyItsRemovalReview() async throws {
        let mac = try ICloudFixture()
        defer { mac.cleanup() }
        await mac.transport.setRecord(lifecycleFixtureRecord(scope: mac.scope))
        let account = mac.makeAccount()
        await account.attach(mac.store)
        await discoverAndJoin(account)
        let peer = try ICloudFixture(transport: mac.transport)
        defer { peer.cleanup() }
        let sender = peer.makeAccount()
        await sender.attach(peer.store)
        await discoverAndJoin(sender)
        let notifications = NotificationCenter()
        let originalWindow = NSObject(), otherWindow = NSObject()
        let originalPresentation = MacSettingsReviewLifetime(notifications: notifications)
        let otherPresentation = MacSettingsReviewLifetime(notifications: notifications)
        originalPresentation.attach(to: originalWindow, onClose: account.settingsReviewDidClose)
        otherPresentation.attach(to: otherWindow, onClose: account.settingsReviewDidClose)
        let first = originalPresentation.owner
        await account.reviewLearnerRecord(forRemoval: true, settingsReviewOwner: first)?.value
        let original = try XCTUnwrap(account.learnerAction)
        XCTAssertEqual(original.action, .remove)
        XCTAssertTrue(account.presentsLearnerReview(in: first))
        XCTAssertFalse(account.presentsLearnerReview(in: otherPresentation.owner))
        notifications.post(name: NSWindow.willCloseNotification, object: otherWindow)
        XCTAssertEqual(account.learnerAction, original)
        XCTAssertTrue(peer.store.setRequestedSpeed(.moderatelyFast))
        await sender.sync()
        let record = await mac.transport.record
        await assertMacActivationReads(0, on: mac)
        XCTAssertEqual(mac.store.requestedSpeed, .normal)

        notifications.post(name: NSWindow.willCloseNotification, object: originalWindow)
        XCTAssertNil(account.learnerAction)
        await assertMacActivationReads(1, on: mac)
        XCTAssertEqual(mac.store.requestedSpeed, .moderatelyFast)

        await account.reviewLearnerRecord(forRemoval: true, settingsReviewOwner: otherPresentation.owner)?.value
        let current = try XCTUnwrap(account.learnerAction)
        XCTAssertNotEqual(current, original)
        notifications.post(name: NSWindow.willCloseNotification, object: originalWindow)
        XCTAssertEqual(account.learnerAction, current)
        XCTAssertNil(account.confirmLearnerAction(original))
        notifications.post(name: NSWindow.willCloseNotification, object: otherWindow)
        XCTAssertNil(account.learnerAction)
        XCTAssertTrue(account.enabled)
        let unchanged = await mac.transport.record
        let updates = await mac.transport.learnerUpdates
        XCTAssertEqual(unchanged, record)
        XCTAssertEqual(updates, 0)
        XCTAssertNil(try mac.store.loadLifecycleJournal(accountScope: mac.scope.id))
    }

    @MainActor func testMacClosedSettingsCannotBeReopenedByLateRemovalRead() async throws {
        let mac = try ICloudFixture()
        defer { mac.cleanup() }
        await mac.transport.setRecord(lifecycleFixtureRecord(scope: mac.scope))
        let account = mac.makeAccount()
        await account.attach(mac.store)
        await discoverAndJoin(account)
        let owner = UUID()
        await mac.transport.pauseAccountCheck(after: 1)
        let review = try XCTUnwrap(account.reviewLearnerRecord(forRemoval: true, settingsReviewOwner: owner))
        await mac.transport.waitForPausedAccountCheck()
        await assertMacActivationReads(0, on: mac)
        account.settingsReviewDidClose(owner)
        await mac.transport.resumeAccountCheck()
        await review.value

        XCTAssertNil(account.learnerAction)
        XCTAssertTrue(account.enabled)
        XCTAssertNil(mac.store.error)
        await assertMacActivationReads(1, on: mac)
        let updates = await mac.transport.learnerUpdates
        XCTAssertEqual(updates, 0)
    }

    @MainActor func testMacClosedSettingsReleasesUnconfirmedResetReview() async throws {
        let mac = try ICloudFixture()
        defer { mac.cleanup() }
        await mac.transport.setRecord(lifecycleFixtureRecord(scope: mac.scope))
        let account = mac.makeAccount()
        await account.attach(mac.store)
        await discoverAndJoin(account)
        let owner = UUID()
        let resetState = try mac.store.loadStudyResetState()
        await account.reviewSharedReset(settingsReviewOwner: owner)?.value
        XCTAssertEqual(account.progressResetControl?.kind, .publish)
        XCTAssertFalse(account.presentsResetReview(in: UUID()))
        await assertMacActivationReads(0, on: mac)
        account.settingsReviewDidClose(owner)
        XCTAssertNil(account.progressResetControl)
        await assertMacActivationReads(1, on: mac)
        let pendingOwner = UUID()
        await mac.transport.pauseAccountCheck()
        let pending = try XCTUnwrap(account.reviewSharedReset(settingsReviewOwner: pendingOwner))
        await mac.transport.waitForPausedAccountCheck()
        account.settingsReviewDidClose(pendingOwner)
        await mac.transport.resumeAccountCheck()
        await pending.value
        XCTAssertNil(account.progressResetControl)
        XCTAssertFalse(account.checkingStudyReset)
        XCTAssertEqual(try mac.store.loadStudyResetState(), resetState)
        let writes = await mac.transport.saveAttempts
        XCTAssertEqual(writes, 0)

    }

    @MainActor func testMacClosedSettingsReleasesShareSelectionAndReview() async throws {
        let mac = try ICloudFixture()
        defer { mac.cleanup() }
        await mac.transport.setRecord(lifecycleFixtureRecord(scope: mac.scope))
        let account = mac.makeAccount()
        await account.attach(mac.store)
        await discoverAndJoin(account)
        account.setEnabled(false, from: account.syncPreferenceControl)
        XCTAssertTrue(mac.store.setRequestedSpeed(.moderatelyFast))
        await discoverAndJoin(account)
        let hold = try XCTUnwrap(mac.store.appleRejoinHold())
        let first = UUID(), replacement = UUID()
        let live = try XCTUnwrap(account.earlierShareAuthority())
        let flow = account.earlierShare

        await flow.review(live, settingsReviewOwner: first)?.value
        guard case .select = flow.stage else { return XCTFail("Expected a Share selection.") }
        XCTAssertNil(flow.review(live, settingsReviewOwner: replacement), "Another Settings window cannot replace this selection.")
        await assertMacActivationReads(0, on: mac)
        account.settingsReviewDidClose(first)
        if case .select = flow.stage { XCTFail("The abandoned Share selection is still presented.") }
        await assertMacActivationReads(1, on: mac)

        await flow.review(live, settingsReviewOwner: replacement)?.value
        guard case .select(let selection) = flow.stage else { return XCTFail("Expected a new Share selection.") }
        await flow.reviewSelection(Set(selection.rows.map(\.id)), draftID: selection.id, live: live)?.value
        guard case .review(let review) = flow.stage else { return XCTFail("Expected a final Share review.") }
        XCTAssertEqual(flow.reviewOwner, replacement)
        account.settingsReviewDidClose(first)
        await assertMacActivationReads(0, on: mac)
        account.settingsReviewDidClose(replacement)
        if case .review = flow.stage { XCTFail("The abandoned final Share review is still presented.") }
        await assertMacActivationReads(1, on: mac)
        if case .idle = flow.stage { XCTAssertNil(flow.confirm(review.id, live: live)) }
        let pendingOwner = UUID()
        await mac.transport.pauseAccountCheck()
        let pending = try XCTUnwrap(flow.review(live, settingsReviewOwner: pendingOwner))
        await mac.transport.waitForPausedAccountCheck()
        account.settingsReviewDidClose(pendingOwner)
        await mac.transport.resumeAccountCheck()
        await pending.value
        if case .idle = flow.stage {} else { XCTFail("A late read restored the Share review.") }
        XCTAssertEqual(try mac.store.appleRejoinHold(), hold)
        XCTAssertFalse(mac.store.earlierShareEvidence.exists)
        let writes = await mac.transport.saveAttempts
        XCTAssertEqual(writes, 0)

        await flow.review(live, settingsReviewOwner: first)?.value
        guard case .select(let finalSelection) = flow.stage else { return XCTFail("Expected another Share selection.") }
        await flow.reviewSelection(Set(finalSelection.rows.map(\.id)), draftID: finalSelection.id, live: live)?.value
        guard case .review(let finalReview) = flow.stage else { return XCTFail("Expected another final Share review.") }
        await mac.transport.pauseAccountCheck()
        let publishing = try XCTUnwrap(flow.confirm(finalReview.id, live: live))
        await mac.transport.waitForPausedAccountCheck()
        XCTAssertTrue(flow.isPublishing)
        if case .review(let heldReview) = flow.stage {
            XCTAssertEqual(heldReview.id, finalReview.id)
        } else {
            XCTFail("The confirmed review controls should stay in place while the write checks.")
        }
        account.settingsReviewDidClose(first)
        XCTAssertTrue(flow.isPublishing, "Closing Settings cannot cancel an already confirmed Share.")
        await mac.transport.resumeAccountCheck()
        await publishing.value
        XCTAssertFalse(flow.isPublishing)
        let writesAfterConfirm = await mac.transport.saveAttempts
        XCTAssertEqual(writesAfterConfirm, writes + 1)
    }

    @MainActor func testMacActivationDoesNotQueueDuringSyncOrDisplaceResetAndShareReviews() async throws {
        let mac = try ICloudFixture()
        defer { mac.cleanup() }
        await mac.transport.setRecord(lifecycleFixtureRecord(scope: mac.scope))
        let account = mac.makeAccount()
        let store = mac.store
        await account.attach(store)
        await discoverAndJoin(account)
        XCTAssertTrue(account.enabled)

        let initialReads = await mac.transport.loadAttempts
        await mac.transport.pauseAccountCheck()
        let running = Task { await account.sync() }
        await mac.transport.waitForPausedAccountCheck()
        XCTAssertTrue(store.syncing)
        _ = await mac.activateApplication()
        XCTAssertTrue(store.syncing)
        await mac.transport.resumeAccountCheck()
        await running.value
        let settledReads = await mac.transport.loadAttempts
        XCTAssertEqual(settledReads, initialReads + 1, "Activation must not queue a second read")
        XCTAssertNil(store.error)

        await account.reviewSharedReset()?.value
        let reset = try XCTUnwrap(account.progressResetControl)
        let resetReads = await mac.transport.loadAttempts
        _ = await mac.activateApplication()
        let afterResetOffer = await mac.transport.loadAttempts
        XCTAssertEqual(afterResetOffer, resetReads)
        XCTAssertEqual(account.progressResetControl, reset)
        account.dismissProgressReset(reset)

        account.setEnabled(false, from: account.syncPreferenceControl)
        XCTAssertTrue(store.setRequestedSpeed(.moderatelyFast))
        await discoverAndJoin(account)
        let review = try await reviewShare(account) { $0.title == store.t("Playback speed", "朗读速度") }
        let shareReads = await mac.transport.loadAttempts
        let writes = await mac.transport.saveAttempts
        _ = await mac.activateApplication()
        let afterShareOffer = await mac.transport.loadAttempts
        let afterWrites = await mac.transport.saveAttempts
        XCTAssertEqual(afterShareOffer, shareReads)
        XCTAssertEqual(afterWrites, writes)
        guard case .review(let current) = account.earlierShare.stage else {
            return XCTFail("Activation displaced the Share confirmation")
        }
        XCTAssertEqual(current.id, review.id)
        XCTAssertEqual(store.requestedSpeed, .moderatelyFast)
        XCTAssertNil(store.error)
    }
    #endif

    @MainActor func testICloudReviewsUseSameEligibilityDuringHeldShareAndReset() async throws {
        let fixture = try ICloudFixture()
        defer { fixture.cleanup() }
        await fixture.transport.setRecord(lifecycleFixtureRecord(scope: fixture.scope))
        let account = fixture.makeAccount()
        await account.attach(fixture.store)
        await discoverAndJoin(account)
        account.setEnabled(false, from: account.syncPreferenceControl)
        XCTAssertTrue(fixture.store.setRequestedSpeed(.moderatelyFast))
        await discoverAndJoin(account)
        XCTAssertTrue(account.canReviewRemoval)
        XCTAssertTrue(account.canReviewSharedReset)

        var redraws = 0
        let redraw = account.objectWillChange.sink { _ in redraws += 1 }
        defer { redraw.cancel() }
        let live = try XCTUnwrap(account.earlierShareAuthority())
        await fixture.transport.pauseAccountCheck()
        let sharing = try XCTUnwrap(account.earlierShare.review(live))
        await fixture.transport.waitForPausedAccountCheck()
        XCTAssertTrue(account.earlierShare.isBusy)
        XCTAssertGreaterThan(redraws, 0, "A rendered Settings view must be notified by nested Share changes")
        XCTAssertFalse(account.canReviewRemoval)
        XCTAssertFalse(account.canReviewSharedReset)
        XCTAssertFalse(account.canCheckICloudFromSettings)
        XCTAssertNotNil(account.iCloudActionFeedback)
        XCTAssertNil(account.reviewLearnerRecord(forRemoval: true))
        XCTAssertNil(account.reviewSharedReset())
        await fixture.transport.resumeAccountCheck()
        await sharing.value

        guard case .select(let selection) = account.earlierShare.stage else {
            return XCTFail("The held Share should reach its own review")
        }
        XCTAssertFalse(account.canReviewRemoval, "An open selection still owns the review")
        XCTAssertFalse(account.canReviewSharedReset)
        account.earlierShare.cancel(selection.id)
        XCTAssertTrue(account.canReviewRemoval)
        XCTAssertTrue(account.canReviewSharedReset)

        await fixture.transport.pauseAccountCheck()
        let resetting = try XCTUnwrap(account.reviewSharedReset())
        await fixture.transport.waitForPausedAccountCheck()
        XCTAssertTrue(account.checkingStudyReset)
        XCTAssertFalse(account.canReviewRemoval)
        XCTAssertFalse(account.canReviewSharedReset)
        XCTAssertNil(account.reviewLearnerRecord(forRemoval: true))
        await fixture.transport.resumeAccountCheck()
        await resetting.value
        let reset = try XCTUnwrap(account.progressResetControl)
        XCTAssertTrue(account.canConfirmProgressReset(reset))
        XCTAssertFalse(account.canReviewRemoval)
        account.dismissProgressReset(reset)
        XCTAssertTrue(account.canReviewRemoval)
        XCTAssertTrue(account.canReviewSharedReset)
    }

    @MainActor func testEarlierShareControllerPublishesOnlySelectedRowsAndDeclineOrStaleCannotWrite() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        let plan = try XCTUnwrap(source.plan)
        source.set("pref/theme", "light")
        source.review(try XCTUnwrap(plan.words.first))
        await sender.sync()
        await f.optIn(peer, receiver)
        let word = try XCTUnwrap(plan.words.dropFirst().first)
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.review(word)
        source.save(word)
        source.set("pref/theme", "dark")
        await discoverAndJoin(sender)
        let initialWrites = await f.transport.saveAttempts
        let label = source.t("Appearance", "外观")
        let canceled = try await reviewShare(sender) { $0.title != label }
        XCTAssertEqual(canceled.rows.count, 2)
        sender.earlierShare.cancel(canceled.id)
        XCTAssertNil(sender.earlierShare.confirm(canceled.id, live: try XCTUnwrap(sender.earlierShareAuthority())))
        let afterCancel = await f.transport.saveAttempts
        XCTAssertEqual(afterCancel, initialWrites)
        XCTAssertFalse(source.earlierShareEvidence.exists)

        let stale = try await reviewShare(sender) { $0.title != label }
        peer.set("pref/rate", 1.25)
        await receiver.sync()
        let beforeStale = await f.transport.saveAttempts
        await sender.earlierShare.confirm(stale.id, live: try XCTUnwrap(sender.earlierShareAuthority()))?.value
        let afterStale = await f.transport.saveAttempts
        XCTAssertEqual(afterStale, beforeStale)
        XCTAssertFalse(source.earlierShareEvidence.exists)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source), .init(studyActions: 1, preferencesAndBookmarks: 2, nextDayChoices: 0))

        await f.transport.varySystemFieldsOnRead()
        let canonical = await f.transport.record
        let predecessor = try XCTUnwrap(canonical)
        var tampered = try CourseRecordPayload.decode(predecessor.payload)
        try tampered.set("pref/language", "zh", device: peer.device)
        let nilIdentity = CloudRevision(scopeID: predecessor.revision.scopeID, key: predecessor.revision.key,
                                        systemFields: predecessor.revision.systemFields, generation: predecessor.generation,
                                        version: predecessor.recordVersion)
        for invalid in [VersionedRecord(payload: try CourseRecordPayload.encode(tampered), schemaVersion: predecessor.schemaVersion,
                                        revision: predecessor.revision),
                        VersionedRecord(payload: predecessor.payload, schemaVersion: predecessor.schemaVersion, revision: nilIdentity)] {
            let review = try await reviewShare(sender) { $0.title != label }
            await f.transport.returnPreviousRecordOnNextLoad(invalid)
            await sender.earlierShare.confirm(review.id, live: try XCTUnwrap(sender.earlierShareAuthority()))?.value
            let attempted = await f.transport.saveAttempts
            XCTAssertEqual(attempted, beforeStale)
            XCTAssertFalse(source.earlierShareEvidence.exists)
        }
        let current = try await reviewShare(sender) { $0.title != label }
        let originallyReviewed = await f.transport.lastOrdinaryReadRevision
        await sender.earlierShare.confirm(current.id, live: try XCTUnwrap(sender.earlierShareAuthority()))?.value
        let confirmingRead = await f.transport.lastOrdinaryReadRevision
        let submitted = await f.transport.lastSubmittedRevision
        XCTAssertNotEqual(confirmingRead?.systemFields, originallyReviewed?.systemFields)
        XCTAssertEqual(submitted, originallyReviewed, "Send the original archived condition, not the new read’s representation.")
        XCTAssertFalse(source.earlierShareEvidence.exists)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source), .init(studyActions: 0, preferencesAndBookmarks: 1, nextDayChoices: 0))
        await receiver.refresh()
        XCTAssertTrue(peer.isReviewed(word))
        XCTAssertTrue(peer.isSaved(word))
        XCTAssertEqual(peer.theme, "light")
        XCTAssertEqual(peer.rate, 1.25)
        let counts = await f.transport.saveAttempts
        XCTAssertEqual(counts, beforeStale + 1)
        let wire = try await f.checkedRecord(for: peer).replica
        XCTAssertEqual(try wire.get("pref/theme", as: String.self), "light")
    }

    @MainActor func testEarlierShareAsksForAnUnpublishedAssignmentBeforeSharingItsReview() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        let word = try XCTUnwrap(source.plan?.words.first)
        source.review(word)
        await discoverAndJoin(sender)
        let review = try await reviewShare(sender) { $0.title == source.t("Word reviewed", "单词已复习") }
        XCTAssertTrue(review.rows.isEmpty)
        XCTAssertEqual(review.unavailable, 1)
        XCTAssertNil(sender.earlierShare.confirm(review.id, live: try XCTUnwrap(sender.earlierShareAuthority())))
        sender.earlierShare.cancel(review.id)
        let before = await f.transport.saveAttempts
        XCTAssertEqual(before, 0)
        let withAssignment = try await reviewShare(sender) { _ in true }
        XCTAssertEqual(withAssignment.rows.count, 2)
        await sender.earlierShare.confirm(withAssignment.id, live: try XCTUnwrap(sender.earlierShareAuthority()))?.value
        await f.optIn(peer, receiver)
        XCTAssertTrue(peer.isReviewed(word))
        let after = await f.transport.saveAttempts
        XCTAssertEqual(after, 1)
    }

    @MainActor func testEarlierShareControllerRecoversLostReplyAfterReopenAndIndependentPeerEdit() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let name = "atelier-share-reopen-\(UUID().uuidString)"
        var (source, sender) = try f.install(named: name)
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.set("pref/theme", "dark")
        source.set("pref/language", "en")
        await discoverAndJoin(sender)
        let owner = UUID()
        let reviewed = try await reviewShare(sender, settingsReviewOwner: owner) { $0.title == source.t("Appearance", "外观") }
        await f.transport.loseNextOrdinaryReply()
        await f.transport.pauseNextSubmittedSave()
        let sharing = try XCTUnwrap(sender.earlierShare.confirm(reviewed.id, live: try XCTUnwrap(sender.earlierShareAuthority())))
        let submitted = await f.transport.waitForSubmittedSave()
        XCTAssertTrue(submitted)
        sender.settingsReviewDidClose(owner)
        XCTAssertTrue(sender.earlierShare.isBusy, "Closing Settings cannot cancel a confirmed Share.")
        await f.transport.resumeSubmittedSave(commit: true)
        await sharing.value
        XCTAssertTrue(source.earlierShareEvidence.exists)
        let initialPending = try XCTUnwrap(sender.earlierSharePendingControl)
        let pendingEvidence = try XCTUnwrap(source.earlierShareEvidence.load())
        sender.settingsReviewDidClose(owner)
        XCTAssertEqual(sender.earlierSharePendingControl, initialPending)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source)?.preferencesAndBookmarks, 2)
        XCTAssertFalse(source.replica.entries.keys.contains { $0.contains("share") })

        await receiver.refresh()
        XCTAssertEqual(peer.theme, "dark")
        peer.set("pref/theme", "light")
        peer.set("pref/rate", 1.25)
        await receiver.sync()
        let peerRecord = await f.transport.record
        let peerRevision = try XCTUnwrap(peerRecord).revision
        let before = await f.transport.lifecycleCounts()
        (source, sender) = try f.install(named: name)
        await sender.attach(source)
        let cold = await f.transport.lifecycleCounts()
        XCTAssertEqual(cold, before)
        XCTAssertFalse(sender.enabled)
        XCTAssertNil(sender.recoverEarlierShare(initialPending))
        await discoverAndJoin(sender)
        XCTAssertTrue(sender.enabled)
        XCTAssertEqual(source.rate, 1.25)
        XCTAssertTrue(source.earlierShareEvidence.exists)
        let pending = try XCTUnwrap(sender.earlierSharePendingControl)
        XCTAssertNil(sender.recoverEarlierShare(initialPending))
        XCTAssertEqual(source.theme, "dark", "The held value stays local until evidence is checked.")
        await sender.recoverEarlierShare(pending)?.value
        let after = await f.transport.lifecycleCounts()
        let afterRecord = await f.transport.record
        XCTAssertEqual(before.last, after.last, "Recovery must never resend a Share.")
        XCTAssertEqual(afterRecord?.revision, peerRevision)
        XCTAssertFalse(source.earlierShareEvidence.exists)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source)?.preferencesAndBookmarks, 1)
        await sender.refresh()
        XCTAssertEqual(source.theme, "light", "Recovery does not revert the newer peer edit.")
        XCTAssertEqual(source.rate, 1.25)
        let wire = try await f.checkedRecord(for: source).replica
        XCTAssertNil(wire.entries["pref/language"])

        // Simulate interruption after the exact local hold update but before receipt cleanup.
        _ = try source.earlierShareEvidence.begin(PendingEarlierShare.restore(pendingEvidence.proof))
        await sender.recoverEarlierShare(try XCTUnwrap(sender.earlierSharePendingControl))?.value
        let repeated = await f.transport.lifecycleCounts()
        XCTAssertEqual(repeated.last, after.last)
        XCTAssertFalse(source.earlierShareEvidence.exists)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source)?.preferencesAndBookmarks, 1)
    }

    @MainActor func testEarlierShareLatestReceiptSupersedesAndDismissalCannotReleaseHeldWork() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.set("pref/theme", "dark")
        await discoverAndJoin(sender)
        let first = try await reviewShare(sender) { _ in true }
        await f.transport.loseNextOrdinaryReply()
        await sender.earlierShare.confirm(first.id, live: try XCTUnwrap(sender.earlierShareAuthority()))?.value
        let pending = try XCTUnwrap(sender.earlierSharePendingControl)
        XCTAssertTrue(source.earlierShareEvidence.exists)

        await receiver.refresh()
        receiver.setEnabled(false, from: receiver.syncPreferenceControl)
        peer.set("pref/rate", 1.25)
        await discoverAndJoin(receiver)
        let second = try await reviewShare(receiver) { _ in true }
        await receiver.earlierShare.confirm(second.id, live: try XCTUnwrap(receiver.earlierShareAuthority()))?.value
        let beforeRecovery = await f.transport.saveAttempts
        await sender.recoverEarlierShare(pending)?.value
        let afterRecovery = await f.transport.saveAttempts
        XCTAssertEqual(afterRecovery, beforeRecovery)
        XCTAssertTrue(source.earlierShareEvidence.exists)
        XCTAssertTrue(sender.earlierShare.message?.contains("latest Share receipt") == true)
        sender.dismissEarlierShare(pending)
        XCTAssertFalse(source.earlierShareEvidence.exists)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source)?.preferencesAndBookmarks, 1)
        XCTAssertNil(sender.recoverEarlierShare(pending))
        let wire = try await f.checkedRecord(for: peer).replica
        XCTAssertEqual(try wire.get("pref/theme", as: String.self), "dark")
        XCTAssertEqual(try wire.get("pref/rate", as: Double.self), 1.25)
    }

    @MainActor func testEarlierShareInFlightWithdrawalCannotSettleInTheNewConsent() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        await f.optIn(source, sender)
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.set("pref/theme", "dark")
        await discoverAndJoin(sender)
        let review = try await reviewShare(sender) { _ in true }
        await f.transport.pauseNextSave()
        let inFlight = try XCTUnwrap(sender.earlierShare.confirm(review.id, live: try XCTUnwrap(sender.earlierShareAuthority())))
        _ = await f.transport.waitForPausedSave()
        XCTAssertTrue(source.earlierShareEvidence.exists)
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        await discoverAndJoin(sender)
        await f.transport.resumeSave()
        await inFlight.value
        XCTAssertTrue(sender.enabled)
        XCTAssertTrue(source.earlierShareEvidence.exists)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source)?.preferencesAndBookmarks, 1)
        await sender.recoverEarlierShare(try XCTUnwrap(sender.earlierSharePendingControl))?.value
        XCTAssertFalse(source.earlierShareEvidence.exists)
        XCTAssertNil(try sender.earlierStudyWorkSummary(for: source))
    }

    @MainActor func testEarlierShareUnresolvedEvidenceBlocksCleanAutomaticResetAndCannotFollowResetOrRemoval() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.set("pref/theme", "dark")
        await discoverAndJoin(sender)
        let share = try await reviewShare(sender) { _ in true }
        await f.transport.loseNextOrdinaryReply()
        await sender.earlierShare.confirm(share.id, live: try XCTUnwrap(sender.earlierShareAuthority()))?.value
        let pending = try XCTUnwrap(sender.earlierSharePendingControl)
        source.set("pref/theme", "light")
        await sender.sync()
        XCTAssertTrue(source.earlierShareEvidence.exists)
        XCTAssertNil(try sender.earlierStudyWorkSummary(for: source), "Only the unresolved Share is pending.")
        await receiver.refresh()
        let originalEpoch = source.epoch
        try await confirmedReset(receiver)
        let resetRecord = await f.transport.record
        XCTAssertNoThrow(try CourseRecordPayload.decode(XCTUnwrap(resetRecord).payload), "Reset must discard the prior Share seal.")
        await sender.refresh()
        XCTAssertEqual(source.epoch, originalEpoch)
        let choice = try XCTUnwrap(sender.progressResetControl)
        XCTAssertEqual(choice.kind, .continueLocally)
        XCTAssertNil(sender.recoverEarlierShare(pending))
        await sender.confirmProgressReset(choice)?.value
        XCTAssertEqual(source.epoch, peer.epoch)
        XCTAssertFalse(source.earlierShareEvidence.exists)
        XCTAssertNil(sender.recoverEarlierShare(pending))

        await receiver.reviewLearnerRecord(forRemoval: true)?.value
        await receiver.confirmLearnerAction(try XCTUnwrap(receiver.learnerAction))?.value
        await sender.refresh()
        XCTAssertFalse(sender.enabled)
        XCTAssertNil(sender.recoverEarlierShare(pending))
        let blank = await f.transport.learnerSnapshot
        XCTAssertEqual(Set(try XCTUnwrap(blank).revision.presentKeys), LearnerRecordField.blankKeys)
    }

    @MainActor func testEarlierSharePendingReceiptCannotSettleInAReplacementProfile() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        let retired = source.scope
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.set("pref/theme", "dark")
        await discoverAndJoin(sender)
        let reviewed = try await reviewShare(sender) { _ in true }
        await f.transport.loseNextOrdinaryReply()
        await sender.earlierShare.confirm(reviewed.id, live: try XCTUnwrap(sender.earlierShareAuthority()))?.value
        let pending = try XCTUnwrap(sender.earlierSharePendingControl)
        let oldEvidence = source.earlierShareEvidence
        XCTAssertTrue(oldEvidence.exists)
        await receiver.reviewLearnerRecord(forRemoval: true)?.value
        await receiver.confirmLearnerAction(try XCTUnwrap(receiver.learnerAction))?.value
        await receiver.setEnabled(true, from: receiver.syncPreferenceControl)?.value
        await receiver.confirmLearnerAction(try XCTUnwrap(receiver.learnerAction))?.value
        let beforeRecovery = await f.transport.saveAttempts
        await sender.recoverEarlierShare(pending)?.value
        let afterRecovery = await f.transport.saveAttempts
        XCTAssertEqual(afterRecovery, beforeRecovery)
        XCTAssertTrue(oldEvidence.exists)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source)?.preferencesAndBookmarks, 1)

        await sender.refresh()
        XCTAssertFalse(sender.enabled)
        await discoverAndJoin(sender)
        XCTAssertTrue(sender.enabled)
        XCTAssertNotEqual(source.scope, retired)
        XCTAssertEqual(source.theme, "system")
        XCTAssertFalse(source.earlierShareEvidence.exists)
        XCTAssertNil(sender.recoverEarlierShare(pending))
        try source.activate(retired)
        XCTAssertEqual(source.theme, "dark")
    }

    @MainActor func testLocalOnlyResetCanReturnToUnchangedICloudWithoutUploadingOfflineWork() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let name = "atelier-local-reset-return-\(UUID().uuidString)"
        var (source, sender) = try f.install(named: name)
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        let shared = try XCTUnwrap(source.plan?.words.first)
        source.review(shared)
        source.set("pref/theme", "light")
        await sender.sync()
        await f.optIn(peer, receiver)
        let cloudEpoch = source.epoch
        let held = try XCTUnwrap(source.plan?.words.dropFirst().first)

        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.review(held)
        source.save(held)
        source.set("pref/theme", "dark")
        await discoverAndJoin(sender)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source), .init(studyActions: 1, preferencesAndBookmarks: 2, nextDayChoices: 0))
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        sender.resetStudyLocally(generation: source.generation, epoch: source.epoch, from: sender.syncPreferenceControl)
        let offlineEpoch = source.epoch
        XCTAssertNotEqual(offlineEpoch, cloudEpoch)
        let offlineWord = try XCTUnwrap(source.plan?.words.first)
        source.review(offlineWord)
        let privateWork = source.workKey(.vocab, item: offlineWord.id)
        let beforeReopen = await f.transport.lifecycleCounts()
        (source, sender) = try f.install(named: name)
        await sender.attach(source)
        let afterReopen = await f.transport.lifecycleCounts()
        XCTAssertEqual(afterReopen, beforeReopen)
        await discoverAndJoin(sender)
        XCTAssertFalse(sender.enabled)
        XCTAssertEqual(source.epoch, offlineEpoch)
        let offer = try XCTUnwrap(sender.progressResetControl)
        XCTAssertEqual(offer.kind, .returnToCloud)
        sender.stayOfflineAfterReset(offer)
        XCTAssertEqual(try source.replica.get(privateWork, as: Bool.self), true)
        XCTAssertEqual(source.theme, "dark")
        XCTAssertTrue(source.isSaved(held))
        await discoverAndJoin(sender)
        let returnToCloud = try XCTUnwrap(sender.progressResetControl)
        await sender.confirmProgressReset(returnToCloud)?.value
        XCTAssertTrue(sender.enabled)
        XCTAssertEqual(source.epoch, cloudEpoch)
        XCTAssertTrue(source.isReviewed(shared))
        XCTAssertFalse(source.isReviewed(held), "The old held review belongs to the archive, not the reactivated cloud plan.")
        XCTAssertEqual(source.theme, "dark")
        XCTAssertTrue(source.isSaved(held))
        XCTAssertNil(source.replica.entries[privateWork])
        let archive = try XCTUnwrap(source.latestLocalResetArchive())
        XCTAssertEqual(try archive.get(privateWork, as: Bool.self), true)
        XCTAssertEqual(try archive.get("study/\(cloudEpoch)/work/\(try XCTUnwrap(peer.plan).id)/vocab/\(held.id)",
                                     as: Bool.self), true)
        let final = await f.transport.lifecycleCounts()
        XCTAssertEqual(final.last, beforeReopen.last, "Returning must not perform Reset or upload earlier work.")
        await receiver.refresh()
        XCTAssertEqual(peer.epoch, cloudEpoch)
        XCTAssertFalse(peer.isSaved(held))
        XCTAssertFalse(peer.isReviewed(held))
    }

    @MainActor func testDefinitePreDispatchResetFailureDoesNotBlockLaterOrdinarySyncOrReset() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        let oldEpoch = source.epoch
        await sender.reviewSharedReset()?.value
        let reset = try XCTUnwrap(sender.progressResetControl)
        let before = await f.transport.saveAttempts
        await f.transport.setAccountFailure(.recoverable(.accountCheck, retryAfter: nil))
        await sender.confirmProgressReset(reset)?.value
        let rejected = await f.transport.saveAttempts
        XCTAssertEqual(rejected, before, "Failure before calling the record transport sends nothing.")
        XCTAssertNil(try source.loadStudyResetState().attemptedReset)
        XCTAssertEqual(source.epoch, oldEpoch)

        await f.transport.setAccountFailure(nil)
        source.set("pref/theme", "dark")
        await sender.refresh()
        await receiver.refresh()
        XCTAssertEqual(peer.theme, "dark")
        await f.transport.refuseNextDispatch(with: .recoverable(.network, retryAfter: nil))
        try await confirmedReset(sender)
        let adapterRefused = await f.transport.saveAttempts
        XCTAssertEqual(adapterRefused, before + 1, "The adapter also proved its refusal before dispatch.")
        XCTAssertNil(try source.loadStudyResetState().attemptedReset)
        try await confirmedReset(sender)
        await receiver.refresh()
        XCTAssertEqual(peer.epoch, source.epoch)
        XCTAssertNotEqual(peer.epoch, oldEpoch)
        let final = await f.transport.saveAttempts
        XCTAssertEqual(final, before + 2, "One ordinary write and one newly confirmed, deliberate Reset.")
    }

    @MainActor func testGuestResetKeepsLocalValuesAndDoesNotAuthorizeDiscovery() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let (guest, account) = try f.install()
        await account.attach(guest)
        let word = try XCTUnwrap(guest.plan?.words.first)
        guest.review(word)
        guest.save(word)
        guest.set("pref/theme", "dark")
        let local = guest.generation
        let epoch = guest.epoch
        let control = account.syncPreferenceControl
        account.resetStudyLocally(generation: local, epoch: epoch, from: control)
        XCTAssertNotEqual(guest.epoch, epoch)
        XCTAssertFalse(guest.hasWork)
        XCTAssertTrue(guest.isSaved(word))
        XCTAssertEqual(guest.theme, "dark")
        let newEpoch = guest.epoch
        account.resetStudyLocally(generation: local, epoch: epoch, from: control)
        XCTAssertEqual(guest.epoch, newEpoch)
        XCTAssertFalse(account.enabled)
        let io = await f.transport.lifecycleCounts()
        XCTAssertEqual(io, [0, 0, 0, 0, 0])
    }

    @MainActor private func confirmedReset(_ account: AccountController) async throws {
        await account.reviewSharedReset()?.value
        let control = try XCTUnwrap(account.progressResetControl)
        XCTAssertEqual(control.kind, .publish)
        await account.confirmProgressReset(control)?.value
    }

    @MainActor func testSyncedResetAdvancesACleanPeerWithAcknowledgedPartialWork() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        var playbackInvalidations = 0
        let (peer, receiver) = try f.install(onProfileChange: { playbackInvalidations += 1 })
        await f.optIn(source, sender)
        let original = try XCTUnwrap(source.plan)
        let savedWord = try XCTUnwrap(original.words.first)
        source.review(savedWord)
        source.save(savedWord)
        source.set("pref/theme", "dark")
        await sender.sync()
        await f.optIn(peer, receiver)
        let peerWord = try XCTUnwrap(peer.plan?.words.dropFirst().first)
        peer.review(peerWord)
        await receiver.sync()
        await sender.refresh()
        let oldRecord = await f.transport.record
        let preceding = try XCTUnwrap(oldRecord)
        let peerGeneration = peer.generation
        let stopCount = playbackInvalidations
        let sameProfile = peer.scope
        let oldPrefix = peer.prefix
        let oldWork = peer.workKey(.vocab, item: peerWord.id)
        let before = await f.transport.saveAttempts
        await sender.reviewSharedReset()?.value
        let afterReview = await f.transport.saveAttempts
        XCTAssertEqual(before, afterReview)
        await sender.confirmProgressReset(try XCTUnwrap(sender.progressResetControl))?.value
        let saved = await f.transport.record
        let current = try XCTUnwrap(saved)
        let revisionUsed = await f.transport.lastSubmittedRevision
        XCTAssertEqual(revisionUsed, preceding.revision)
        XCTAssertEqual(current.generation, preceding.generation)
        XCTAssertEqual(current.recordVersion, preceding.recordVersion)
        let wire = try CourseRecordPayload.decode(current.payload)
        XCTAssertFalse(wire.entries.keys.contains { $0.hasPrefix(oldPrefix + "/") })
        XCTAssertEqual(try StudyResetPolicy.receipt(in: wire)?.epoch, source.epoch)

        await receiver.refresh()
        XCTAssertEqual(peer.epoch, source.epoch)
        XCTAssertEqual(peer.scope, sameProfile)
        XCTAssertNil(receiver.progressResetControl)
        XCTAssertNotEqual(peer.generation, peerGeneration)
        XCTAssertEqual(playbackInvalidations, stopCount + 1)
        XCTAssertFalse(peer.hasWork)
        XCTAssertEqual(try peer.replica.get(oldWork, as: Bool.self), true, "The old facts stay in the local archive.")
        XCTAssertEqual(peer.theme, "dark")
        XCTAssertTrue(peer.isSaved(savedWord))
        let afterReset = await f.transport.saveAttempts
        XCTAssertEqual(afterReset, before + 1, "The clean peer applies without writing a second Reset.")

        let fresh = try XCTUnwrap(source.plan?.words.last)
        source.review(fresh)
        await sender.sync()
        await receiver.refresh()
        XCTAssertEqual(peer.plan?.id, source.plan?.id)
        XCTAssertTrue(peer.isReviewed(fresh))
        XCTAssertFalse(peer.isReviewed(peerWord))
    }

    @MainActor func testSyncedResetRequiresProofOfAnAdvancedRevisionInItsReply() async throws {
        for missingIdentity in [false, true] {
            let f = AppleCourseFixture()
            defer { f.cleanup() }
            _ = try await f.seed()
            let (source, sender) = try f.install()
            await f.optIn(source, sender)
            let epoch = source.epoch
            await f.transport.varySystemFieldsOnRead()
            await sender.reviewSharedReset()?.value
            let offer = try XCTUnwrap(sender.progressResetControl)
            let observed = await f.transport.lastOrdinaryReadRevision
            await f.transport.pauseNextSave()
            let pending = try XCTUnwrap(sender.confirmProgressReset(offer))
            let actualSave = await f.transport.waitForPausedSave()
            let submitted = await f.transport.lastSubmittedRevision
            XCTAssertEqual(submitted, observed, "The operation uses the archived fields originally reviewed.")
            let revisedArchive = actualSave.revision.systemFields + Data("/another archive".utf8)
            let reply = VersionedRecord(payload: actualSave.payload, schemaVersion: actualSave.schemaVersion, revision:
                CloudRevision(scopeID: actualSave.revision.scopeID, key: actualSave.revision.key, systemFields: revisedArchive,
                              generation: actualSave.generation, version: actualSave.recordVersion,
                              serverVersion: missingIdentity ? nil : submitted?.serverVersion))
            await f.transport.resumeSave(reply: reply)
            await pending.value
            XCTAssertEqual(source.epoch, epoch)
            let attempt = try XCTUnwrap(source.loadStudyResetState().attemptedReset)
            await sender.refresh()
            XCTAssertEqual(source.epoch, attempt.epoch, "Only the fresh read of a verified advancing revision settles the Reset.")
            let saves = await f.transport.saveAttempts
            XCTAssertEqual(saves, 1)
        }
    }

    @MainActor func testSyncedResetKeepsDraftOrLocalReadingUntilExplicitChoiceAfterReopen() async throws {
        for draft in [true, false] {
            let f = AppleCourseFixture()
            defer { f.cleanup() }
            _ = try await f.seed()
            let name = "atelier-reset-offline-\(UUID().uuidString)"
            let (source, sender) = try f.install()
            var (peer, receiver) = try f.install(named: name)
            await f.optIn(source, sender)
            source.review(try XCTUnwrap(source.plan?.words.first))
            await sender.sync()
            await f.optIn(peer, receiver)
            let old = peer.epoch
            let plan = try XCTUnwrap(peer.plan)
            let preservedKey: String
            if draft {
                let prompt = try XCTUnwrap(plan.prompts.first)
                peer.draftVerbAnswer("synthetic pending draft", for: prompt, in: try XCTUnwrap(peer.assignment))
                preservedKey = peer.workKey(.verbs, item: "draft/\(prompt.id)")
            } else {
                peer.toggleRead(.reading)
                preservedKey = peer.workKey(.reading)
            }
            let protected = try XCTUnwrap(peer.replica.entries[preservedKey])
            try await confirmedReset(sender)
            await receiver.refresh()
            XCTAssertEqual(peer.epoch, old)
            let choice = try XCTUnwrap(receiver.progressResetControl)
            XCTAssertEqual(choice.kind, .continueLocally)
            receiver.stayOfflineAfterReset(choice)
            XCTAssertFalse(receiver.enabled)
            let beforeReopen = await f.transport.lifecycleCounts()
            (peer, receiver) = try f.install(named: name)
            await receiver.attach(peer)
            let afterReopen = await f.transport.lifecycleCounts()
            XCTAssertEqual(afterReopen, beforeReopen)
            await discoverAndJoin(receiver)
            XCTAssertFalse(receiver.enabled)
            XCTAssertEqual(peer.epoch, old)
            let freshChoice = try XCTUnwrap(receiver.progressResetControl)
            XCTAssertEqual(freshChoice.kind, .continueLocally)
            XCTAssertNil(receiver.confirmProgressReset(choice))
            await receiver.confirmProgressReset(freshChoice)?.value
            XCTAssertTrue(receiver.enabled)
            XCTAssertEqual(peer.epoch, source.epoch)
            XCTAssertEqual(peer.replica.entries[preservedKey], protected)
            let remote = await f.transport.record
            let wire = try CourseRecordPayload.decode(XCTUnwrap(remote).payload)
            XCTAssertNil(wire.entries[preservedKey])
        }
    }

    @MainActor func testSyncedResetDoesNotReleaseHeldPreferencesOrBookmarks() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        let word = try XCTUnwrap(source.plan?.words.first)
        source.review(word)
        source.set("pref/theme", "light")
        await sender.sync()
        await f.optIn(peer, receiver)
        receiver.setEnabled(false, from: receiver.syncPreferenceControl)
        peer.set("pref/theme", "dark")
        peer.save(word)
        await discoverAndJoin(receiver)
        XCTAssertEqual(try receiver.earlierStudyWorkSummary(for: peer)?.preferencesAndBookmarks, 2)

        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.set("pref/language", "zh")
        await discoverAndJoin(sender)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source)?.preferencesAndBookmarks, 1)
        let old = peer.epoch
        try await confirmedReset(sender)
        XCTAssertEqual(source.languagePreference, "zh")
        await receiver.refresh()
        XCTAssertEqual(peer.epoch, old, "Held settings alone require a decision.")
        await receiver.confirmProgressReset(try XCTUnwrap(receiver.progressResetControl))?.value
        XCTAssertEqual(peer.epoch, source.epoch)
        XCTAssertEqual(peer.theme, "dark")
        XCTAssertTrue(peer.isSaved(word))
        XCTAssertEqual(try receiver.earlierStudyWorkSummary(for: peer)?.preferencesAndBookmarks, 2)
        peer.set("pref/rate", 1.25)
        await receiver.sync()
        let latest = await f.transport.record
        let wire = try CourseRecordPayload.decode(XCTUnwrap(latest).payload)
        XCTAssertEqual(try wire.get("pref/theme", as: String.self), "light")
        XCTAssertNil(wire.entries["saved/\(word.id)"])
        XCTAssertNil(wire.entries["pref/language"])
        XCTAssertEqual(try wire.get("pref/rate", as: Double.self), 1.25)
    }

    @MainActor func testSyncedResetRefusesStaleRevisionAndPeerChoiceAfterAnotherReset() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        let originalEpoch = source.epoch
        await sender.reviewSharedReset()?.value
        let stale = try XCTUnwrap(sender.progressResetControl)
        peer.set("pref/theme", "light")
        await receiver.sync()
        let beforeConflict = await f.transport.saveAttempts
        await sender.confirmProgressReset(stale)?.value
        let afterConflict = await f.transport.saveAttempts
        XCTAssertEqual(afterConflict, beforeConflict + 1, "A Reset may not retry a newer revision.")
        XCTAssertEqual(source.epoch, originalEpoch)
        let unchanged = await f.transport.record
        XCTAssertNil(try StudyResetPolicy.receipt(in: CourseRecordPayload.decode(XCTUnwrap(unchanged).payload)))
        await sender.refresh()
        XCTAssertEqual(source.theme, "light")

        peer.toggleRead(.reading)
        await f.transport.varySystemFieldsOnRead()
        try await confirmedReset(sender)
        let earlierServer = await f.transport.record
        await receiver.refresh()
        let earlier = try XCTUnwrap(receiver.progressResetControl)
        try await confirmedReset(sender)
        let second = source.epoch
        await receiver.confirmProgressReset(earlier)?.value
        XCTAssertEqual(peer.epoch, originalEpoch)
        await receiver.refresh()
        let latest = try XCTUnwrap(receiver.progressResetControl)
        XCTAssertNotEqual(latest, earlier)
        await f.transport.returnPreviousRecordOnNextLoad(try XCTUnwrap(earlierServer))
        let beforeRollback = await f.transport.saveAttempts
        await receiver.refresh()
        let afterRollback = await f.transport.saveAttempts
        XCTAssertEqual(beforeRollback, afterRollback)
        XCTAssertEqual(peer.epoch, originalEpoch)
        XCTAssertNil(receiver.progressResetControl, "An older observation cannot replace the latest decision.")
        XCTAssertEqual(try peer.loadStudyResetState().awaitingChoice?.sequence, 2)
        let server = await f.transport.record
        let current = try XCTUnwrap(server)
        var tampered = try CourseRecordPayload.decode(current.payload)
        try tampered.set("pref/language", "zh", device: source.device)
        let revision = current.revision
        let withoutIdentity = CloudRevision(scopeID: revision.scopeID, key: revision.key, systemFields: revision.systemFields,
                                            generation: revision.generation, version: revision.version)
        for invalid in [VersionedRecord(payload: try CourseRecordPayload.encode(tampered), schemaVersion: current.schemaVersion,
                                        revision: revision),
                        VersionedRecord(payload: current.payload, schemaVersion: current.schemaVersion, revision: withoutIdentity)] {
            await receiver.refresh()
            let offer = try XCTUnwrap(receiver.progressResetControl)
            await f.transport.returnPreviousRecordOnNextLoad(invalid)
            await receiver.confirmProgressReset(offer)?.value
            XCTAssertEqual(peer.epoch, originalEpoch)
            XCTAssertEqual(try peer.loadStudyResetState().awaitingChoice?.sequence, 2)
        }
        await receiver.refresh()
        let observation = await f.transport.lastOrdinaryReadRevision
        await receiver.confirmProgressReset(try XCTUnwrap(receiver.progressResetControl))?.value
        let checked = await f.transport.lastOrdinaryReadRevision
        XCTAssertNotEqual(observation?.systemFields, checked?.systemFields)
        XCTAssertEqual(peer.epoch, second)
        let record = await f.transport.record
        XCTAssertEqual(try StudyResetPolicy.receipt(in: CourseRecordPayload.decode(XCTUnwrap(record).payload))?.sequence, 2)
    }

    @MainActor func testUncommittedResetWithLostReplyOffersExitAfterColdRejoin() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let seed = try await f.seed()
        let name = "atelier-reset-uncommitted-\(UUID().uuidString)"
        var (source, sender) = try f.install(named: name)
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        let oldEpoch = source.epoch
        let before = await f.transport.saveAttempts
        // The transport was called; the error alone is not proof of no dispatch.
        await f.transport.failNextWrite(with: .recoverable(.network, retryAfter: nil))
        try await confirmedReset(sender)
        let after = await f.transport.saveAttempts
        let server = await f.transport.record
        XCTAssertEqual(after, before + 1)
        XCTAssertEqual(server, seed)
        XCTAssertNotNil(try source.loadStudyResetState().attemptedReset)

        (source, sender) = try f.install(named: name)
        await sender.attach(source)
        await discoverAndJoin(sender)
        XCTAssertEqual(source.epoch, oldEpoch)
        let choice = try XCTUnwrap(sender.progressResetControl, "An unchanged record must offer an explicit exit, not an indefinite check.")
        XCTAssertEqual(choice.kind, .stopChecking)
        await sender.confirmProgressReset(choice)?.value
        XCTAssertNil(try source.loadStudyResetState().attemptedReset)
        let afterDismissal = await f.transport.saveAttempts
        XCTAssertEqual(afterDismissal, after)
        if !sender.enabled { await discoverAndJoin(sender) }
        source.set("pref/theme", "dark")
        await sender.sync()
        await receiver.refresh()
        XCTAssertEqual(peer.theme, "dark")
        try await confirmedReset(sender)
        await receiver.refresh()
        XCTAssertEqual(source.epoch, peer.epoch)
        XCTAssertNotEqual(source.epoch, oldEpoch)
        let final = await f.transport.saveAttempts
        XCTAssertEqual(final, before + 3, "Only the original, the normal edit, and a newly approved Reset may dispatch.")
    }

    @MainActor func testUnconfirmedResetStopCheckingUsesFreshRevisionWhileTheSubmittedSaveIsSuspended() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        let epoch = source.epoch
        let owner = UUID()
        await sender.reviewSharedReset(settingsReviewOwner: owner)?.value
        let reviewed = try XCTUnwrap(sender.progressResetControl)
        await f.transport.pauseNextSubmittedSave()
        let save = try XCTUnwrap(sender.confirmProgressReset(reviewed))
        await f.transport.waitForSubmittedSave()
        let attempt = try XCTUnwrap(source.loadStudyResetState().attemptedReset)
        sender.settingsReviewDidClose(owner)
        XCTAssertTrue(sender.checkingStudyReset, "Closing Settings cannot cancel a confirmed Reset.")
        await sender.refresh()
        guard let stale = sender.progressResetControl else {
            await f.transport.resumeSubmittedSave(commit: false)
            await save.value
            return XCTFail("Refreshing while the submitted Reset is suspended should offer an exact choice.")
        }
        XCTAssertEqual(stale.kind, .stopChecking)
        sender.settingsReviewDidClose(owner)
        XCTAssertEqual(sender.progressResetControl, stale)
        XCTAssertEqual(try source.loadStudyResetState().attemptedReset, attempt)
        peer.set("pref/rate", 1.25)
        await receiver.sync()
        await sender.confirmProgressReset(stale)?.value
        XCTAssertEqual(try source.loadStudyResetState().attemptedReset, attempt)
        await sender.refresh()
        let current = try XCTUnwrap(sender.progressResetControl)
        XCTAssertNil(sender.confirmProgressReset(stale))
        let beforeDismissal = await f.transport.saveAttempts
        await sender.confirmProgressReset(current)?.value
        XCTAssertNil(try source.loadStudyResetState().attemptedReset)
        XCTAssertEqual(try source.loadStudyResetState().dismissedReset, attempt)
        await f.transport.resumeSubmittedSave(commit: true)
        await save.value
        let afterDismissal = await f.transport.saveAttempts
        XCTAssertEqual(afterDismissal, beforeDismissal, "The competing edit and consent change cannot produce a retry.")
        XCTAssertEqual(source.epoch, epoch)
        source.set("pref/theme", "dark")
        await sender.sync()
        await receiver.refresh()
        XCTAssertEqual(source.rate, 1.25)
        XCTAssertEqual(peer.theme, "dark")
    }

    @MainActor func testUnconfirmedResetLateCommitAfterDismissalRequiresAChoiceEvenWhenClean() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        let epoch = source.epoch
        await sender.reviewSharedReset()?.value
        let reviewed = try XCTUnwrap(sender.progressResetControl)
        await f.transport.pauseNextSubmittedSave()
        let save = try XCTUnwrap(sender.confirmProgressReset(reviewed))
        await f.transport.waitForSubmittedSave()
        let submitted = try XCTUnwrap(source.loadStudyResetState().attemptedReset)
        await sender.refresh()
        guard let dismissal = sender.progressResetControl else {
            await f.transport.resumeSubmittedSave(commit: false)
            await save.value
            return XCTFail("Missing unconfirmed Reset choice")
        }
        await sender.confirmProgressReset(dismissal)?.value
        await f.transport.resumeSubmittedSave(commit: true)
        await save.value
        XCTAssertEqual(source.epoch, epoch, "The old callback cannot settle a retired attempt.")
        await receiver.refresh()
        XCTAssertEqual(peer.epoch, submitted.epoch)
        await sender.refresh()
        XCTAssertEqual(source.epoch, epoch)
        let peerReset = try XCTUnwrap(sender.progressResetControl)
        XCTAssertEqual(peerReset.kind, .continueLocally)
        XCTAssertNil(sender.confirmProgressReset(dismissal))
        await sender.confirmProgressReset(peerReset)?.value
        XCTAssertEqual(source.epoch, submitted.epoch)
        let issued = await f.transport.saveAttempts
        XCTAssertEqual(issued, 1, "Checking, dismissal, and accepting late progress are read-only.")
    }

    @MainActor func testUnconfirmedResetCannotDismissADifferentDevicesReset() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        source.toggleRead(.reading)
        let work = source.workKey(.reading)
        let epoch = source.epoch
        await f.transport.failNextWrite(with: .recoverable(.network, retryAfter: nil))
        try await confirmedReset(sender)
        let pending = try XCTUnwrap(source.loadStudyResetState().attemptedReset)
        await sender.refresh()
        let old = try XCTUnwrap(sender.progressResetControl)
        XCTAssertEqual(old.kind, .stopChecking)
        try await confirmedReset(receiver)
        await sender.confirmProgressReset(old)?.value
        XCTAssertEqual(source.epoch, epoch)
        XCTAssertEqual(try source.loadStudyResetState().attemptedReset, pending)
        XCTAssertNil(try source.loadStudyResetState().dismissedReset)
        await sender.refresh()
        let choice = try XCTUnwrap(sender.progressResetControl)
        XCTAssertEqual(choice.kind, .continueLocally)
        XCTAssertNil(sender.confirmProgressReset(old))
        await sender.confirmProgressReset(choice)?.value
        XCTAssertEqual(source.epoch, peer.epoch)
        XCTAssertNotEqual(source.epoch, pending.epoch)
        XCTAssertEqual(try source.replica.get(work, as: Bool.self), true)
        let sent = await f.transport.saveAttempts
        XCTAssertEqual(sent, 2)
    }

    @MainActor func testUnconfirmedResetCanBeDismissedAfterAnOfflineResetWithoutMergingOrUploading() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let seed = try await f.seed()
        let name = "atelier-reset-stop-checking-offline-\(UUID().uuidString)"
        var (source, sender) = try f.install(named: name)
        await f.optIn(source, sender)
        await f.transport.failNextWrite(with: .recoverable(.network, retryAfter: nil))
        try await confirmedReset(sender)
        let attempt = try XCTUnwrap(source.loadStudyResetState().attemptedReset)
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        sender.resetStudyLocally(generation: source.generation, epoch: source.epoch, from: sender.syncPreferenceControl)
        let offlineEpoch = source.epoch
        let word = try XCTUnwrap(source.plan?.words.first)
        source.review(word)
        let work = source.workKey(.vocab, item: word.id)
        (source, sender) = try f.install(named: name)
        await sender.attach(source)
        await f.transport.varySystemFieldsOnRead()
        await discoverAndJoin(sender)
        XCTAssertFalse(sender.enabled)
        XCTAssertEqual(source.epoch, offlineEpoch)
        let dismissal = try XCTUnwrap(sender.progressResetControl)
        XCTAssertEqual(dismissal.kind, .stopChecking)
        await sender.confirmProgressReset(dismissal)?.value
        XCTAssertFalse(sender.enabled)
        XCTAssertEqual(source.epoch, offlineEpoch)
        XCTAssertEqual(try source.replica.get(work, as: Bool.self), true)
        await discoverAndJoin(sender)
        let returnToCloud = try XCTUnwrap(sender.progressResetControl)
        XCTAssertEqual(returnToCloud.kind, .returnToCloud)
        await sender.confirmProgressReset(returnToCloud)?.value
        XCTAssertTrue(sender.enabled)
        XCTAssertEqual(try source.loadStudyResetState().dismissedReset, attempt)
        XCTAssertEqual(try source.latestLocalResetArchive()?.get(work, as: Bool.self), true)
        let after = await f.transport.record
        XCTAssertEqual(after, seed)
        let issued = await f.transport.saveAttempts
        XCTAssertEqual(issued, 1)
    }

    @MainActor func testFreshJoinAfterResetDoesNotHoldCloudBootstrapEpoch() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        await f.optIn(source, sender)
        try await confirmedReset(sender)
        let first = source.epoch
        let (peer, receiver) = try f.install()
        await f.optIn(peer, receiver)
        XCTAssertEqual(peer.epoch, first)
        XCTAssertNil(try peer.appleRejoinHold())
        XCTAssertFalse(peer.syncMessage.contains("earlier work"))

        try await confirmedReset(sender)
        await receiver.refresh()
        XCTAssertEqual(peer.epoch, source.epoch)
        XCTAssertNotEqual(peer.epoch, first)
        XCTAssertNil(receiver.progressResetControl)
    }

    @MainActor func testExistingProfileWithHeldPathOrLostBaseIsNotTreatedAsFreshAfterReset() async throws {
        for lostBase in [false, true] {
            let f = AppleCourseFixture()
            defer { f.cleanup() }
            _ = try await f.seed()
            let name = "atelier-reset-existing-\(UUID().uuidString)"
            let (source, sender) = try f.install()
            let (peer, receiver) = try f.install(named: name)
            await f.optIn(source, sender)
            try await confirmedReset(sender)
            let first = source.epoch
            source.set("pref/theme", "light")
            await sender.sync()
            await f.optIn(peer, receiver)
            receiver.setEnabled(false, from: receiver.syncPreferenceControl)
            let path = "official:atelier-a1-extended/a1"
            peer.selectPath(path)
            if lostBase {
                let baseName = "base-\(StudyStore.digest(peer.scope)).json"
                try FileManager.default.removeItem(at: f.root.appendingPathComponent(name).appendingPathComponent(baseName))
            }
            await discoverAndJoin(receiver)
            let held = try XCTUnwrap(peer.appleRejoinHold())
            XCTAssertNotNil(held.stamps[CloudProjection.applePathPreference])
            XCTAssertEqual(held.stamps[StudyResetPolicy.epochKey] != nil, lostBase)
            XCTAssertEqual(held.stamps["pref/theme"] != nil, lostBase, "Unproven prior local entries aren't exempted by matching the remote.")
            let remote = try await f.checkedRecord(for: peer).replica
            XCTAssertNil(remote.entries[CloudProjection.applePathPreference])
            XCTAssertEqual(peer.pathID, path)
            try await confirmedReset(sender)
            await receiver.refresh()
            XCTAssertEqual(peer.epoch, first)
            XCTAssertEqual(receiver.progressResetControl?.kind, .continueLocally)
        }
    }

    @MainActor func testSyncedResetRecoversAnExactLostReplyWithoutReplayingIt() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let name = "atelier-reset-unknown-\(UUID().uuidString)"
        var (source, sender) = try f.install(named: name)
        await f.optIn(source, sender)
        let old = source.epoch
        await f.transport.loseNextOrdinaryReply()
        try await confirmedReset(sender)
        XCTAssertEqual(source.epoch, old)
        let attempted = try XCTUnwrap(source.loadStudyResetState().attemptedReset)
        let attempts = await f.transport.saveAttempts
        let committed = await f.transport.record
        XCTAssertEqual(try StudyResetPolicy.receipt(in: CourseRecordPayload.decode(XCTUnwrap(committed).payload)), attempted)
        (source, sender) = try f.install(named: name)
        await sender.attach(source)
        XCTAssertFalse(sender.enabled)
        await discoverAndJoin(sender)
        XCTAssertEqual(source.epoch, old)
        XCTAssertFalse(sender.enabled)
        let choice = try XCTUnwrap(sender.progressResetControl)
        await sender.confirmProgressReset(choice)?.value
        XCTAssertTrue(sender.enabled)
        XCTAssertEqual(source.epoch, attempted.epoch)
        let finalAttempts = await f.transport.saveAttempts
        XCTAssertEqual(finalAttempts, attempts)

        // Simulate process interruption after committing the profile but before clearing the decision file.
        try source.saveStudyResetState(StudyResetState(awaitingChoice: attempted, attemptedReset: attempted))
        (source, sender) = try f.install(named: name)
        await sender.attach(source)
        await discoverAndJoin(sender)
        XCTAssertTrue(sender.enabled)
        XCTAssertEqual(source.epoch, attempted.epoch)
        let recoveredAttempts = await f.transport.saveAttempts
        XCTAssertEqual(recoveredAttempts, attempts)
    }

    @MainActor func testSyncedResetInFlightCannotWriteAfterAccountChange() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        await f.optIn(source, sender)
        let profile = source.scope
        await sender.reviewSharedReset()?.value
        let control = try XCTUnwrap(sender.progressResetControl)
        await f.transport.pauseAccountCheck()
        let running = try XCTUnwrap(sender.confirmProgressReset(control))
        await f.transport.waitForPausedAccountCheck()
        let attempts = await f.transport.saveAttempts
        await f.transport.setICloud(.available(accountID: "different-for-reset"))
        await sender.accountNotification()
        await f.transport.resumeAccountCheck()
        await running.value
        let after = await f.transport.saveAttempts
        XCTAssertEqual(after, attempts)
        XCTAssertNil(sender.confirmProgressReset(control))
        XCTAssertFalse(sender.enabled)
        XCTAssertEqual(source.scope, "guest")
        try source.activate(profile)
        XCTAssertEqual(source.epoch, "initial")
    }

    @MainActor func testLifecyclePreparesBlankAndActivatesEmptyThroughDistinctConfirmations() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let (source, sender) = try f.install()
        source.set("pref/theme", "dark")
        await sender.attach(source)
        await sender.refresh()
        var counts = await f.transport.lifecycleCounts()
        XCTAssertEqual(counts, [0, 0, 0, 0, 0])
        let discovery = try XCTUnwrap(sender.setEnabled(true, from: sender.syncPreferenceControl))
        let checking = try XCTUnwrap(sender.syncSetupPresentation)
        guard case .checking(_, nil) = checking.step else { return XCTFail("Setup should show the check while sync is off") }
        await discovery.value
        let prepare = try XCTUnwrap(sender.learnerAction)
        let prepareSheet = try XCTUnwrap(sender.syncSetupPresentation)
        XCTAssertEqual(prepareSheet.id, checking.id)
        XCTAssertEqual(prepareSheet.step, .confirmation(prepare))
        XCTAssertEqual(prepare.action, .prepare)
        XCTAssertFalse(sender.enabled)
        counts = await f.transport.lifecycleCounts()
        XCTAssertEqual(counts, [1, 0, 0, 0, 0])
        let preparation = try XCTUnwrap(sender.confirmLearnerAction(prepare))
        let preparing = try XCTUnwrap(sender.syncSetupPresentation)
        XCTAssertEqual(preparing.id, prepareSheet.id)
        guard case .checking(_, .prepare) = preparing.step else { return XCTFail("Preparation should stay in the setup sheet") }
        await preparation.value
        XCTAssertNil(sender.confirmLearnerAction(prepare))
        let prepared = await f.transport.learnerSnapshot
        let blank = try XCTUnwrap(prepared)
        guard case .blank = LearnerRecordLifecycle.classify(blank) else { return XCTFail("Preparation was not data-free") }
        XCTAssertEqual(Set(blank.revision.presentKeys), LearnerRecordField.blankKeys)
        XCTAssertFalse(sender.enabled)
        let activate = try XCTUnwrap(sender.learnerAction)
        let startSheet = try XCTUnwrap(sender.syncSetupPresentation)
        XCTAssertEqual(startSheet.id, prepareSheet.id)
        XCTAssertNotEqual(startSheet.stepID, prepareSheet.stepID)
        XCTAssertEqual(startSheet.step, .confirmation(activate))
        sender.cancelSyncSetup(prepareSheet)
        sender.cancelSyncSetup(preparing)
        XCTAssertEqual(sender.syncSetupPresentation, startSheet)
        XCTAssertEqual(activate.action, .activate)
        sender.cancelSyncSetup(startSheet)
        XCTAssertNil(sender.syncSetupPresentation)
        XCTAssertNil(sender.confirmLearnerAction(activate))
        let stillBlank = await f.transport.learnerSnapshot
        XCTAssertEqual(stillBlank, blank, "Cancelling Start Sync must leave the prepared record untouched")
        await sender.setEnabled(true, from: sender.syncPreferenceControl)?.value
        let reopened = try XCTUnwrap(sender.syncSetupPresentation)
        let freshActivate = try XCTUnwrap(sender.learnerAction)
        XCTAssertNotEqual(reopened.id, startSheet.id)
        XCTAssertEqual(reopened.step, .confirmation(freshActivate))
        sender.cancelSyncSetup(startSheet)
        XCTAssertEqual(sender.syncSetupPresentation, reopened)
        await sender.confirmLearnerAction(freshActivate)?.value
        XCTAssertTrue(sender.enabled)
        XCTAssertNil(sender.syncSetupPresentation)
        XCTAssertNotEqual(source.scope, "guest")
        XCTAssertNotEqual(source.scope, f.scope.id)
        XCTAssertEqual(source.theme, "system")
        let active = await f.transport.record
        let confirmed = try XCTUnwrap(active)
        XCTAssertTrue(try CourseRecordPayload.decode(confirmed.payload).entries.isEmpty)
        counts = await f.transport.lifecycleCounts()
        XCTAssertEqual(Array(counts.dropFirst()), [1, 1, 1, 0])
        try source.activate("guest")
        XCTAssertEqual(source.theme, "dark")
    }

    @MainActor func testLifecycleJoinKeepsEditsMadeDuringConfirmationLocalAndBlocksUnknownAbsence() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let existing = try await f.seed()
        let (source, sender) = try f.install()
        await f.optIn(source, sender)
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        await sender.setEnabled(true, from: sender.syncPreferenceControl)?.value
        let join = try XCTUnwrap(sender.learnerAction)
        await f.transport.pauseAccountCheck()
        let pending = try XCTUnwrap(sender.confirmLearnerAction(join))
        await f.transport.waitForPausedAccountCheck()
        XCTAssertFalse(sender.enabled)
        source.set("pref/theme", "dark")
        await f.transport.resumeAccountCheck()
        await pending.value
        XCTAssertTrue(sender.enabled)
        XCTAssertEqual(source.theme, "dark")
        let afterJoin = await f.transport.record
        XCTAssertEqual(afterJoin, existing)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source)?.preferencesAndBookmarks, 1)

        await f.transport.setRecord(nil)
        source.set("pref/rate", 1.25)
        await sender.sync()
        let counts = await f.transport.lifecycleCounts()
        XCTAssertEqual(Array(counts[1...2]), [0, 0])
        XCTAssertEqual(counts.last, 0)
        XCTAssertFalse(source.syncMessage.contains("removed"))
        XCTAssertEqual(source.theme, "dark")
        XCTAssertFalse(sender.learnerAction?.action == .prepare)
    }

    @MainActor func testLifecycleRemovalRequiresItsExactReviewAndReEnrollmentUsesEmptySeparateProfile() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let seed = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        let retired = source.scope
        source.set("pref/theme", "dark")
        await sender.sync()
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        await sender.reviewLearnerRecord(forRemoval: true)?.value
        let stale = try XCTUnwrap(sender.learnerAction)
        XCTAssertEqual(stale.action, .remove)
        peer.set("pref/rate", 1.25)
        await receiver.sync()
        let before = await f.transport.record
        await sender.confirmLearnerAction(stale)?.value
        let afterStale = await f.transport.record
        XCTAssertEqual(afterStale, before)
        XCTAssertNil(sender.confirmLearnerAction(stale))

        await sender.reviewLearnerRecord(forRemoval: true)?.value
        let remove = try XCTUnwrap(sender.learnerAction)
        await sender.confirmLearnerAction(remove)?.value
        let removed = await f.transport.learnerSnapshot
        let snapshot = try XCTUnwrap(removed)
        guard case .blank(let blank) = LearnerRecordLifecycle.classify(snapshot) else { return XCTFail("Expected a blank version record") }
        XCTAssertNotEqual(blank.version, seed.recordVersion)
        XCTAssertEqual(Set(snapshot.revision.presentKeys), LearnerRecordField.blankKeys)
        XCTAssertFalse(sender.enabled)
        XCTAssertEqual(source.scope, retired)
        XCTAssertEqual(source.theme, "dark")
        await receiver.refresh()
        XCTAssertFalse(receiver.enabled, "A witnessed new blank ends the peer's old membership.")

        await sender.setEnabled(true, from: sender.syncPreferenceControl)?.value
        let activate = try XCTUnwrap(sender.learnerAction)
        XCTAssertEqual(activate.action, .activate)
        await sender.confirmLearnerAction(activate)?.value
        let active = await f.transport.record
        let newRecord = try XCTUnwrap(active)
        XCTAssertNotEqual(source.scope, retired)
        XCTAssertEqual(source.theme, "system")
        XCTAssertTrue(try CourseRecordPayload.decode(newRecord.payload).entries.isEmpty)
        XCTAssertNotEqual(newRecord.generation, seed.generation)
        try source.activate(retired)
        XCTAssertEqual(source.theme, "dark")
    }

    @MainActor func testPreviousProgressFromBuildFiveFilesPersistsOfflineWithoutRejoiningTheDeletedProfile() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let device = "atelier-reopen-\(UUID().uuidString)"
        var (source, sender) = try f.install(named: device)
        source.set("pref/theme", "light")
        await f.optIn(source, sender)
        let oldScope = source.scope
        let oldPlan = try XCTUnwrap(source.plan)
        let word = try XCTUnwrap(oldPlan.words.first)
        source.review(word)
        await sender.sync()
        let oldResume = try XCTUnwrap(source.resume)
        let directory = source.syncRelaunchDirectory
        let original = directory.appendingPathComponent(StudyStore.digest(oldScope) + ".json")
        let base = directory.appendingPathComponent("base-" + StudyStore.digest(oldScope) + ".json")
        let originalBytes = try Data(contentsOf: original), baseBytes = try Data(contentsOf: base)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("EarlierStudyCopies").path))

        await sender.reviewLearnerRecord(forRemoval: true)?.value
        await sender.confirmLearnerAction(try XCTUnwrap(sender.learnerAction))?.value
        await sender.setEnabled(true, from: sender.syncPreferenceControl)?.value
        await sender.confirmLearnerAction(try XCTUnwrap(sender.learnerAction))?.value
        XCTAssertTrue(sender.enabled)
        let newScope = source.scope
        XCTAssertNotEqual(newScope, oldScope)
        source.set("pref/theme", "dark")
        source.review(try XCTUnwrap(source.plan?.words.last))
        await sender.sync()
        let newRecord = await f.transport.record
        XCTAssertFalse(sender.canReviewPreviousProgress, "Opening a copy requires a separate Turn Off action.")
        await sender.setEnabled(false, from: sender.syncPreferenceControl)?.value
        let cloudCounts = await f.transport.lifecycleCounts()
        let owner = UUID()
        await sender.reviewPreviousProgress(in: owner)
        guard case .choices(let review, let rows) = sender.previousProgressState(in: owner) else {
            return XCTFail("No local review: \(String(describing: sender.previousProgressState(in: owner)))")
        }
        let choice = try XCTUnwrap(rows.first { $0.id == StudyStore.digest(oldScope) })
        XCTAssertEqual(choice.lesson, oldPlan.lesson.title)
        XCTAssertEqual(choice.wordReviews, 1)
        XCTAssertFalse(choice.hasOfflineCopy)
        let usingWrongWindow = await sender.openPreviousProgress(choice, from: review, in: UUID())
        XCTAssertFalse(usingWrongWindow)
        XCTAssertEqual(source.scope, newScope)
        let opened = await sender.openPreviousProgress(choice, from: review, in: owner)
        XCTAssertTrue(opened)
        XCTAssertTrue(source.isPreviousProgressCopy)
        XCTAssertFalse(sender.enabled)
        XCTAssertTrue(source.isReviewed(word))
        XCTAssertEqual(source.resume, oldResume)
        let secondWord = try XCTUnwrap(oldPlan.words.dropFirst().first)
        source.review(secondWord)
        source.set("pref/rate", 1.5)
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
        XCTAssertEqual(try Data(contentsOf: base), baseBytes)

        (source, sender) = try f.install(named: device)
        await sender.attach(source)
        XCTAssertEqual(source.scope, "guest")
        XCTAssertEqual(source.theme, "light")
        await sender.reviewPreviousProgress(in: owner)
        guard case .choices(let reopenedReview, let reopenedRows) = sender.previousProgressState(in: owner) else {
            return XCTFail("Cold start should allow a fresh, explicit review")
        }
        XCTAssertTrue(reopenedRows.contains { $0.id == StudyStore.digest(newScope) })
        let reopened = try XCTUnwrap(reopenedRows.first { $0.id == choice.id && $0.hasOfflineCopy })
        let oldReviewCannotOpen = await sender.openPreviousProgress(reopened, from: review, in: owner)
        XCTAssertFalse(oldReviewCannotOpen)
        let reopenedCopy = await sender.openPreviousProgress(reopened, from: reopenedReview, in: owner)
        XCTAssertTrue(reopenedCopy)
        XCTAssertTrue(source.isReviewed(secondWord))
        XCTAssertEqual(source.rate, 1.5)
        let countsAfterOffline = await f.transport.lifecycleCounts()
        XCTAssertEqual(countsAfterOffline, cloudCounts, "Only account checks, never cloud study reads or writes.")
        let export = try source.readableStudyExport(expectedGeneration: source.generation).prepare()
        XCTAssertTrue(String(decoding: try export.contents(), as: UTF8.self).contains(oldPlan.lesson.title))
        await discoverAndJoin(sender)
        XCTAssertEqual(source.scope, newScope)
        XCTAssertEqual(source.theme, "dark")
        XCTAssertNotEqual(source.rate, 1.5)
        let afterJoin = await f.transport.record
        XCTAssertEqual(afterJoin, newRecord, "Rejoining cannot publish any edits from the offline copy.")
        XCTAssertThrowsError(try export.contents()) { XCTAssertTrue($0 is CancellationError) }
    }

    @MainActor func testPreviousCopyUsesSelectedExpandedPlanAndRejectsSubstitutedReplica() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        await f.optIn(source, sender)
        let original = source.scope
        let plan = try XCTUnwrap(source.plan)
        source.review(try XCTUnwrap(plan.words.first))
        await sender.sync()
        await sender.setEnabled(false, from: sender.syncPreferenceControl)?.value
        let assignment = try XCTUnwrap(source.assignment)
        XCTAssertNotNil(source.learnMoreToday(in: assignment))
        source.review(try XCTUnwrap(source.plan?.words.last))
        var alternative = plan
        alternative.id = "zz-unselected-plan"
        alternative.lesson.title = "An unselected lesson"
        try source.commit { try $0.set("\(source.prefix)/plan/\(alternative.id)", alternative, device: source.device) }
        try source.activate("guest")
        let directory = source.syncRelaunchDirectory
        let owner = UUID()
        await sender.reviewPreviousProgress(in: owner)
        guard case .choices(let review, let rows) = sender.previousProgressState(in: owner) else { return XCTFail("Missing review") }
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.lesson, plan.lesson.title)
        XCTAssertEqual(row.wordReviews, 2, "The added word belongs to the selected plan, not the alternative.")
        let opened = await sender.openPreviousProgress(row, from: review, in: owner)
        XCTAssertTrue(opened)
        let target = directory.appendingPathComponent("EarlierStudyCopies/\(StudyStore.digest(source.scope))/study.json")
        source.resetProgress(expectedGeneration: source.generation)
        let copyEpoch = source.epoch
        let saved = try Data(contentsOf: target)
        sender.returnFromPreviousProgressToGuest()
        XCTAssertEqual(source.scope, "guest")

        try source.activate(original)
        source.resetProgress(expectedGeneration: source.generation)
        try source.activate("guest")
        await sender.reviewPreviousProgress(in: owner)
        guard case .choices(let laterReview, let laterRows) = sender.previousProgressState(in: owner) else { return XCTFail("Missing renewed review") }
        let laterCopy = try XCTUnwrap(laterRows.first, "A previously verified copy survives independent local Resets.")
        XCTAssertTrue(laterCopy.hasOfflineCopy)
        let guest = directory.appendingPathComponent(StudyStore.digest("guest") + ".json")
        try Data(contentsOf: guest).write(to: target, options: .atomic)
        let substituted = await sender.openPreviousProgress(laterCopy, from: laterReview, in: owner)
        XCTAssertFalse(substituted, "A valid replica at the same path does not inherit the offline copy's provenance.")
        XCTAssertEqual(source.scope, "guest")
        sender.cancelPreviousProgress(in: owner)
        await sender.reviewPreviousProgress(in: owner)
        guard case .choices(_, let rejected) = sender.previousProgressState(in: owner) else { return XCTFail("Missing renewed review") }
        XCTAssertTrue(rejected.isEmpty)
        sender.cancelPreviousProgress(in: owner)

        try saved.write(to: target, options: .atomic)
        await sender.reviewPreviousProgress(in: owner)
        guard case .choices(let restoredReview, let visible) = sender.previousProgressState(in: owner) else { return XCTFail("Missing restored review") }
        let rebound = await sender.openPreviousProgress(try XCTUnwrap(visible.first), from: restoredReview, in: owner)
        XCTAssertTrue(rebound)
        XCTAssertEqual(source.epoch, copyEpoch)
    }

    @MainActor func testPreviousProgressRejectsForeignAccountMissingOrCorruptFilesAndClosedReview() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        await f.optIn(source, sender)
        source.review(try XCTUnwrap(source.plan?.words.first))
        await sender.sync()
        let oldScope = source.scope
        await sender.setEnabled(false, from: sender.syncPreferenceControl)?.value
        try source.activate("guest")
        let owner = UUID()
        let directory = source.syncRelaunchDirectory
        let original = directory.appendingPathComponent(StudyStore.digest(oldScope) + ".json")
        let verifiedOriginal = try Data(contentsOf: original)
        let cloudCounts = await f.transport.lifecycleCounts()

        await f.transport.setICloud(.available(accountID: "different-account"))
        await sender.reviewPreviousProgress(in: owner)
        XCTAssertEqual(sender.previousProgressState(in: owner), .cannotVerify)
        sender.cancelPreviousProgress(in: owner)
        await sender.refresh()
        await sender.reviewPreviousProgress(in: owner)
        guard case .choices(_, let foreignRows) = sender.previousProgressState(in: owner) else {
            return XCTFail("A different verified account should see an empty list")
        }
        XCTAssertTrue(foreignRows.isEmpty)
        sender.cancelPreviousProgress(in: owner)

        await f.transport.setICloud(.available(accountID: "test-icloud"))
        await sender.refresh()
        await sender.reviewPreviousProgress(in: owner)
        guard case .choices(let cancelled, let choices) = sender.previousProgressState(in: owner) else {
            return XCTFail("Matching verified account should see local progress")
        }
        let choice = try XCTUnwrap(choices.first)
        sender.settingsReviewDidClose(owner)
        let closed = await sender.openPreviousProgress(choice, from: cancelled, in: owner)
        XCTAssertFalse(closed)
        await sender.reviewPreviousProgress(in: owner)
        guard case .choices(let review, let rows) = sender.previousProgressState(in: owner) else {
            return XCTFail("Expected another review with the same on-disk files")
        }
        let selected = try XCTUnwrap(rows.first)
        try FileManager.default.removeItem(at: original)
        let openedMissing = await sender.openPreviousProgress(selected, from: review, in: owner)
        XCTAssertFalse(openedMissing)
        XCTAssertEqual(sender.previousProgressState(in: owner), .changed)
        XCTAssertEqual(source.scope, "guest")
        sender.cancelPreviousProgress(in: owner)
        try Data("not a study profile".utf8).write(to: original)
        await sender.reviewPreviousProgress(in: owner)
        guard case .choices(_, let corruptRows) = sender.previousProgressState(in: owner) else {
            return XCTFail("An invalid file should not appear as a selectable copy")
        }
        XCTAssertTrue(corruptRows.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("EarlierStudyCopies").path))
        try verifiedOriginal.write(to: original, options: .atomic)
        let after = await f.transport.lifecycleCounts()
        XCTAssertEqual(after, cloudCounts)
    }

    @MainActor func testReviewedRemovalCancelOrStaleWindowCannotSendAndFinalConfirmSendsOnce() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        await f.optIn(source, sender)
        let owner = UUID(), otherWindow = UUID()
        let original = await f.transport.learnerSnapshot
        await sender.reviewLearnerRecord(forRemoval: true, settingsReviewOwner: owner)?.value
        let reviewed = try XCTUnwrap(sender.learnerAction)
        let counts = await f.transport.lifecycleCounts()
        var prompt = AccountController.DestructiveConfirmation()
        XCTAssertFalse(prompt.begin(.remove(reviewed), owner: otherWindow, in: sender))
        XCTAssertTrue(prompt.begin(.remove(reviewed), owner: owner, in: sender))
        let cancelled = try XCTUnwrap(prompt.request)
        prompt.cancel()
        XCTAssertNil(prompt.confirm(cancelled, owner: owner, in: sender))
        let afterCancel = await f.transport.learnerSnapshot
        let countsAfterCancel = await f.transport.lifecycleCounts()
        XCTAssertEqual(afterCancel, original)
        XCTAssertEqual(countsAfterCancel, counts)
        XCTAssertTrue(sender.enabled)

        XCTAssertTrue(prompt.begin(.remove(reviewed), owner: owner, in: sender))
        let stale = try XCTUnwrap(prompt.request)
        sender.settingsReviewDidClose(owner)
        XCTAssertNil(prompt.confirm(stale, owner: owner, in: sender))
        XCTAssertTrue(sender.enabled)
        await sender.reviewLearnerRecord(forRemoval: true, settingsReviewOwner: otherWindow)?.value
        XCTAssertTrue(prompt.begin(.remove(try XCTUnwrap(sender.learnerAction)), owner: otherWindow, in: sender))
        let confirmed = try XCTUnwrap(prompt.request)
        XCTAssertNil(prompt.confirm(confirmed, owner: owner, in: sender))
        let task = try XCTUnwrap(prompt.confirm(confirmed, owner: otherWindow, in: sender))
        XCTAssertNil(prompt.confirm(confirmed, owner: otherWindow, in: sender))
        await task.value
        XCTAssertFalse(sender.enabled)
        let afterRemove = await f.transport.learnerSnapshot
        guard case .blank = LearnerRecordLifecycle.classify(try XCTUnwrap(afterRemove)) else {
            return XCTFail("Confirmed removal should leave a blank version")
        }
    }

    @MainActor func testReviewedSyncedResetCancelAndStaleProfileCannotSend() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        await f.optIn(source, sender)
        let word = try XCTUnwrap(source.plan?.words.first)
        source.review(word)
        source.save(word)
        await sender.sync()
        let original = await f.transport.record
        let count = await f.transport.saveAttempts
        let owner = UUID()
        await sender.reviewSharedReset(settingsReviewOwner: owner)?.value
        let reset = try XCTUnwrap(sender.progressResetControl)
        var prompt = AccountController.DestructiveConfirmation()
        XCTAssertTrue(prompt.begin(.reset(reset), owner: owner, in: sender))
        let cancelled = try XCTUnwrap(prompt.request)
        prompt.cancel()
        XCTAssertNil(prompt.confirm(cancelled, owner: owner, in: sender))
        XCTAssertTrue(source.isReviewed(word))
        let countAfterCancel = await f.transport.saveAttempts
        XCTAssertEqual(countAfterCancel, count)

        XCTAssertTrue(prompt.begin(.reset(reset), owner: owner, in: sender))
        let confirmed = try XCTUnwrap(prompt.request)
        let task = try XCTUnwrap(prompt.confirm(confirmed, owner: owner, in: sender))
        XCTAssertNil(prompt.confirm(confirmed, owner: owner, in: sender))
        await task.value
        let resetRecord = await f.transport.record
        XCTAssertNotEqual(resetRecord, original)
        let countAfterReset = await f.transport.saveAttempts
        XCTAssertEqual(countAfterReset, count + 1)
        XCTAssertTrue(source.isSaved(word))
        XCTAssertFalse(source.isReviewed(word))
        await sender.reviewSharedReset(settingsReviewOwner: owner)?.value
        XCTAssertTrue(prompt.begin(.reset(try XCTUnwrap(sender.progressResetControl)), owner: owner, in: sender))
        let stale = try XCTUnwrap(prompt.request)
        _ = try source.activate("other-offline-profile")
        XCTAssertNil(prompt.confirm(stale, owner: owner, in: sender))
        let afterStale = await f.transport.saveAttempts
        XCTAssertEqual(afterStale, countAfterReset)
    }

    @MainActor func testLifecycleLostRepliesResolveOnlyByReceiptAfterReopenAndNeverRestoreConsent() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let device = "atelier-lifecycle-recovery-\(UUID().uuidString)"
        var (source, sender) = try f.install(named: device)
        await sender.attach(source)
        await sender.setEnabled(true, from: sender.syncPreferenceControl)?.value
        await sender.confirmLearnerAction(try XCTUnwrap(sender.learnerAction))?.value
        await f.transport.loseNextLifecycleReply()
        await sender.confirmLearnerAction(try XCTUnwrap(sender.learnerAction))?.value
        XCTAssertFalse(sender.enabled)
        let beforeOpen = await f.transport.lifecycleCounts()
        (source, sender) = try f.install(named: device)
        await sender.attach(source)
        let afterOpen = await f.transport.lifecycleCounts()
        XCTAssertEqual(afterOpen, beforeOpen)
        await sender.setEnabled(true, from: sender.syncPreferenceControl)?.value
        let recovery = try XCTUnwrap(sender.learnerAction)
        XCTAssertEqual(recovery.action, .recover)
        await sender.confirmLearnerAction(recovery)?.value
        XCTAssertFalse(sender.enabled)
        XCTAssertEqual(sender.learnerAction?.action, .join)
        await confirmExistingJoin(sender)
        XCTAssertTrue(sender.enabled)
        let afterJoin = await f.transport.lifecycleCounts()
        XCTAssertEqual(Array(afterJoin[1...2]), [1, 1], "Recovery and joining must not replay setup.")

        let owner = UUID()
        await sender.reviewLearnerRecord(forRemoval: true, settingsReviewOwner: owner)?.value
        await f.transport.loseNextLifecycleReply()
        await f.transport.pauseNextLifecycleReply()
        let removal = try XCTUnwrap(sender.confirmLearnerAction(try XCTUnwrap(sender.learnerAction)))
        await f.transport.waitForLifecycleReply()
        sender.settingsReviewDidClose(owner)
        guard case .verifying = sender.syncSettingsPresentation else {
            await f.transport.resumeLifecycleReply()
            await removal.value
            return XCTFail("Closing Settings cannot cancel a confirmed removal.")
        }
        await f.transport.resumeLifecycleReply()
        await removal.value
        let unresolved = try XCTUnwrap(sender.learnerAction)
        XCTAssertEqual(unresolved.action, .recover)
        let journal = try XCTUnwrap(source.loadLifecycleJournal(accountScope: f.scope.id))
        sender.settingsReviewDidClose(owner)
        XCTAssertEqual(sender.learnerAction, unresolved)
        XCTAssertEqual(try source.loadLifecycleJournal(accountScope: f.scope.id), journal)
        XCTAssertFalse(sender.enabled)
        XCTAssertFalse(source.syncMessage.contains("was removed"))
        let beforeSecondOpen = await f.transport.lifecycleCounts()
        (source, sender) = try f.install(named: device)
        await sender.attach(source)
        let afterSecondOpen = await f.transport.lifecycleCounts()
        XCTAssertEqual(afterSecondOpen, beforeSecondOpen)
        await sender.reviewLearnerRecord(forRemoval: true)?.value
        let checkRemoval = try XCTUnwrap(sender.learnerAction)
        XCTAssertEqual(checkRemoval.action, .recover)
        await sender.confirmLearnerAction(checkRemoval)?.value
        XCTAssertTrue(source.syncMessage.contains("was removed"))
        XCTAssertFalse(sender.enabled)
        let afterRecovery = await f.transport.lifecycleCounts()
        XCTAssertEqual(Array(afterRecovery[1...2]), [1, 2], "Removal recovery only reads the matching version.")
    }

    @MainActor func testLifecycleDiscoveryReadsExistingRecordWithoutMergingAndRecoveryReportsReactivation() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        source.set("pref/theme", "dark")
        await sender.sync()
        await receiver.attach(peer)
        let guest = peer.replica.entries
        let before = await f.transport.lifecycleCounts()
        await receiver.setEnabled(true, from: receiver.syncPreferenceControl)?.value
        let join = try XCTUnwrap(receiver.learnerAction)
        XCTAssertEqual(join.action, .join)
        XCTAssertFalse(receiver.enabled)
        receiver.cancelLearnerOffer(join)
        await receiver.reviewLearnerRecord(forRemoval: true)?.value
        let removal = try XCTUnwrap(receiver.learnerAction)
        XCTAssertEqual(removal.action, .remove)
        let readOnly = await f.transport.lifecycleCounts()
        XCTAssertEqual(readOnly[0], before[0] + 2)
        XCTAssertEqual(Array(readOnly.dropFirst()), Array(before.dropFirst()))
        XCTAssertEqual(peer.replica.entries, guest)
        XCTAssertEqual(peer.scope, "guest")

        await f.transport.loseNextLifecycleReply()
        await receiver.confirmLearnerAction(removal)?.value
        XCTAssertEqual(receiver.learnerAction?.action, .recover)
        await sender.refresh()
        XCTAssertFalse(sender.enabled)
        await sender.setEnabled(true, from: sender.syncPreferenceControl)?.value
        let activate = try XCTUnwrap(sender.learnerAction)
        XCTAssertEqual(activate.action, .activate)
        await sender.confirmLearnerAction(activate)?.value
        source.set("pref/theme", "light")
        await sender.sync()
        let current = await f.transport.record

        await receiver.confirmLearnerAction(try XCTUnwrap(receiver.learnerAction))?.value
        XCTAssertTrue(peer.syncMessage.contains("was removed earlier"))
        XCTAssertTrue(peer.syncMessage.contains("now uses the record"))
        XCTAssertFalse(receiver.enabled)
        let after = await f.transport.record
        XCTAssertEqual(after, current)
    }

    @MainActor func testLifecycleLateActivationCannotAdoptAfterWithdrawal() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let (source, sender) = try f.install()
        await sender.attach(source)
        await sender.setEnabled(true, from: sender.syncPreferenceControl)?.value
        await sender.confirmLearnerAction(try XCTUnwrap(sender.learnerAction))?.value
        let activation = try XCTUnwrap(sender.learnerAction)
        await f.transport.pauseNextLifecycleReply()
        let pending = try XCTUnwrap(sender.confirmLearnerAction(activation))
        await f.transport.waitForLifecycleReply()
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        XCTAssertFalse(sender.enabled)
        XCTAssertEqual(source.scope, "guest")
        let counts = await f.transport.lifecycleCounts()
        XCTAssertEqual(Array(counts[1...]), [1, 1, 0, 0], "An already submitted activation may finish but must not start sync.")

        await sender.setEnabled(true, from: sender.syncPreferenceControl)?.value
        let unresolved = try XCTUnwrap(sender.learnerAction)
        XCTAssertEqual(unresolved.action, .dismissUnconfirmed)
        await sender.confirmLearnerAction(unresolved)?.value
        await discoverAndJoin(sender)
        XCTAssertTrue(sender.enabled, "A separately confirmed join can adopt the exact active pair.")
        let joined = source.scope
        await f.transport.resumeLifecycleReply()
        await pending.value
        XCTAssertTrue(sender.enabled)
        XCTAssertEqual(source.scope, joined)
        source.set("pref/theme", "light")
        await sender.sync()
        let remote = await f.transport.record
        XCTAssertEqual(try CourseRecordPayload.decode(XCTUnwrap(remote).payload).get("pref/theme", as: String.self), "light")
    }

    @MainActor func testAcademicCourseHistoryAndLaterPreferenceReachFreshPeer() async throws {
        let fixture = AppleCourseFixture()
        defer { fixture.cleanup() }
        _ = try await fixture.seed()
        let (source, sender) = try fixture.install()
        await fixture.optIn(source, sender)
        let curriculum = try XCTUnwrap(source.curriculum)
        let catalog = try XCTUnwrap(source.bundledCourses)
        let apple = try CloudProjection.AppleCatalog(curriculum: curriculum, bundled: catalog)
        let routes = [
            "original/a1", "official:atelier-a1-extended/a1", "official:atelier-a2-b1-extended/a2",
            "official:atelier-a2-b1-extended/b1", "official:atelier-a2-b1-extended/a2-to-b1",
            "official:atelier-a2-b1-extended/travel",
        ]
        var days: [(DayPlan, [Word], [VerbPrompt])] = []
        var rawJSON = Data()
        for day in 1...(30 * routes.count) {
            let route = routes[(day - 1) / 30]
            if day > 1 {
                let path = try XCTUnwrap(source.availablePaths.first { $0.id == route })
                // Revisit eligible lessons once a path is exhausted, using the ordinary next-day action.
                let next = path.lessons[(day - 1) % 30 % path.lessons.count]
                source.start(path: path, at: next, today: false)
                fixture.date = fixture.date.addingTimeInterval(86_400)
                try source.ensureDay()
            }
            let plan = try XCTUnwrap(source.plan)
            XCTAssertEqual(plan.pathID, route)
            XCTAssertEqual(plan.date, StudyPlanner.dateKey(fixture.date))
            let words = Array(plan.words.prefix(6))
            let forms = Array(plan.prompts.prefix(4))
            XCTAssertFalse(words.isEmpty)
            XCTAssertFalse(forms.isEmpty)
            for word in words { source.review(word) }
            for form in forms {
                let verb = try XCTUnwrap(curriculum.verbs.first { $0.id == form.verbID })
                source.answer(form, given: verb.spoken(form.person), verb: verb)
            }
            source.toggleRead(.text)
            XCTAssertNil(source.error)
            days.append((plan, words, forms))

            if day.isMultiple(of: 30) {
                let projected = try CloudProjection.export(source.replica, curriculum: curriculum, apple: apple)
                rawJSON = try JSONEncoder().encode(projected)
                print("COURSE_CAPACITY day=\(day) rawJSONBytes=\(rawJSON.count)")
            }
        }
        guard rawJSON.count > CloudProjection.appleCourseLimit else {
            return XCTFail("The bounded real workload did not exceed the raw cap: \(rawJSON.count) bytes after \(days.count) days")
        }
        XCTAssertEqual(Set(days.map { $0.0.pathID }), Set(routes))
        await sender.sync()
        XCTAssertNil(source.error)
        let historyRecord = await fixture.transport.record
        let published = try XCTUnwrap(historyRecord)
        XCTAssertLessThanOrEqual(published.payload.count, CloudProjection.appleCourseLimit)
        let history = try CourseRecordPayload.decode(published.payload)
        let rawReplica = try JSONDecoder().decode(Replica.self, from: rawJSON)
        XCTAssertEqual(history.entries, rawReplica.entries, "Framing must preserve the exact learner entries")
        let (peer, receiver) = try fixture.install()
        let writesBeforeJoin = await fixture.transport.saveAttempts
        await fixture.optIn(peer, receiver)
        let writesAfterJoin = await fixture.transport.saveAttempts
        XCTAssertEqual(writesAfterJoin, writesBeforeJoin)
        XCTAssertEqual(peer.theme, "system")
        struct AcceptedBase: Codable {
            let payload: Data
            let revision: CloudRevision
            let schemaVersion: Int
        }
        let firstBase = try JSONDecoder().decode(AcceptedBase.self, from: XCTUnwrap(peer.loadSyncBase()))
        XCTAssertEqual(firstBase.payload, published.payload)
        XCTAssertEqual(firstBase.revision, published.revision)
        let receivedPlans = Dictionary(uniqueKeysWithValues: peer.dayPlans.map { ($0.id, $0) })
        for (plan, words, forms) in days {
            let received = try XCTUnwrap(receivedPlans[plan.id])
            XCTAssertEqual(received.date, plan.date)
            XCTAssertEqual(received.pathID, plan.pathID)
            XCTAssertEqual(received.lesson.id, plan.lesson.id)
            let assignment = StudyAssignment(generation: peer.generation, planID: plan.id, studyPrefix: peer.prefix)
            for word in words {
                XCTAssertEqual(try peer.replica.get(assignment.workKey(.vocab, item: word.id), as: Bool.self), true)
            }
            for form in forms {
                let answer = try peer.replica.get(assignment.workKey(.verbs, item: form.id), as: DrillAnswer.self)
                XCTAssertEqual(answer?.correct, true)
                XCTAssertEqual(answer?.given, "")
            }
            XCTAssertEqual(try peer.replica.get(assignment.workKey(.text), as: Bool.self), true)
        }
        source.set("pref/theme", "dark")
        await sender.sync()
        XCTAssertNil(source.error)
        let current = await fixture.transport.record
        let latest = try XCTUnwrap(current)
        let priorRevision = await fixture.transport.lastSubmittedRevision
        XCTAssertEqual(priorRevision, published.revision)
        XCTAssertNotEqual(latest.revision, published.revision)
        let updated = try CourseRecordPayload.decode(latest.payload)
        XCTAssertEqual(updated.entries.filter { $0.key != "pref/theme" }, history.entries)
        await receiver.refresh()
        XCTAssertNil(peer.error)
        XCTAssertEqual(peer.theme, "dark")
        XCTAssertTrue(Set(days.map { $0.0.id }).isSubset(of: Set(peer.dayPlans.map(\.id))))
        let acceptedBytes = try XCTUnwrap(peer.loadSyncBase())
        let accepted = try JSONDecoder().decode(AcceptedBase.self, from: acceptedBytes)
        XCTAssertEqual(accepted.payload, latest.payload)
        XCTAssertEqual(accepted.revision, latest.revision)

        var trailing = published.payload
        trailing.append(0)
        var badVersion = published.payload
        badVersion[4] = 2
        var wrongSize = published.payload
        wrongSize[8] ^= 1
        var exceedsDecodedCap = published.payload
        exceedsDecodedCap.replaceSubrange(5..<9, with: [0, 0x80, 0, 1])
        for malformed in [trailing, badVersion, wrongSize, Data(published.payload.dropLast())] {
            XCTAssertThrowsError(try CourseRecordPayload.decode(malformed)) {
                XCTAssertEqual($0 as? CloudFailure, .malformedRecord)
            }
        }
        XCTAssertThrowsError(try CourseRecordPayload.decode(exceedsDecodedCap)) {
            XCTAssertEqual($0 as? CloudFailure, .payloadTooLarge)
        }
        let peerBeforeFailure = peer.replica.entries
        let readsBeforeFailure = await fixture.transport.loadAttempts
        let writesBeforeFailure = await fixture.transport.saveAttempts
        await fixture.transport.setRecord(.init(payload: rawJSON, schemaVersion: latest.schemaVersion, revision: latest.revision))
        await fixture.transport.pauseAccountCheck()
        let oversized = Task { await receiver.sync() }
        await fixture.transport.waitForPausedAccountCheck()
        await receiver.sync() // Queue a request while the oversized record is being fetched.
        await fixture.transport.resumeAccountCheck()
        await oversized.value
        let readsAfterFailure = await fixture.transport.loadAttempts
        let afterOverflow = await fixture.transport.saveAttempts
        XCTAssertEqual(readsAfterFailure, readsBeforeFailure + 1, "A queued retry must not hide an oversized record")
        XCTAssertEqual(afterOverflow, writesBeforeFailure)
        XCTAssertEqual(peer.error, CloudFailure.payloadTooLarge.localizedDescription)
        XCTAssertTrue(peer.syncMessage.hasPrefix("Not synced"))
        XCTAssertEqual(peer.replica.entries, peerBeforeFailure)
        XCTAssertEqual(try peer.loadSyncBase(), acceptedBytes)
        await fixture.transport.setRecord(latest)

        var wrongProjection = try CourseRecordPayload.decode(latest.payload)
        try wrongProjection.set("pref/path", "original/a1", device: peer.device) // Legacy-only wire key.
        let malformedBase = try CourseRecordPayload.encode(wrongProjection)
        let beforeCorruptBase = [await fixture.transport.loadAttempts, await fixture.transport.saveAttempts]
        for (invalid, expected) in [(trailing, CloudFailure.malformedRecord.localizedDescription),
                                    (malformedBase, ContentError.invalid.localizedDescription)] {
            let base = try JSONEncoder().encode(AcceptedBase(payload: invalid, revision: latest.revision,
                                                              schemaVersion: latest.schemaVersion))
            try peer.saveSyncBase(base)
            await receiver.sync()
            XCTAssertEqual(peer.error, expected)
            XCTAssertEqual(peer.replica.entries, peerBeforeFailure)
            XCTAssertEqual(try peer.loadSyncBase(), base)
            let operations = [await fixture.transport.loadAttempts, await fixture.transport.saveAttempts]
            XCTAssertEqual(operations, beforeCorruptBase, "An invalid acknowledged base must stop before learner I/O")
        }
        print("COURSE_CAPACITY retainedDays=\(days.count) rawJSONBytes=\(rawJSON.count) wireBytes=\(published.payload.count)")
    }

    @MainActor func testCourseSyncDoesNotAcknowledgeAReplyAfterLocalProgressReset() async throws {
        let fixture = AppleCourseFixture()
        defer { fixture.cleanup() }
        _ = try await fixture.seed()
        let (source, sender) = try fixture.install()
        await fixture.optIn(source, sender)
        let base = try XCTUnwrap(source.loadSyncBase())
        source.set("pref/theme", "dark")
        await fixture.transport.pauseNextSave()
        let syncing = Task { await sender.sync() }
        let submitted = await fixture.transport.waitForPausedSave()
        source.resetProgress(expectedGeneration: source.generation)
        let newEpoch = source.epoch
        XCTAssertNotEqual(newEpoch, "initial")
        await fixture.transport.resumeSave()
        await syncing.value
        let retained = await fixture.transport.record
        let attempts = await fixture.transport.saveAttempts
        XCTAssertEqual(retained, submitted, "An already submitted write can still complete")
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(try source.loadSyncBase(), base)
        XCTAssertEqual(source.epoch, newEpoch)
        XCTAssertTrue(source.syncMessage.hasPrefix("Not synced"))
    }

    func testCoursePayloadRejectsUncompressibleWireSizeAndOversizedDecodedJSON() throws {
        let stamp = Stamp(millis: 0, counter: 0, device: "codec-test")
        var state: UInt64 = 0x8e7947ebd8a20361
        let incompressible = Data((0..<(CloudProjection.appleCourseLimit + 32 * 1_024)).map { _ in
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return UInt8(truncatingIfNeeded: state)
        })
        // Base64 alone takes 8 MiB for the second input, before the JSON wrapper.
        for value in [incompressible, Data(count: 6 * 1_024 * 1_024)] {
            let replica = Replica(entries: ["size-test": Entry(key: "size-test", stamp: stamp, value: value)])
            XCTAssertThrowsError(try CourseRecordPayload.encode(replica)) {
                XCTAssertEqual($0 as? CloudFailure, .payloadTooLarge)
            }
        }
    }

    @MainActor func testAppleCourseTodayResumesVerbsOnAnUntouchedPeer() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let seed = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        let offered = try XCTUnwrap(source.plan)
        let sourceAssignment = try XCTUnwrap(source.assignment)
        let untouched = try XCTUnwrap(peer.plan)
        let first = try XCTUnwrap(offered.prompts.first)
        let second = try XCTUnwrap(offered.prompts.dropFirst().first)
        let verb = try XCTUnwrap(source.curriculum?.verbs.first { $0.id == first.verbID })
        XCTAssertNotEqual(offered.id, untouched.id)
        XCTAssertFalse(peer.hasWork)
        XCTAssertFalse(source.completed(.vocab))
        source.touch(.verbs, in: sourceAssignment)
        await sender.sync()
        let afterNavigation = await f.transport.record
        XCTAssertEqual(afterNavigation, seed, "A hint alone cannot publish the plan")
        source.answer(first, given: "private answer fixture", verb: verb, in: sourceAssignment)
        XCTAssertEqual(source.resume, .verbs)
        XCTAssertEqual(source.nextVerbIndex(in: offered), 1)
        source.draftVerbAnswer("private draft fixture", for: second, in: sourceAssignment)
        XCTAssertEqual(source.useReading(try XCTUnwrap(source.proposeReading(in: sourceAssignment))), .used)
        source.toggleRead(.reading, in: sourceAssignment)
        source.toggleRead(.reading, in: sourceAssignment)
        source.touch(.reading, in: sourceAssignment)
        XCTAssertEqual(source.resume, .reading)

        await sender.sync()
        let saved = await f.transport.record
        let wire = try JSONDecoder().decode(Replica.self, from: XCTUnwrap(saved).payload)
        let hint = CloudProjection.AppleTodayActivity.key(study: source.prefix, planID: offered.id)
        XCTAssertEqual(wire.entries[hint]?.value, Data(#""verbs""#.utf8))
        XCTAssertFalse(wire.entries.keys.contains { key in
            ["/reading", "/reader/", "/last/", "/touched/", "/draft/", "apple-local-choice"].contains { key.contains($0) }
        })
        for marker in ["private answer fixture", "private draft fixture", try XCTUnwrap(source.reading).plain] {
            XCTAssertFalse(wire.entries.values.compactMap(\.value).contains { $0.range(of: Data(marker.utf8)) != nil })
        }
        let course = try XCTUnwrap(source.curriculum)
        let catalog = try CloudProjection.AppleCatalog(curriculum: course, bundled: XCTUnwrap(source.bundledCourses))
        func receive(_ replica: Replica) throws -> Replica {
            try CloudProjection.receive(replica, curriculum: course, local: peer.replica,
                                        schemaVersion: CloudProjection.appleCourseSchema, apple: catalog)
        }
        for invalid in ["reading", "verbs:2"] {
            var altered = wire
            try altered.set(hint, invalid, device: source.device)
            XCTAssertThrowsError(try receive(altered))
        }
        var orphan = wire
        try orphan.set(CloudProjection.AppleTodayActivity.key(study: source.prefix, planID: UUID().uuidString),
                       CloudProjection.AppleTodayActivity.verbs, device: source.device)
        XCTAssertThrowsError(try receive(orphan))
        var noWork = wire
        noWork.entries.removeValue(forKey: sourceAssignment.workKey(.verbs, item: first.id))
        noWork.entries = noWork.entries.filter { !$0.key.hasPrefix("\(sourceAssignment.studyPrefix)/apple-activity/\(offered.id)/") }
        XCTAssertThrowsError(try receive(noWork), "A valid hint without shareable work cannot get through ingress either")

        await receiver.sync()
        let adopted = try XCTUnwrap(peer.plan)
        XCTAssertNil(peer.error)
        XCTAssertEqual(adopted.id, offered.id)
        XCTAssertFalse(peer.completed(.vocab))
        XCTAssertNotNil(peer.verbAnswer(first))
        XCTAssertNil(peer.verbAnswer(second))
        XCTAssertEqual(peer.resume, .verbs)
        XCTAssertEqual(peer.nextVerbIndex(in: adopted), 1)
        XCTAssertNil(peer.replica.entries["\(peer.prefix)/last/\(adopted.id)"], "The peer did not locally open Verbs")
        XCTAssertFalse(peer.completed(.reading))

        peer.touch(.text)
        XCTAssertEqual(peer.resume, .text)
        await receiver.sync()
        await sender.sync()
        source.touch(.vocab, in: sourceAssignment)
        await sender.sync()
        await receiver.sync()
        XCTAssertNil(peer.error)
        XCTAssertEqual(try peer.replica.get(hint, as: CloudProjection.AppleTodayActivity.self), .vocab)
        XCTAssertEqual(peer.resume, .text, "A received hint must not take over a locally opened activity")
    }

    @MainActor func testAppleCourseTodayProtectsStartedAndAmbiguousSameTitlePlans() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let today = f.date
        f.date = today.addingTimeInterval(-86_400)
        let (observer, thirdController) = try f.install()
        await f.optIn(observer, thirdController)
        let lastPath = try XCTUnwrap(observer.availablePaths.first { $0.id == "original/a1" })
        observer.start(path: lastPath, at: try XCTUnwrap(lastPath.lessons.last), today: true)
        XCTAssertEqual(observer.plan?.lesson.id, lastPath.lessons.last)
        f.date = today
        try observer.ensureDay()
        XCTAssertNil(observer.plan, "An exhausted path has no local Today selection")

        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        let retained = try XCTUnwrap(peer.plan)
        let localAssignment = try XCTUnwrap(peer.assignment)
        peer.touch(.reading, in: localAssignment)
        XCTAssertFalse(peer.hasWork, "Opening the activity is local, even before checking any work")

        let initial = try XCTUnwrap(source.plan)
        let path = try XCTUnwrap(source.availablePaths.first { $0.id == initial.pathID })
        source.set(DailyGoal.vocabulary.rawValue, 999)
        source.set(DailyGoal.conjugation.rawValue, 999)
        source.start(path: path, at: initial.lesson.id, today: true)
        let offered = try XCTUnwrap(source.plan)
        XCTAssertEqual(offered.lesson.title, retained.lesson.title)
        XCTAssertLessThan(offered.words.count, offered.vocabGoal)
        XCTAssertLessThan(offered.prompts.count, offered.verbGoal)
        let word = try XCTUnwrap(offered.words.first)
        let first = try XCTUnwrap(offered.prompts.first)
        let verb = try XCTUnwrap(source.curriculum?.verbs.first { $0.id == first.verbID })
        source.review(word)
        source.answer(first, given: "fixture", verb: verb)
        source.toggleRead(.text)
        source.touch(.verbs)
        await sender.sync()
        await receiver.sync()
        XCTAssertNil(peer.error)
        XCTAssertEqual(peer.plan?.id, retained.id)
        XCTAssertEqual(peer.resume, .reading)

        peer.toggleRead(.text)
        peer.toggleRead(.text)
        await receiver.sync()
        await thirdController.sync()
        XCTAssertNil(observer.error)
        XCTAssertNil(observer.plan, "Two verified offers are choices even without a local selection")
        try observer.ensureDay()
        XCTAssertNil(observer.plan, "A later view refresh must not pick an arbitrary offer either")
        let choices = observer.todayAlternatives
        let marked = try XCTUnwrap(choices.first { $0.id == offered.id })
        let undone = try XCTUnwrap(choices.first { $0.id == retained.id })
        XCTAssertEqual(marked.lesson.title, undone.lesson.title)
        observer.set("pref/language", "en")
        XCTAssertEqual(observer.todayChoiceProgress(marked),
                       "Words reviewed: 1 of \(offered.words.count) · Forms checked: 1 of \(offered.prompts.count) · Lesson text marked read")
        XCTAssertEqual(observer.todayChoiceProgress(undone),
                       "Words reviewed: 0 of \(retained.words.count) · Forms checked: 0 of \(retained.prompts.count) · Lesson text mark undone")
        observer.set("pref/language", "zh")
        XCTAssertTrue(observer.todayChoiceProgress(marked).hasSuffix("课程文本已标为已读"))
        XCTAssertTrue(observer.todayChoiceProgress(undone).hasSuffix("已撤销课程文本的已读标记"))

        let stale = observer.todayChoice(for: marked)
        let activeScope = observer.scope
        try observer.activate("guest")
        observer.selectTodayPlan(stale)
        XCTAssertEqual(observer.scope, "guest")
        XCTAssertFalse(observer.todayAlternatives.contains { $0.id == stale.planID })
        try observer.activate(activeScope)
        XCTAssertTrue(observer.todayAlternatives.contains { $0.id == stale.planID })
        XCTAssertNil(observer.plan)
        let beforeSelection = observer.assignment
        observer.selectTodayPlan(stale)
        XCTAssertEqual(observer.assignment, beforeSelection)
        observer.touch(.text, in: stale)
        XCTAssertNil(observer.replica.entries["\(observer.prefix)/last/\(stale.planID)"])
        observer.selectTodayPlan(observer.todayChoice(for: marked))
        XCTAssertEqual(observer.plan?.id, marked.id)
        XCTAssertEqual(observer.resume, .verbs)
        XCTAssertEqual(observer.nextVerbIndex(in: marked), 1)
        observer.selectTodayPlan(observer.todayChoice(for: undone))
        XCTAssertEqual(observer.plan?.id, undone.id)
        XCTAssertFalse(observer.completed(.text))
        XCTAssertFalse(observer.isReviewed(word))
        XCTAssertNil(observer.verbAnswer(first))
    }

    @MainActor func testAppleCourseTodayKeepsAnOpenedPlanWhenItsPeerReplacesIt() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(peer, receiver)
        let initial = try XCTUnwrap(source.plan)
        let path = try XCTUnwrap(source.availablePaths.first { $0.id == initial.pathID })
        source.set(DailyGoal.vocabulary.rawValue, 1)
        source.start(path: path, at: initial.lesson.id, today: true)
        let original = try XCTUnwrap(source.plan)
        XCTAssertFalse(original.remainingWords.isEmpty)
        source.learnMoreToday(in: try XCTUnwrap(source.assignment))
        await sender.sync()
        await receiver.sync()
        XCTAssertEqual(peer.plan?.id, original.id)
        peer.touch(.reading)
        XCTAssertEqual(peer.resume, .reading)
        XCTAssertFalse(peer.hasWork)

        XCTAssertNotNil(try source.saveGoals(vocabulary: 2, conjugation: nil))
        let replacement = try XCTUnwrap(source.plan)
        XCTAssertNotEqual(replacement.id, original.id)
        await sender.sync()
        await receiver.sync()
        XCTAssertNil(peer.error)
        XCTAssertEqual(peer.plan?.id, original.id)
        XCTAssertEqual(peer.resume, .reading)
        try peer.activate(peer.scope)
        XCTAssertEqual(peer.plan?.id, original.id)
        let choices = Set(peer.todayAlternatives.map(\.id))
        XCTAssertTrue(choices.contains(original.id))
        XCTAssertTrue(choices.contains(replacement.id))
        peer.selectTodayPlan(peer.todayChoice(for: replacement))
        XCTAssertEqual(peer.plan?.id, replacement.id)
        peer.selectTodayPlan(peer.todayChoice(for: original))
        XCTAssertEqual(peer.plan?.id, original.id)
        XCTAssertEqual(peer.resume, .reading)
    }

    @MainActor func testAppleRejoinSyncsOnlyNewAuthorshipAfterBothHeldIntervals() async throws {
        for cold in [false, true] {
            let f = AppleCourseFixture()
            defer { f.cleanup() }
            _ = try await f.seed()
            let sourceName = "atelier-rejoin-\(UUID().uuidString)"
            var (source, sender) = try f.install(named: sourceName)
            let (reader, receiver) = try f.install()
            await sender.attach(source)
            await receiver.attach(reader)
            let initialReads = await f.transport.loadAttempts
            XCTAssertEqual(initialReads, 0)
            await discoverAndJoin(sender)
            await discoverAndJoin(receiver)
            let plan = try XCTUnwrap(source.plan)
            let scope = source.scope, epoch = source.epoch
            let initial = try XCTUnwrap(plan.words.first)
            let beforePause = try XCTUnwrap(plan.words.dropFirst().first)
            let duringPause = try XCTUnwrap(plan.words.dropFirst(2).first)
            let bookmark = try XCTUnwrap(plan.words.dropFirst(3).first)
            let prompt = try XCTUnwrap(plan.prompts.first)
            let verb = try XCTUnwrap(source.curriculum?.verbs.first { $0.id == prompt.verbID })

            source.set("pref/theme", "light")
            source.review(initial)
            await sender.sync()
            await receiver.refresh()
            XCTAssertTrue(reader.isReviewed(initial))
            XCTAssertEqual(reader.theme, "light")
            let accepted = await f.transport.record
            let preceding = try XCTUnwrap(accepted)
            let beforeWire = try JSONDecoder().decode(Replica.self, from: preceding.payload)
            let beforeKey = source.workKey(.vocab, item: beforePause.id)
            let duringKey = source.workKey(.vocab, item: duringPause.id)
            let bookmarkKey = "saved/\(bookmark.id)"
            XCTAssertNil(beforeWire.entries[beforeKey])
            XCTAssertNil(beforeWire.entries[duringKey])
            XCTAssertNil(beforeWire.entries[bookmarkKey])
            let attempts = await f.transport.saveAttempts

            source.set("pref/theme", "dark")
            source.review(beforePause)
            source.save(bookmark)
            sender.schedule()
            sender.setEnabled(false, from: sender.syncPreferenceControl)
            source.review(duringPause)
            await sender.refresh()
            await sender.sync()
            let pausedAttempts = await f.transport.saveAttempts
            XCTAssertEqual(pausedAttempts, attempts)

            if cold {
                let defaults = try XCTUnwrap(UserDefaults(suiteName: sourceName))
                defaults.removeObject(forKey: "privateSyncEnabled")
                defaults.removeObject(forKey: "privateSyncConsentScopeID")
                let beforeColdStart = await f.transport.loadAttempts
                (source, sender) = try f.install(named: sourceName)
                await sender.attach(source)
                XCTAssertFalse(sender.enabled)
                XCTAssertEqual(source.scope, "guest")
                let afterColdStart = await f.transport.loadAttempts
                XCTAssertEqual(afterColdStart, beforeColdStart)
            }
            await discoverAndJoin(sender)
            await sender.refresh()
            XCTAssertTrue(sender.enabled)
            XCTAssertNil(source.error)
            XCTAssertEqual(source.scope, scope)
            XCTAssertEqual(source.epoch, epoch)
            let rejoined = await f.transport.record
            let joinedAttempts = await f.transport.saveAttempts
            guard rejoined == preceding, joinedAttempts == attempts else {
                let wire = try JSONDecoder().decode(Replica.self, from: XCTUnwrap(rejoined).payload)
                let theme: String? = try wire.get("pref/theme")
                XCTFail("Cold start \(cold): rejoin/foreground dispatched \(joinedAttempts - attempts) writes; record theme=\(theme ?? "none") beforePause=\(wire.entries[beforeKey] != nil) duringPause=\(wire.entries[duringKey] != nil) bookmark=\(wire.entries[bookmarkKey] != nil)")
                continue
            }
            XCTAssertEqual(source.theme, "dark")
            XCTAssertTrue(source.isReviewed(beforePause))
            XCTAssertTrue(source.isReviewed(duringPause))
            XCTAssertTrue(source.isSaved(bookmark))
            XCTAssertTrue(source.syncMessage.contains("earlier work"))
            XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source), .init(studyActions: 2, preferencesAndBookmarks: 2, nextDayChoices: 0))
            await receiver.refresh()
            XCTAssertEqual(reader.theme, "light")
            XCTAssertFalse(reader.isReviewed(beforePause))
            XCTAssertFalse(reader.isReviewed(duringPause))
            XCTAssertFalse(reader.isSaved(bookmark))

            let retained = await f.transport.record
            let beforeConflict = try XCTUnwrap(retained)
            reader.set("pref/theme", "system")
            await receiver.sync()
            let peerEdit = await f.transport.record
            let competing = try XCTUnwrap(peerEdit)
            await f.transport.setRecord(beforeConflict)
            await f.transport.setConflict(competing)
            source.set("pref/rate", 1.25)
            source.answer(prompt, given: verb.spoken(prompt.person), verb: verb)
            sender.networkAvailabilityChanged(false)
            await f.transport.failNextWrite(with: .recoverable(.network, retryAfter: nil))
            await sender.sync()
            XCTAssertTrue(source.syncMessage.contains("will retry on reconnect"))
            await sender.networkAvailabilityChanged(true)?.value
            XCTAssertNil(source.error)
            let revision = await f.transport.lastSubmittedRevision
            XCTAssertEqual(revision, competing.revision)
            await receiver.refresh()
            XCTAssertEqual(reader.theme, "system")
            XCTAssertEqual(reader.rate, 1.25)
            XCTAssertEqual(reader.verbAnswer(prompt)?.correct, true)
            XCTAssertEqual(reader.verbAnswer(prompt)?.given, "")
            XCTAssertFalse(reader.isReviewed(beforePause))
            XCTAssertFalse(reader.isReviewed(duringPause))
            XCTAssertFalse(reader.isSaved(bookmark))
            XCTAssertEqual(source.theme, "dark")

            try source.activate(scope)
            await sender.refresh()
            XCTAssertEqual(source.theme, "dark")
            XCTAssertTrue(source.isReviewed(beforePause))
            XCTAssertTrue(source.isReviewed(duringPause))
            XCTAssertTrue(source.isSaved(bookmark))
            source.set("pref/theme", "light")
            await sender.sync()
            await receiver.refresh()
            XCTAssertEqual(reader.theme, "light", "Only the new stamp for the same setting may sync")
            let final = await f.transport.record
            let wire = try JSONDecoder().decode(Replica.self, from: XCTUnwrap(final).payload)
            XCTAssertEqual(wire.entries[source.workKey(.vocab, item: initial.id)], beforeWire.entries[source.workKey(.vocab, item: initial.id)])
            for key in [beforeKey, duringKey, bookmarkKey] { XCTAssertNil(wire.entries[key]) }
            XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source), .init(studyActions: 2, preferencesAndBookmarks: 1, nextDayChoices: 0))
        }
    }

    @MainActor func testAppleRejoinKeepsEarlierNextChoicesWhileAnIndependentNewDayCanSync() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (reader, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(reader, receiver)
        let pack = "official:atelier-a2-b1-extended"
        let a2 = try XCTUnwrap(source.availablePaths.first { $0.id == pack + "/a2" })
        let b1 = try XCTUnwrap(source.availablePaths.first { $0.id == pack + "/b1" })
        let travel = try XCTUnwrap(source.availablePaths.first { $0.id == pack + "/travel" })
        let tomorrow = StudyPlanner.dateKey(f.date.addingTimeInterval(86_400))
        let nextPrefix = "\(source.prefix)/apple-next/\(tomorrow)/\(source.device)/"
        source.start(path: a2, at: pack + "/a2-06", today: false)
        await sender.sync()
        let first = await f.transport.record
        let original = try JSONDecoder().decode(Replica.self, from: XCTUnwrap(first).payload)
        let shared = try XCTUnwrap(original.entries.first { $0.key.hasPrefix(nextPrefix) })
        XCTAssertEqual(try original.get(shared.key, as: CloudProjection.AppleNextDecision.self)?.destination.pathID, a2.id)

        source.start(path: b1, at: pack + "/b1-05", today: false)
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.start(path: travel, at: pack + "/a2-04", today: false)
        let kept = source.replica.entries.filter { $0.key.hasPrefix(nextPrefix) && $0.key != shared.key }
        XCTAssertEqual(kept.count, 2)
        await discoverAndJoin(sender)
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source)?.nextDayChoices, 2)
        XCTAssertEqual(source.replica.entries.filter { kept[$0.key] != nil }, kept)
        let unmodified = await f.transport.record
        XCTAssertEqual(unmodified, first)

        source.set("pref/theme", "dark")
        await sender.sync()
        await receiver.refresh()
        let afterNew = await f.transport.record
        let updated = try JSONDecoder().decode(Replica.self, from: XCTUnwrap(afterNew).payload)
        XCTAssertEqual(updated.entries[shared.key], shared.value)
        XCTAssertEqual(try reader.appleNextLessons(on: tomorrow).map(\.pathID), [a2.id])
        XCTAssertEqual(try source.appleNextLessons(on: tomorrow).map(\.pathID), [travel.id])

        f.date = f.date.addingTimeInterval(86_400)
        try source.ensureDay()
        try reader.ensureDay()
        let following = StudyPlanner.dateKey(f.date.addingTimeInterval(86_400))
        source.start(path: b1, at: pack + "/b1-06", today: false)
        await sender.sync()
        await receiver.refresh()
        let latest = await f.transport.record
        let final = try JSONDecoder().decode(Replica.self, from: XCTUnwrap(latest).payload)
        XCTAssertEqual(try reader.appleNextLessons(on: following).map(\.lessonID), [pack + "/b1-06"])
        XCTAssertEqual(final.entries[shared.key], shared.value)
        for key in kept.keys { XCTAssertNil(final.entries[key]) }
        XCTAssertEqual(try sender.earlierStudyWorkSummary(for: source)?.nextDayChoices, 2)
    }

    @MainActor func testAppleRejoinDoesNotTranslateHeldWorkWhenTheRemoteEpochChanges() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let seed = try await f.seed()
        let (source, sender) = try f.install()
        await f.optIn(source, sender)
        let word = try XCTUnwrap(source.plan?.words.first)
        source.review(word)
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        let epoch = source.epoch
        let held = source.workKey(.vocab, item: word.id)
        let prior = source.replica.entries[held]
        var reset = Replica()
        try reset.set("progress/epoch", UUID().uuidString, device: UUID().uuidString)
        let replacement = VersionedRecord(payload: try JSONEncoder().encode(reset), schemaVersion: seed.schemaVersion,
                                          revision: CloudRevision(scopeID: f.scope.id, key: "learner", systemFields: Data("reset".utf8),
                                                                  generation: seed.generation, version: seed.recordVersion,
                                                                  serverVersion: fixtureServerVersion("reset", key: "learner", scope: f.scope)))
        await f.transport.setRecord(replacement)
        let attempts = await f.transport.saveAttempts
        await discoverAndJoin(sender)
        source.set("pref/theme", "dark")
        await sender.refresh()
        XCTAssertTrue(source.error?.contains("study Reset no longer matches") == true)
        XCTAssertEqual(source.epoch, epoch)
        XCTAssertEqual(source.replica.entries[held], prior)
        XCTAssertTrue(source.isReviewed(word))
        XCTAssertEqual(source.theme, "dark")
        let resulting = await f.transport.record
        let finalAttempts = await f.transport.saveAttempts
        XCTAssertEqual(resulting, replacement)
        XCTAssertEqual(finalAttempts, attempts)
    }

    @MainActor func testAppleRejoinDoesNotNeedToShareAWithheldExpansionForIndependentWork() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (reader, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(reader, receiver)
        try source.saveGoals(vocabulary: 1, conjugation: nil)
        let frozen = try XCTUnwrap(source.plan)
        XCTAssertEqual(frozen.words.count, 1)
        let offWord = try XCTUnwrap(frozen.remainingWords.first)
        let afterWord = try XCTUnwrap(frozen.remainingWords.dropFirst().first)
        source.review(try XCTUnwrap(frozen.words.first))
        await sender.sync()
        await receiver.refresh()
        XCTAssertEqual(reader.plan?.id, frozen.id)

        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.learnMoreToday(in: try XCTUnwrap(source.assignment))
        source.review(offWord)
        await discoverAndJoin(sender)
        source.review(afterWord)
        source.toggleRead(.text)
        await sender.sync()
        await receiver.refresh()
        XCTAssertNil(source.error)
        XCTAssertTrue(source.isReviewed(offWord))
        XCTAssertTrue(source.isReviewed(afterWord))
        XCTAssertEqual(reader.plan?.words, frozen.words)
        XCTAssertTrue(reader.completed(.text))
        XCTAssertFalse(reader.isReviewed(offWord))
        XCTAssertFalse(reader.isReviewed(afterWord))
        let saved = await f.transport.record
        let wire = try JSONDecoder().decode(Replica.self, from: XCTUnwrap(saved).payload)
        XCTAssertNil(wire.entries[PlanMarker.moreWords.key(source.prefix, frozen.id)])
        XCTAssertNil(wire.entries[source.workKey(.vocab, item: afterWord.id)])
    }

    @MainActor func testAppleRejoinWithoutAConfirmedBaseWaitsForACompatibleRecord() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let seed = try await f.seed()
        let name = "atelier-missing-base-\(UUID().uuidString)"
        let (source, sender) = try f.install(named: name)
        await f.optIn(source, sender)
        let baseFile = f.root.appendingPathComponent(name).appendingPathComponent("base-\(StudyStore.digest(source.scope)).json")
        try FileManager.default.removeItem(at: baseFile)
        XCTAssertNil(try source.loadSyncBase())
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.set("pref/theme", "dark")
        await f.transport.setRecord(nil)
        await discoverAndJoin(sender)
        XCTAssertFalse(sender.enabled)
        XCTAssertEqual(sender.learnerAction?.action, .prepare)
        let uncreated = await f.transport.record
        let attempts = await f.transport.lifecycleCounts()
        XCTAssertNil(uncreated)
        XCTAssertEqual(Array(attempts[1...2]), [0, 0])
        XCTAssertEqual(attempts.last, 0)

        await f.transport.setRecord(seed)
        let openReview = try XCTUnwrap(sender.syncSetupPresentation)
        XCTAssertNil(sender.setEnabled(true, from: sender.syncPreferenceControl),
                     "A new setup cannot replace the still-open Prepare review")
        XCTAssertEqual(sender.syncSetupPresentation, openReview)
        sender.cancelSyncSetup(openReview)
        await discoverAndJoin(sender)
        XCTAssertTrue(sender.enabled)
        source.set("pref/rate", 1.25)
        await sender.refresh()
        XCTAssertNil(source.error)
        XCTAssertEqual(source.theme, "dark")
        let existing = await f.transport.record
        let accepted = try JSONDecoder().decode(Replica.self, from: XCTUnwrap(existing).payload)
        XCTAssertNil(accepted.entries["pref/theme"])
        XCTAssertEqual(try accepted.get("pref/rate", as: Double.self), 1.25)
    }

    @MainActor func testAppleRejoinAFormerlyDormantHintDoesNotShipWithLaterNewWork() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let seed = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        let plan = try XCTUnwrap(source.plan)
        let hint = CloudProjection.AppleTodayActivity.key(study: source.prefix, planID: plan.id)
        let word = try XCTUnwrap(plan.words.first)

        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.touch(.verbs)
        let earlier = try XCTUnwrap(source.replica.entries[hint])
        await discoverAndJoin(sender)
        let unchanged = await f.transport.record
        XCTAssertEqual(unchanged, seed)
        XCTAssertEqual(try source.appleRejoinHold()?.stamps[hint], earlier.stamp)

        source.review(word)
        await sender.sync()
        await f.optIn(peer, receiver)
        let saved = await f.transport.record
        let wire = try CourseRecordPayload.decode(XCTUnwrap(saved).payload)
        XCTAssertNil(wire.entries[hint])
        XCTAssertEqual(source.replica.entries[hint], earlier)
        XCTAssertEqual(source.resume, .verbs)
        XCTAssertEqual(peer.plan?.id, plan.id)
        XCTAssertTrue(peer.isReviewed(word))
        XCTAssertEqual(peer.resume, .vocab)
    }

    @MainActor func testAppleRejoinProtectsABlockedDescendantFromAPeerWhileIndependentWorkSyncs() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (peer, receiver) = try f.install()
        await f.optIn(source, sender)
        let plan = try XCTUnwrap(source.plan)
        source.review(try XCTUnwrap(plan.words.first))
        await sender.sync()
        await f.optIn(peer, receiver)
        XCTAssertEqual(peer.plan?.id, plan.id)

        sender.setEnabled(false, from: sender.syncPreferenceControl)
        source.toggleRead(.text)
        await discoverAndJoin(sender)
        source.toggleRead(.text)
        let key = source.workKey(.text)
        let childScalar = try XCTUnwrap(source.replica.entries[key])
        let independent = try XCTUnwrap(plan.words.dropFirst().first)
        source.review(independent)

        // Make the peer's independent scalar newer so normal LWW would erase the local undo.
        try peer.commit { replica in
            let clock = "apple-sync/observed-clock"
            replica.entries[clock] = Entry(key: clock, stamp: childScalar.stamp, value: nil)
        }
        peer.toggleRead(.text)
        XCTAssertGreaterThan(try XCTUnwrap(peer.replica.entries[key]).stamp, childScalar.stamp)
        await receiver.sync()
        await sender.sync()
        await receiver.refresh()
        let saved = await f.transport.record
        let wire = try CourseRecordPayload.decode(XCTUnwrap(saved).payload)
        let textEvents = try CloudProjection.appleActivities(for: plan.id, study: source.prefix, in: wire)
        XCTAssertEqual(textEvents.map(\.activity.positive), [true])
        XCTAssertEqual(source.replica.entries[key], childScalar)
        XCTAssertFalse(source.completed(.text))
        XCTAssertTrue(peer.completed(.text))
        XCTAssertTrue(peer.isReviewed(independent))
        XCTAssertNil(source.error)
    }

    @MainActor func testAppleCourseRecordSharesSixPathsWithoutPrivateReadingOrAnswers() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let seed = try await f.seed()
        let (source, sender) = try f.install()
        let (reader, receiver) = try f.install()
        let guestWord = try XCTUnwrap(source.plan?.words.first)
        source.save(guestWord)
        let guest = try XCTUnwrap(FileManager.default.subpathsOfDirectory(atPath: f.root.path).first {
            $0.hasSuffix("/\(StudyStore.digest("guest")).json")
        })
        let guestFile = f.root.appendingPathComponent(guest)
        let guestBefore = try Data(contentsOf: guestFile)
        await f.optIn(source, sender)
        await f.optIn(reader, receiver)
        let initialAccepted = await f.transport.record
        XCTAssertEqual(initialAccepted, seed, "Merely enabling an existing empty course record is read-only")
        XCTAssertFalse(reader.isSaved(guestWord))
        let course = try XCTUnwrap(source.curriculum)
        let catalog = try XCTUnwrap(source.bundledCourses)
        var lookalike = guestWord
        lookalike.id = try XCTUnwrap(guestWord.id.split(separator: ":").last.map(String.init))
        let wordFixture = try JSONSerialization.jsonObject(with: JSONEncoder().encode(lookalike))
        let label = ["en": "Local lookalike", "zh": "本地对照课程"]
        let importMarker = "synthetic-import-only"
        let imported = try JSONSerialization.data(withJSONObject: [
            "format": "atelier-francais/course-pack", "formatVersion": 1, "id": "private-lookalike", "revision": 1,
            "title": label, "author": "Offline fixture",
            "paths": [["id": "a1", "label": label, "lessons": ["local-lesson"]]],
            "lessons": [["id": "local-lesson", "title": "Local lesson", "level": "A1", "topic": label,
                         "words": [wordFixture], "verbs": [],
                         "text": ["title": "Local lesson", "paragraphs": [[["fr": importMarker, "en": importMarker, "zh": importMarker]]]]]],
        ])
        let pack = try CoursePack(data: imported, store: source)
        try pack.install(in: source)
        let privateWord = try XCTUnwrap(pack.lessons.first?.words.first)
        XCTAssertEqual(privateWord.meaning, guestWord.meaning)
        XCTAssertNotEqual(privateWord.id, guestWord.id)
        source.save(privateWord)
        XCTAssertTrue(source.isSaved(privateWord))

        let a1 = "official:atelier-a1-extended", expanded = "official:atelier-a2-b1-extended"
        let itinerary = [
            ("original/a1", "original/a1-01"),
            (a1 + "/a1", a1 + "/a1-05"),
            (expanded + "/a2", expanded + "/a2-06"),
            (expanded + "/b1", expanded + "/b1-05"),
            (expanded + "/a2-to-b1", expanded + "/b1-03"),
            (expanded + "/travel", expanded + "/a2-04"),
        ]
        XCTAssertEqual(Set(itinerary.map(\.0)), Set(catalog.paths.map(\.id) + ["original/a1"]))
        var previous: VersionedRecord = seed
        var completed: [(DayPlan, Word, VerbPrompt)] = []
        let privateAnswer = "synthetic-typed-answer"
        let privateDraft = "synthetic-unchecked-draft"
        for (index, item) in itinerary.enumerated() {
            let path = try XCTUnwrap(source.availablePaths.first { $0.id == item.0 })
            source.start(path: path, at: item.1, today: index == 0)
            if index != 0 {
                let before = reader.plan
                await sender.sync()
                let chosen = await f.transport.record
                previous = try XCTUnwrap(chosen)
                if index == 3 {
                    f.date = f.date.addingTimeInterval(86_400)
                    try source.ensureDay()
                    try reader.ensureDay()
                    XCTAssertNotEqual(reader.plan?.lesson.id, item.1)
                    await receiver.refresh()
                } else {
                    await receiver.refresh()
                    XCTAssertEqual(reader.plan, before, "The next lesson must not replace today's work")
                    f.date = f.date.addingTimeInterval(86_400)
                    try source.ensureDay()
                    try reader.ensureDay()
                }
                XCTAssertEqual(reader.plan?.pathID, item.0)
                XCTAssertEqual(reader.plan?.lesson.id, item.1)
            }
            let plan = try XCTUnwrap(source.plan)
            XCTAssertEqual(plan.pathID, item.0)
            XCTAssertEqual(plan.lesson.id, item.1)
            XCTAssertTrue(plan.id.hasPrefix(DayPlan.appleCourseIDPrefix))
            let word = try XCTUnwrap(plan.words.first)
            let prompt = try XCTUnwrap(plan.prompts.first)
            let draft = try XCTUnwrap(plan.prompts.dropFirst().first)
            let verb = try XCTUnwrap(course.verbs.first { $0.id == prompt.verbID })
            let assignment = try XCTUnwrap(source.assignment)
            source.review(word)
            source.answer(prompt, given: privateAnswer, verb: verb)
            source.draftVerbAnswer(privateDraft, for: draft, in: assignment)
            source.toggleRead(.text)
            XCTAssertEqual(source.useReading(try XCTUnwrap(source.proposeReading(in: assignment))), .used)
            let switched = try XCTUnwrap(source.reading)
            XCTAssertNotEqual(switched, plan.reading)
            source.toggleRead(.reading)
            source.save(word)
            XCTAssertTrue(source.isSaved(word))

            if index == 2 {
                sender.networkAvailabilityChanged(false)
                await f.transport.failNextWrite(with: .recoverable(.network, retryAfter: nil))
                await sender.sync()
                let stillPrevious = await f.transport.record
                XCTAssertEqual(stillPrevious, previous)
                XCTAssertTrue(source.syncMessage.contains("will retry on reconnect"))
                XCTAssertFalse(reader.isSaved(word))
                await sender.networkAvailabilityChanged(true)?.value
            } else {
                await sender.sync()
            }
            XCTAssertNil(source.error)
            let recorded = await f.transport.record
            let updated = try XCTUnwrap(recorded)
            let submitted = await f.transport.lastSubmittedRevision
            XCTAssertEqual(submitted, previous.revision)
            XCTAssertNotEqual(updated.revision, previous.revision)
            await receiver.refresh()
            XCTAssertNil(reader.error)
            XCTAssertEqual(reader.plan?.id, plan.id)
            XCTAssertTrue(reader.isReviewed(word))
            XCTAssertTrue(reader.isSaved(word))
            XCTAssertTrue(reader.completed(.text))
            XCTAssertFalse(reader.completed(.reading))
            XCTAssertNotEqual(reader.reading, switched)
            XCTAssertEqual(reader.verbAnswer(prompt)?.given, "")
            XCTAssertEqual(reader.verbAnswer(prompt)?.correct, false)
            XCTAssertEqual(source.verbAnswer(prompt)?.given, privateAnswer)
            XCTAssertEqual(try source.replica.get(assignment.workKey(.verbs, item: "draft/\(draft.id)"), as: String.self), privateDraft)
            XCTAssertFalse(reader.isSaved(privateWord))
            let wire = try JSONDecoder().decode(Replica.self, from: updated.payload)
            let bookmark = try XCTUnwrap(wire.get("saved/\(word.id)", as: CloudProjection.AppleBookmark.self))
            XCTAssertTrue(bookmark.saved)
            XCTAssertEqual(bookmark.identity.count, 64)
            XCTAssertFalse(wire.entries.keys.contains { $0.contains("/reading") || $0.contains("/draft/") || $0.contains(pack.id) })
            let decodedValues = wire.entries.values.compactMap(\.value)
            for marker in [privateAnswer, privateDraft, switched.plain, importMarker] {
                XCTAssertFalse(decodedValues.contains { $0.range(of: Data(marker.utf8)) != nil })
            }
            XCTAssertThrowsError(try CloudProjection.receive(wire, curriculum: course, local: Replica(), schemaVersion: updated.schemaVersion))
            completed.append((plan, word, prompt))
            source.save(word)
            await sender.sync()
            await receiver.refresh()
            XCTAssertFalse(reader.isSaved(word))
            XCTAssertTrue(reader.isReviewed(word))
            let afterUnsave = await f.transport.record
            previous = try XCTUnwrap(afterUnsave)
            let removal = try JSONDecoder().decode(Replica.self, from: previous.payload)
            XCTAssertEqual(try removal.get("saved/\(word.id)", as: CloudProjection.AppleBookmark.self),
                           .init(identity: bookmark.identity, saved: false))
        }
        for (plan, word, prompt) in completed.dropLast() {
            XCTAssertTrue(reader.dayPlans.contains { $0.id == plan.id && $0.date == plan.date })
            let earlier = StudyAssignment(generation: reader.generation, planID: plan.id, studyPrefix: reader.prefix)
            XCTAssertEqual(try reader.replica.get(earlier.workKey(.vocab, item: word.id), as: Bool.self), true)
            XCTAssertEqual(try reader.replica.get(earlier.workKey(.verbs, item: prompt.id), as: DrillAnswer.self)?.given, "")
            XCTAssertEqual(try reader.replica.get(earlier.workKey(.text), as: Bool.self), true)
        }
        XCTAssertFalse(reader.availablePaths.contains { $0.id == pack.paths.first?.id })
        XCTAssertTrue(source.isSaved(privateWord))
        XCTAssertEqual(try Data(contentsOf: guestFile), guestBefore)
    }

    @MainActor func testOverlappingAppleWritesKeepEarlierAndStartedTodayAcrossRealConditionalConflict() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let nextDay = f.date.addingTimeInterval(86_400)
        let (a, sender) = try f.install()
        let (b, receiver) = try f.install(now: { nextDay })
        await f.optIn(a, sender)
        await f.optIn(b, receiver)
        XCTAssertEqual(a.scope, b.scope)
        XCTAssertNotEqual(a.device, b.device)

        func acknowledged(_ study: StudyStore) throws -> VersionedRecord {
            try JSONDecoder().decode(SyncBase.self, from: XCTUnwrap(study.loadSyncBase())).record()
        }
        let shared = await f.transport.record
        let base = try XCTUnwrap(shared)
        XCTAssertEqual(try acknowledged(a), base)
        XCTAssertEqual(try acknowledged(b), base)

        let pathID = "official:atelier-a1-extended/a1"
        let lessonID = "official:atelier-a1-extended/a1-05"
        let aPath = try XCTUnwrap(a.availablePaths.first { $0.id == pathID })
        let bPath = try XCTUnwrap(b.availablePaths.first { $0.id == pathID })
        a.start(path: aPath, at: lessonID, today: true)
        b.start(path: bPath, at: lessonID, today: true)
        _ = try a.saveGoals(vocabulary: 2, conjugation: 2)
        _ = try b.saveGoals(vocabulary: 4, conjugation: 3)
        let earlier = try XCTUnwrap(a.plan), today = try XCTUnwrap(b.plan)
        XCTAssertEqual(earlier.lesson.id, lessonID)
        XCTAssertEqual(today.lesson.id, lessonID)
        XCTAssertLessThan(earlier.date, today.date)
        XCTAssertNotEqual(earlier.id, today.id)
        XCTAssertEqual(earlier.words.count, 2)
        XCTAssertEqual(today.words.count, 4)
        for word in earlier.words { a.review(word) }
        let prompt = try XCTUnwrap(earlier.prompts.first)
        let verb = try XCTUnwrap(a.curriculum?.verbs.first { $0.id == prompt.verbID })
        a.answer(prompt, given: "synthetic wrong answer", verb: verb)
        a.toggleRead(.reading)
        let bWord = try XCTUnwrap(today.words.first)
        b.review(bWord)
        let draft = try XCTUnwrap(today.prompts.first)
        let assignment = try XCTUnwrap(b.assignment)
        b.draftVerbAnswer("synthetic private draft", for: draft, in: assignment)
        b.set("pref/language", "zh")

        let reads = await f.transport.loadAttempts
        let writes = await f.transport.saveAttempts
        await f.transport.pauseNextSubmittedSave()
        let losingWrite = Task {
            await sender.sync()
            await f.transport.finishUnsubmittedSaveProbe()
        }
        guard await f.transport.waitForSubmittedSave() else {
            await losingWrite.value
            return XCTFail("The Earlier write never reached conditional dispatch")
        }
        let earlierRequest = await f.transport.lastSubmittedRevision
        let whileHeld = await f.transport.record
        await receiver.sync()
        let todayRequest = await f.transport.lastSubmittedRevision
        let winner = await f.transport.record
        await f.transport.resumeSubmittedSave(commit: true)
        await losingWrite.value

        let acceptedToday = try XCTUnwrap(winner)
        let conflict = await f.transport.lastConditionalConflict
        let retry = await f.transport.lastSubmittedRevision
        let afterReads = await f.transport.loadAttempts
        let afterWrites = await f.transport.saveAttempts
        XCTAssertEqual(whileHeld, base)
        XCTAssertEqual(earlierRequest, base.revision)
        XCTAssertEqual(todayRequest, base.revision)
        XCTAssertNotEqual(acceptedToday.revision, base.revision)
        XCTAssertEqual(conflict?.revision, base.revision)
        XCTAssertEqual(conflict?.server, acceptedToday, "The real conflict returns the winning payload and tag together")
        XCTAssertEqual(retry, acceptedToday.revision)
        XCTAssertEqual(afterReads - reads, 2, "The loser must use the conflict observation, not split it across another read")
        XCTAssertEqual(afterWrites - writes, 3)
        XCTAssertNil(a.error)
        XCTAssertNil(b.error)

        let retained = await f.transport.record
        let final = try XCTUnwrap(retained)
        XCTAssertEqual(try acknowledged(a), final)
        XCTAssertNotEqual(final.revision, acceptedToday.revision)
        let winningWire = try CourseRecordPayload.decode(acceptedToday.payload)
        let wire = try CourseRecordPayload.decode(final.payload)
        let bPlanKey = "\(b.prefix)/plan/\(today.id)", aPlanKey = "\(a.prefix)/plan/\(earlier.id)"
        let bReview = assignment.workKey(.vocab, item: bWord.id)
        for key in [bPlanKey, bReview, "pref/language"] {
            XCTAssertNotNil(winningWire.entries[key])
            XCTAssertEqual(wire.entries[key], winningWire.entries[key])
        }
        XCTAssertNil(winningWire.entries[aPlanKey])
        for (plan, key) in [(earlier, aPlanKey), (today, bPlanKey)] {
            let descriptor = try XCTUnwrap(wire.get(key, as: CloudPlan.self))
            XCTAssertEqual(descriptor.id, plan.id)
            XCTAssertEqual(descriptor.pathID, pathID)
            XCTAssertEqual(descriptor.date, plan.date)
            XCTAssertEqual(descriptor.vocabGoal, plan.vocabGoal)
            XCTAssertEqual(descriptor.verbGoal, plan.verbGoal)
            XCTAssertEqual(descriptor.wordIDs, plan.words.map(\.id))
        }
        XCTAssertNil(wire.entries[a.workKey(.reading)])
        let draftKey = assignment.workKey(.verbs, item: "draft/\(draft.id)")
        XCTAssertNil(wire.entries[draftKey])

        await receiver.refresh()
        XCTAssertEqual(b.plan?.id, today.id)
        XCTAssertTrue(b.isReviewed(bWord))
        XCTAssertTrue(try b.replica.get(draftKey, as: String.self) != nil)
        let (fresh, observer) = try f.install(now: { nextDay })
        await f.optIn(fresh, observer)
        XCTAssertEqual(try acknowledged(fresh), final)
        XCTAssertEqual(fresh.plan?.id, today.id)
        XCTAssertEqual(fresh.plan?.words.count, 4)
        XCTAssertEqual(fresh.plan?.words.filter(fresh.isReviewed).count, 1)
        XCTAssertEqual(fresh.languagePreference, "zh")
        let history = try fresh.earlierAppleProgress(path: bPath, lesson: today.lesson)
        XCTAssertEqual(history.map(\.id), [earlier.date])
        let day = try XCTUnwrap(history.first)
        XCTAssertEqual(day.reviewed, 2)
        XCTAssertEqual(day.assigned, 2)
        XCTAssertEqual(day.vocabularyGoals, [2])
        XCTAssertEqual(day.activities.first { $0.item == .verb(prompt.id) }?.outcomes, [false])
        let earlierAnswer = try fresh.replica.get(a.workKey(.verbs, item: prompt.id), as: DrillAnswer.self)
        XCTAssertEqual(earlierAnswer?.given, "")
        XCTAssertNil(fresh.replica.entries[a.workKey(.reading)])
        XCTAssertNil(fresh.replica.entries[draftKey])
    }

    @MainActor func testAppleCourseRecordKeepsMixedTodayChoicesAndRetriesTheExactConflict() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (source, sender) = try f.install()
        let (reader, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(reader, receiver)
        let original = try XCTUnwrap(source.plan)
        let travel = try XCTUnwrap(reader.availablePaths.first { $0.id == "official:atelier-a2-b1-extended/travel" })
        reader.start(path: travel, at: "official:atelier-a2-b1-extended/a2-04", today: true)
        let extended = try XCTUnwrap(reader.plan)
        XCTAssertEqual(extended.pathID, travel.id)
        let originalWord = try XCTUnwrap(original.words.first)
        source.review(originalWord)
        source.toggleRead(.text)
        reader.toggleRead(.text)
        reader.toggleRead(.text)
        await sender.sync()
        let first = await f.transport.record
        let originalOnly = try XCTUnwrap(first)
        await receiver.sync()
        XCTAssertEqual(reader.plan?.id, extended.id)
        let together = await f.transport.record
        let mixed = try XCTUnwrap(together)
        XCTAssertNotEqual(mixed.revision, originalOnly.revision)

        source.set("pref/language", "zh")
        await f.transport.setRecord(originalOnly)
        await f.transport.setConflict(mixed)
        let attemptsBefore = await f.transport.saveAttempts
        await sender.sync()
        let attemptsAfter = await f.transport.saveAttempts
        let retry = await f.transport.lastSubmittedRevision
        XCTAssertEqual(attemptsAfter, attemptsBefore + 2)
        XCTAssertEqual(retry, mixed.revision)
        XCTAssertEqual(source.plan?.id, original.id)
        XCTAssertTrue(source.isReviewed(originalWord))
        await receiver.refresh()
        XCTAssertEqual(reader.plan?.id, extended.id)
        XCTAssertEqual(reader.languagePreference, "zh")
        XCTAssertFalse(reader.completed(.text))

        let a2 = try XCTUnwrap(source.availablePaths.first { $0.id == "official:atelier-a2-b1-extended/a2" })
        let b1 = try XCTUnwrap(reader.availablePaths.first { $0.id == "official:atelier-a2-b1-extended/b1" })
        source.start(path: a2, at: "official:atelier-a2-b1-extended/a2-06", today: false)
        reader.start(path: b1, at: "official:atelier-a2-b1-extended/b1-05", today: false)
        await sender.sync()
        await receiver.sync()
        let (untouched, observer) = try f.install()
        await f.optIn(untouched, observer)
        let tomorrow = StudyPlanner.dateKey(f.date.addingTimeInterval(86_400))
        XCTAssertEqual(Set(try untouched.appleNextLessons(on: tomorrow).map(\.pathID)), [a2.id, b1.id])
        XCTAssertFalse(untouched.hasWork)
        XCTAssertNotEqual(untouched.plan?.id, original.id)
        XCTAssertNotEqual(untouched.plan?.id, extended.id)
        let alternatives = untouched.todayAlternatives
        let originalOffer = try XCTUnwrap(alternatives.first { $0.id == original.id })
        let extendedOffer = try XCTUnwrap(alternatives.first { $0.id == extended.id })
        untouched.selectPlan(extendedOffer)
        XCTAssertFalse(untouched.completed(.text))
        untouched.selectPlan(originalOffer)
        XCTAssertTrue(untouched.completed(.text))
        XCTAssertTrue(untouched.isReviewed(originalWord))
        XCTAssertEqual(untouched.plan?.lesson.text, original.lesson.text)
        f.date = f.date.addingTimeInterval(86_400)
        try untouched.ensureDay()
        XCTAssertFalse([a2.id, b1.id].contains(untouched.plan?.pathID ?? ""), "Ambiguous next-day choices cannot choose for the peer")
    }

    @MainActor func testAppleNextLessonResolutionKeepsUnseenChoicesAndPreservesToday() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (a, sender) = try f.install()
        let peerName = "atelier-apple-next-" + UUID().uuidString
        let (b, receiver) = try f.install(named: peerName)
        await f.optIn(a, sender)
        await f.optIn(b, receiver)
        let aToday = try XCTUnwrap(a.plan), bToday = try XCTUnwrap(b.plan)
        let aWord = try XCTUnwrap(aToday.words.first), bWord = try XCTUnwrap(bToday.words.first)
        a.review(aWord)
        b.review(bWord)
        let a1 = try XCTUnwrap(a.availablePaths.first { $0.id == "official:atelier-a1-extended/a1" })
        let a2 = try XCTUnwrap(a.availablePaths.first { $0.id == "official:atelier-a2-b1-extended/a2" })
        let b1 = try XCTUnwrap(b.availablePaths.first { $0.id == "official:atelier-a2-b1-extended/b1" })
        let travel = try XCTUnwrap(b.availablePaths.first { $0.id == "official:atelier-a2-b1-extended/travel" })
        let same = "official:atelier-a2-b1-extended/a2-06", left = "official:atelier-a1-extended/a1-08"
        let right = "official:atelier-a2-b1-extended/b1-05", unseen = "official:atelier-a2-b1-extended/a2-04"
        let sameLesson = try XCTUnwrap(a.availableLessons.first { $0.id == same })
        let leftLesson = try XCTUnwrap(a.availableLessons.first { $0.id == left })
        let tomorrow = StudyPlanner.dateKey(f.date.addingTimeInterval(86_400))
        func wire() async throws -> Replica {
            let record = await f.transport.record
            return try JSONDecoder().decode(Replica.self, from: XCTUnwrap(record).payload)
        }
        a.start(path: a2, at: same, today: false)
        b.start(path: a2, at: same, today: false)
        await sender.sync()
        await receiver.sync()
        await sender.sync()
        XCTAssertEqual(try a.appleNextLessons(on: tomorrow).map(\.lessonID), [same])
        XCTAssertEqual(try sender.appleNextChoiceControl(for: a)?.choices.options.count, 1)
        XCTAssertTrue(try sender.nextLessonStartControl(path: a2, lesson: sameLesson, for: a).isScheduled)

        a.start(path: a1, at: left, today: false)
        b.start(path: b1, at: right, today: false)
        await receiver.sync()
        await sender.sync()
        let conflict = try XCTUnwrap(sender.appleNextChoiceControl(for: a))
        XCTAssertEqual(Set(conflict.choices.options.map(\.id.lessonID)), [left, right])
        let conflictingPreview = try sender.nextLessonStartControl(path: a1, lesson: leftLesson, for: a)
        XCTAssertTrue(conflictingPreview.needsResolution)
        XCTAssertFalse(conflictingPreview.isScheduled)
        XCTAssertEqual(Set(conflict.choices.options.map(\.path.en)), [a1.label.en, b1.label.en])
        XCTAssertEqual(Set(conflict.choices.options.map(\.path.zh)), [a1.label.zh, b1.label.zh])
        XCTAssertEqual(a.plan, aToday)
        XCTAssertEqual(b.plan, bToday)
        a.selectPath("original/a1")
        XCTAssertEqual(Set(try a.appleNextLessons(on: tomorrow).map(\.lessonID)), [left, right],
                       "A usual path preference is not an exact lesson resolution")
        let leftOption = try XCTUnwrap(conflict.choices.options.first { $0.id.lessonID == left })
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        XCTAssertNil(try sender.appleNextChoiceControl(for: a))
        let resumed = try XCTUnwrap(sender.setEnabled(true, from: sender.syncPreferenceControl))
        await resumed.value
        await confirmExistingJoin(sender)
        let beforeStale = a.replica.entries
        sender.resolveAppleNextLesson(leftOption.id, from: conflict, for: a)
        XCTAssertEqual(a.replica.entries, beforeStale)
        XCTAssertNotNil(a.error)
        a.error = nil
        let observed = try XCTUnwrap(sender.appleNextChoiceControl(for: a))

        // The peer still knows only its own choice. Its new choice was never in the resolver's displayed set.
        XCTAssertEqual(try b.appleNextLessons(on: tomorrow).map(\.lessonID), [right])
        b.start(path: travel, at: unseen, today: false)
        sender.resolveAppleNextLesson(leftOption.id, from: observed, for: a)
        XCTAssertNil(a.error)
        XCTAssertEqual(try a.appleNextLessons(on: tomorrow).map(\.lessonID), [left])
        XCTAssertTrue(try sender.nextLessonStartControl(path: a1, lesson: leftLesson, for: a).isScheduled)
        XCTAssertEqual(a.plan, aToday)
        let historical = try await wire()
        await receiver.sync()
        await sender.sync()
        await receiver.sync()
        let conflicting = try XCTUnwrap(receiver.appleNextChoiceControl(for: b))
        XCTAssertEqual(Set(conflicting.choices.options.map(\.id.lessonID)), [left, unseen])
        XCTAssertEqual(Set(try a.appleNextLessons(on: tomorrow).map(\.lessonID)), [left, unseen])
        XCTAssertEqual(a.plan, aToday)
        XCTAssertEqual(b.plan, bToday)
        let withUnseen = try await wire()
        let priorKeys = historical.entries.filter { $0.key.contains("/apple-next/") }
        XCTAssertTrue(priorKeys.allSatisfy { withUnseen.entries[$0.key] == $0.value })
        let changed = a.replica.entries
        sender.resolveAppleNextLesson(leftOption.id, from: observed, for: a)
        XCTAssertNotNil(a.error)
        XCTAssertEqual(a.replica.entries, changed)
        a.error = nil

        let picked = try XCTUnwrap(conflicting.choices.options.first { $0.id.lessonID == unseen })
        receiver.resolveAppleNextLesson(picked.id, from: conflicting, for: b)
        await receiver.sync()
        await sender.sync()
        XCTAssertNil(a.error)
        XCTAssertNil(b.error)
        XCTAssertEqual(try receiver.appleNextChoiceControl(for: b)?.choices.options.map(\.id), [picked.id])
        XCTAssertEqual(try a.appleNextLessons(on: tomorrow), [picked.id])
        XCTAssertEqual(a.plan, aToday)
        XCTAssertEqual(b.plan, bToday)
        XCTAssertTrue(a.isReviewed(aWord))
        XCTAssertTrue(b.isReviewed(bWord))

        let (restored, _) = try f.install(named: peerName)
        try restored.activate(b.scope)
        XCTAssertEqual(restored.plan, bToday)
        XCTAssertEqual(try restored.appleNextLessons(on: tomorrow), [picked.id])
        let beforeProfile = restored.replica.entries
        XCTAssertThrowsError(try restored.resolveAppleNextLesson(picked.id, from: conflicting.choices))
        XCTAssertEqual(restored.replica.entries, beforeProfile)
        f.date = f.date.addingTimeInterval(86_400)
        let afterRollover = b.replica.entries
        receiver.resolveAppleNextLesson(picked.id, from: conflicting, for: b)
        XCTAssertEqual(b.replica.entries, afterRollover)
        for store in [a, restored] {
            try store.ensureDay()
            XCTAssertEqual(store.plan?.lesson.id, unseen)
            XCTAssertEqual(store.plan?.pathID, travel.id)
            XCTAssertEqual(store.plan?.date, tomorrow)
        }
        let priorEpoch = a.epoch
        a.resetProgress(expectedGeneration: a.generation)
        XCTAssertNotEqual(a.epoch, priorEpoch)
        let afterReset = a.replica.entries
        sender.resolveAppleNextLesson(leftOption.id, from: observed, for: a)
        XCTAssertEqual(a.replica.entries, afterReset)
        print("APPLE_NEXT_RESOLUTION equal=1 initialConflict=2 unseenConflict=2 resolved=1 exactRollover=2 startedTodayPreserved=true")
    }

    @MainActor func testAppleNextLessonAppliesOnceAfterMissedCalendarDay() async throws {
        enum Case: String, CaseIterable { case exact, resolved, peerAlreadyUsed, newer }
        for scenario in Case.allCases {
            let f = AppleCourseFixture()
            defer { f.cleanup() }
            _ = try await f.seed()
            let (a, sender) = try f.install()
            var peerDate = f.date
            let peerName = "atelier-missed-" + UUID().uuidString
            let (b, receiver) = try f.install(named: peerName, now: { peerDate })
            await f.optIn(a, sender)
            await f.optIn(b, receiver)
            let a1 = try XCTUnwrap(a.availablePaths.first { $0.id == "official:atelier-a1-extended/a1" })
            let travel = try XCTUnwrap(b.availablePaths.first { $0.id == "official:atelier-a2-b1-extended/travel" })
            let target = "official:atelier-a1-extended/a1-07"
            a.start(path: a1, at: target, today: false)
            if scenario == .resolved {
                b.start(path: travel, at: "official:atelier-a2-b1-extended/a2-04", today: false)
                await receiver.sync()
                await sender.sync()
                let control = try XCTUnwrap(sender.appleNextChoiceControl(for: a))
                XCTAssertEqual(control.choices.options.count, 2)
                let chosen = try XCTUnwrap(control.choices.options.first { $0.id.lessonID == target })
                sender.resolveAppleNextLesson(chosen.id, from: control, for: a)
            }
            await sender.sync()
            await receiver.sync()
            XCTAssertNil(a.error)
            XCTAssertNil(b.error)
            if scenario == .peerAlreadyUsed {
                peerDate = peerDate.addingTimeInterval(86_400)
                try b.ensureDay()
                XCTAssertEqual(b.plan?.lesson.id, target)
                b.review(try XCTUnwrap(b.plan?.words.first))
                await receiver.sync()
                await sender.sync()
                XCTAssertTrue(a.dayPlans.contains { $0.date == StudyPlanner.dateKey(peerDate) && $0.lesson.id == target })
            }

            let resumed = f.date.addingTimeInterval(2 * 86_400)
            let newer = "official:atelier-a1-extended/a1-05"
            if scenario == .newer {
                f.date = f.date.addingTimeInterval(86_400)
                a.start(path: a1, at: newer, today: false)
                f.date = resumed
                await sender.sync()
                await receiver.sync()
            }
            f.date = resumed
            peerDate = f.date
            let (cold, _) = try f.install(named: peerName, now: { peerDate })
            try cold.activate(b.scope)
            try a.ensureDay()
            let expected = scenario == .newer ? newer : target
            XCTAssertEqual(a.plan?.lesson.id, expected, scenario.rawValue)
            XCTAssertEqual(a.plan?.date, StudyPlanner.dateKey(f.date))
            if scenario == .peerAlreadyUsed {
                XCTAssertEqual(cold.plan?.lesson.id, "official:atelier-a1-extended/a1-08")
            } else {
                XCTAssertEqual(cold.plan?.lesson.id, expected, scenario.rawValue)
            }
            f.date = f.date.addingTimeInterval(86_400)
            peerDate = f.date
            try a.ensureDay()
            try cold.ensureDay()
            XCTAssertNotEqual(a.plan?.lesson.id, target)
            XCTAssertNotEqual(cold.plan?.lesson.id, target)
            XCTAssertNotEqual(a.plan?.lesson.id, expected)
            XCTAssertNotEqual(cold.plan?.lesson.id, expected)
        }
    }

    @MainActor func testAppleMissedNextLessonArrivingLateOnlyChangesUntouchedBundledToday() async throws {
        enum Case: CaseIterable { case untouched, started, imported }
        for scenario in Case.allCases {
            let f = AppleCourseFixture()
            defer { f.cleanup() }
            _ = try await f.seed()
            let (author, sender) = try f.install()
            let (peer, receiver) = try f.install()
            await f.optIn(author, sender)
            await f.optIn(peer, receiver)
            let a1 = try XCTUnwrap(author.availablePaths.first { $0.id == "official:atelier-a1-extended/a1" })
            let target = "official:atelier-a1-extended/a1-07"
            author.start(path: a1, at: target, today: false)
            if scenario == .imported {
                let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("App/Core/Resources/course-packs/atelier-a1-extended.json")
                var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: resources)) as? [String: Any])
                payload["id"] = "local-missed-day-test"
                let imported = try CoursePack(data: JSONSerialization.data(withJSONObject: payload), store: peer)
                try imported.install(in: peer)
                let path = try XCTUnwrap(imported.paths.first)
                peer.start(path: path, at: "\(imported.id)/a1-05", today: false)
            }
            f.date = f.date.addingTimeInterval(2 * 86_400)
            try peer.ensureDay()
            let provisional = try XCTUnwrap(peer.plan)
            if scenario == .started { peer.review(try XCTUnwrap(provisional.words.first)) }
            await sender.sync()
            await receiver.sync()
            XCTAssertNil(peer.error)
            if scenario == .untouched {
                XCTAssertEqual(peer.plan?.lesson.id, target)
            } else {
                XCTAssertEqual(peer.plan, provisional)
                if scenario == .started { XCTAssertTrue(peer.isReviewed(try XCTUnwrap(provisional.words.first))) }
            }
            f.date = f.date.addingTimeInterval(86_400)
            try peer.ensureDay()
            XCTAssertNotEqual(peer.plan?.lesson.id, target)
        }
    }

    @MainActor func testAppleOverdueConflictRemainsVisibleAfterBothDevicesMissTheIntendedDay() async throws {
        enum Case: CaseIterable { case missed, started, newer }
        for scenario in Case.allCases {
            let f = AppleCourseFixture()
            defer { f.cleanup() }
            _ = try await f.seed()
            let (a, sender) = try f.install()
            let peerName = "atelier-overdue-" + UUID().uuidString
            let (b, receiver) = try f.install(named: peerName)
            await f.optIn(a, sender)
            await f.optIn(b, receiver)
            let a1 = try XCTUnwrap(a.availablePaths.first { $0.id == "official:atelier-a1-extended/a1" })
            let a2 = try XCTUnwrap(b.availablePaths.first { $0.id == "official:atelier-a2-b1-extended/a2" })
            let left = "official:atelier-a1-extended/a1-07"
            let right = "official:atelier-a2-b1-extended/a2-04"
            a.start(path: a1, at: left, today: false)
            b.start(path: a2, at: right, today: false)
            f.date = f.date.addingTimeInterval(2 * 86_400)
            if scenario == .started {
                try a.ensureDay()
                try b.ensureDay()
                XCTAssertEqual(a.plan?.lesson.id, left)
                XCTAssertEqual(b.plan?.lesson.id, right)
                a.review(try XCTUnwrap(a.plan?.words.first))
                b.review(try XCTUnwrap(b.plan?.words.first))
            }
            await sender.sync()
            await receiver.sync()
            await sender.sync()
            let aToday = a.plan
            let bToday = b.plan
            guard let conflict = try sender.appleNextChoiceControl(for: a) else {
                XCTFail("No overdue conflict control after missed day (\(scenario))")
                continue
            }
            XCTAssertEqual(Set(conflict.choices.options.map(\.id.lessonID)), [left, right])
            let selected = try XCTUnwrap(conflict.choices.options.first { $0.id.lessonID == right })
            sender.resolveAppleNextLesson(selected.id, from: conflict, for: a)
            await sender.sync()
            await receiver.sync()
            XCTAssertEqual(a.plan, aToday)
            XCTAssertEqual(b.plan, bToday)
            let retained = await f.transport.record
            let wire = try JSONDecoder().decode(Replica.self, from: XCTUnwrap(retained).payload)
            XCTAssertFalse(wire.entries.keys.contains { $0.contains("/apple-next-applied/") })
            let newer = "official:atelier-a1-extended/a1-05"
            if scenario == .newer {
                let lesson = try XCTUnwrap(a.availableLessons.first { $0.id == newer })
                let oldLesson = try XCTUnwrap(a.availableLessons.first { $0.id == left })
                let staleStart = try sender.nextLessonStartControl(path: a1, lesson: oldLesson, for: a)
                let start = try sender.nextLessonStartControl(path: a1, lesson: lesson, for: a)
                sender.startNextLesson(from: start, for: a)
                await sender.sync()
                await receiver.sync()
                let afterNewer = a.replica.entries
                sender.startNextLesson(from: staleStart, for: a)
                XCTAssertEqual(a.replica.entries, afterNewer)
                XCTAssertNotNil(a.error)
                XCTAssertEqual(try sender.appleNextChoiceControl(for: a)?.choices.options.map(\.id.lessonID), [newer])
            }
            f.date = f.date.addingTimeInterval(86_400)
            let (reopened, _) = try f.install(named: peerName)
            try reopened.activate(b.scope)
            try a.ensureDay()
            let expected = scenario == .newer ? newer : right
            XCTAssertEqual(a.plan?.lesson.id, expected)
            if scenario == .started {
                XCTAssertNotEqual(reopened.plan?.lesson.id, right, "The peer already applied this exact choice")
            } else {
                XCTAssertEqual(reopened.plan?.lesson.id, expected)
            }
            f.date = f.date.addingTimeInterval(86_400)
            try a.ensureDay()
            try reopened.ensureDay()
            XCTAssertNotEqual(a.plan?.lesson.id, right)
            XCTAssertNotEqual(reopened.plan?.lesson.id, right)
            XCTAssertNotEqual(a.plan?.lesson.id, expected)
            XCTAssertNotEqual(reopened.plan?.lesson.id, expected)
        }
    }

    @MainActor func testAppleRenderedStartCannotCrossConsentDayEpochOrProfile() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let (a, sender) = try f.install()
        await f.optIn(a, sender)
        let a1 = try XCTUnwrap(a.availablePaths.first { $0.id == "official:atelier-a1-extended/a1" })
        let lesson = try XCTUnwrap(a.availableLessons.first { $0.id == "official:atelier-a1-extended/a1-07" })
        func render() throws -> AccountController.NextLessonStartControl {
            try sender.nextLessonStartControl(path: a1, lesson: lesson, for: a)
        }
        func rejects(_ control: AccountController.NextLessonStartControl) {
            let before = a.replica.entries
            a.error = nil
            sender.startNextLesson(from: control, for: a)
            XCTAssertEqual(a.replica.entries, before)
            XCTAssertNotNil(a.error)
        }
        let priorConsent = try render()
        sender.setEnabled(false, from: sender.syncPreferenceControl)
        let resumed = try XCTUnwrap(sender.setEnabled(true, from: sender.syncPreferenceControl))
        await resumed.value
        rejects(priorConsent)
        let priorDay = try render()
        f.date = f.date.addingTimeInterval(86_400)
        rejects(priorDay)
        let priorEpoch = try render()
        let epoch = a.epoch
        a.resetProgress(expectedGeneration: a.generation)
        XCTAssertNotEqual(a.epoch, epoch)
        rejects(priorEpoch)
        let priorProfile = try render()
        try a.activate("guest")
        rejects(priorProfile)
        a.error = nil
        let guest = try render()
        sender.startNextLesson(from: guest, for: a)
        XCTAssertNil(a.error)
        XCTAssertEqual(a.pathID, a1.id)
        XCTAssertFalse(a.replica.entries.keys.contains { $0.contains("/apple-next/") })
    }

    @MainActor func testAppleEarlierProgressPreservesSamePlanConflictsInBothOrders() async throws {
        for undoFirst in [false, true] {
            let f = AppleCourseFixture()
            defer { f.cleanup() }
            _ = try await f.seed()
            let (a, sender) = try f.install()
            var peerDate = f.date
            let (b, receiver) = try f.install(now: { peerDate })
            let path = try XCTUnwrap(a.availablePaths.first { $0.id == "official:atelier-a1-extended/a1" })
            let lessonID = "official:atelier-a1-extended/a1-05"
            XCTAssertTrue(try a.earlierAppleProgress(path: path, lesson: XCTUnwrap(a.availableLessons.first { $0.id == lessonID })).isEmpty)
            await f.optIn(a, sender)
            await f.optIn(b, receiver)
            a.start(path: path, at: lessonID, today: true)
            b.start(path: path, at: lessonID, today: true)
            _ = try b.saveGoals(vocabulary: 5, conjugation: 3)
            let shared = try XCTUnwrap(a.plan), independent = try XCTUnwrap(b.plan)
            let word = try XCTUnwrap(shared.words.first)
            XCTAssertTrue(independent.words.contains(word))
            a.review(word)
            b.review(word)
            await sender.sync()
            await receiver.sync()
            XCTAssertEqual(b.plan, independent)
            let offered = try XCTUnwrap(b.todayAlternatives.first { $0.id == shared.id })
            b.selectPlan(offered)
            XCTAssertEqual(a.plan?.id, shared.id)
            XCTAssertEqual(b.plan?.id, shared.id)
            let prompt = try XCTUnwrap(shared.prompts.first)
            let draft = try XCTUnwrap(shared.prompts.dropFirst().first)
            let verb = try XCTUnwrap(a.curriculum?.verbs.first { $0.id == prompt.verbID })
            let draftKey = try XCTUnwrap(b.assignment).workKey(.verbs, item: "draft/\(draft.id)")
            let dailyReading = a.workKey(.reading)
            let textKey = a.workKey(.text), verbKey = a.workKey(.verbs, item: prompt.id)
            b.answer(prompt, given: "synthetic personal answer", verb: verb)
            b.draftVerbAnswer("synthetic private draft", for: draft, in: try XCTUnwrap(b.assignment))
            b.toggleRead(.text)
            b.toggleRead(.text)
            try await Task.sleep(for: .milliseconds(5))
            a.answer(prompt, given: verb.spoken(prompt.person), verb: verb)
            a.toggleRead(.text)
            a.toggleRead(.reading)
            if undoFirst {
                await receiver.sync()
                await sender.sync()
                await receiver.sync()
            } else {
                await sender.sync()
                await receiver.sync()
                await sender.sync()
            }
            XCTAssertNil(a.error)
            XCTAssertNil(b.error)
            func wire() async throws -> Replica {
                let record = await f.transport.record
                return try JSONDecoder().decode(Replica.self, from: XCTUnwrap(record).payload)
            }
            let conflicted = try await wire()
            XCTAssertEqual(try conflicted.get(textKey, as: Bool.self), true, "The old last-write-wins field retained Mark")
            XCTAssertNotNil(try conflicted.get(verbKey, as: CheckedOutcome.self))
            XCTAssertNil(conflicted.entries[draftKey])
            XCTAssertNil(conflicted.entries[dailyReading])
            XCTAssertTrue(a.completed(.reading))
            XCTAssertFalse(b.completed(.reading))
            let events = try CloudProjection.appleActivities(for: shared.id, study: a.prefix, in: conflicted)
            let earlierUndoHeads = CloudProjection.AppleActivityRecord.heads(events.filter { $0.activity.item == .lessonText })
            XCTAssertEqual(Set(earlierUndoHeads.map(\.activity.positive)), [false, true])
            XCTAssertEqual(events.count, 5)
            XCTAssertTrue(try b.earlierAppleProgress(path: path, lesson: shared.lesson).isEmpty)
            peerDate = peerDate.addingTimeInterval(86_400)
            try b.ensureDay()
            let today = b.plan
            let originalEntries = b.replica.entries
            let before = try b.earlierAppleProgress(path: path, lesson: shared.lesson)
            XCTAssertEqual(before.count, 1)
            let day = try XCTUnwrap(before.first)
            XCTAssertEqual(day.id, shared.date)
            XCTAssertEqual(try day.dateLabel(language: "en"), "Jan 15, 2027")
            XCTAssertTrue(try day.dateLabel(language: "zh").contains("15"))
            XCTAssertEqual(day.reviewed, 1)
            XCTAssertNil(day.assigned)
            XCTAssertEqual(day.vocabularyGoals, [5, shared.vocabGoal])
            XCTAssertTrue(day.vocabularyLabel(language: "en").contains("1 word reviewed"))
            XCTAssertTrue(day.vocabularyLabel(language: "zh").contains("已复习 1"))
            let checked = try XCTUnwrap(day.activities.first { $0.item == .verb(prompt.id) })
            XCTAssertEqual(checked.outcomes, [false, true])
            XCTAssertTrue(checked.label(language: "en").contains("Both correct and incorrect results"))
            XCTAssertTrue(checked.label(language: "zh").contains("有正确也有错误"))
            let undone = try XCTUnwrap(day.activities.first { $0.item == .lessonText })
            XCTAssertEqual(undone.outcomes, [false, true])
            XCTAssertEqual(undone.label(language: "en"), "Lesson text: no longer marked as read")
            XCTAssertEqual(undone.label(language: "zh"), "课程文本：已取消已读标记")
            XCTAssertEqual(b.plan, today)
            XCTAssertEqual(b.replica.entries, originalEntries)

            XCTAssertTrue(a.completed(.text))
            a.toggleRead(.text)
            let laterUndo = try XCTUnwrap(CloudProjection.AppleActivityRecord.heads(
                CloudProjection.appleActivities(for: shared.id, study: a.prefix, in: a.replica)
                    .filter { $0.activity.item == .lessonText }).first)
            XCTAssertEqual(laterUndo.activity.parents, earlierUndoHeads.map(\.id).sorted())
            a.toggleRead(.text)
            await sender.sync()
            await receiver.sync()
            XCTAssertNil(a.error)
            XCTAssertNil(b.error)
            let after = try XCTUnwrap(b.earlierAppleProgress(path: path, lesson: shared.lesson).first)
            XCTAssertEqual(after.activities.first { $0.item == .lessonText }?.outcomes, [true])
            XCTAssertEqual(after.activities.first { $0.item == .verb(prompt.id) }?.outcomes, [false, true])
            XCTAssertEqual(b.plan, today)
            XCTAssertEqual(a.plan?.id, shared.id)
            print("APPLE_EARLIER order=\(undoFirst ? "undo-first" : "mark-first") unique=1 goals=\(day.vocabularyGoals) concurrentUndo=true observedMark=true todayUnchanged=true")
        }
    }

    @MainActor func testAppleCourseRecordRejectsPrivateFieldsAndNeverRecreatesObservedRecord() async throws {
        let f = AppleCourseFixture()
        defer { f.cleanup() }
        let seed = try await f.seed()
        let (source, sender) = try f.install()
        let (reader, receiver) = try f.install()
        await f.optIn(source, sender)
        await f.optIn(reader, receiver)
        let plan = try XCTUnwrap(source.plan)
        source.review(try XCTUnwrap(plan.words.first))
        await sender.sync()
        await receiver.refresh()
        let recorded = await f.transport.record
        let current = try XCTUnwrap(recorded)
        let base = try reader.loadSyncBase()
        let before = reader.replica.entries
        var wire = try JSONDecoder().decode(Replica.self, from: current.payload)
        let planKey = "\(source.prefix)/plan/\(plan.id)"
        var changed = try XCTUnwrap(wire.get(planKey, as: CloudPlan.self))
        changed.lessonFingerprint = String(repeating: "0", count: 64)
        var incompatible = wire
        try incompatible.set(planKey, changed, device: source.device)
        let changedEntry = try XCTUnwrap(incompatible.entries[planKey])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        incompatible.entries[planKey] = Entry(key: planKey, stamp: changedEntry.stamp, value: try encoder.encode(changed))
        let mismatchedCatalog = VersionedRecord(payload: try encoder.encode(incompatible), schemaVersion: CloudProjection.appleCourseSchema,
                                                revision: current.revision)
        try wire.set("\(source.prefix)/work/\(plan.id)/reading/", true, device: source.device)
        let privateRecord = VersionedRecord(payload: try JSONEncoder().encode(wire), schemaVersion: CloudProjection.appleCourseSchema,
                                            revision: current.revision)
        let attempts = await f.transport.saveAttempts
        for record in [privateRecord, mismatchedCatalog, seed,
                       VersionedRecord(payload: seed.payload, schemaVersion: CloudProjection.schema, revision: current.revision)] {
            await f.transport.setRecord(record)
            await receiver.refresh()
            XCTAssertNotNil(reader.error)
            XCTAssertEqual(reader.replica.entries, before)
            XCTAssertEqual(try reader.loadSyncBase(), base)
            let after = await f.transport.saveAttempts
            XCTAssertEqual(after, attempts)
        }
        await f.transport.setRecord(nil)
        reader.set("pref/theme", "dark")
        await receiver.sync()
        XCTAssertEqual(reader.theme, "dark")
        XCTAssertTrue(reader.error?.contains("Nothing was merged or confirmed removed") == true)
        let after = await f.transport.saveAttempts
        let missing = await f.transport.record
        XCTAssertEqual(after, attempts)
        XCTAssertNil(missing)
    }

    @MainActor func testDeviceICloudOptInKeepsGuestAndOlderHistoriesAndCannotCreateMissingRecord() async throws {
        let fixture = try ICloudFixture()
        defer { fixture.cleanup() }
        let legacy = digest(["scope-v1", digest(["apple", "synthetic-old-app-identity"]), "test-icloud", "atelier-learner-v1"])
        let priorTest = "old-test-scope"
        fixture.store.set("pref/theme", "light")
        let guest = try fixture.profileBytes("guest")
        try fixture.store.activate(legacy)
        fixture.store.set("pref/theme", "dark")
        let oldBytes = try fixture.profileBytes(legacy)
        try fixture.store.saveSyncBase(Data("synthetic previous pair base".utf8))
        let oldBase = try fixture.store.loadSyncBase()
        try fixture.store.activate(priorTest)
        fixture.store.set("pref/language", "zh")
        let testBytes = try fixture.profileBytes(priorTest)
        try fixture.store.activate("guest")
        fixture.defaults.set(legacy, forKey: "privateSyncConsentScopeID")
        let account = fixture.makeAccount()

        await fixture.transport.setICloud(.noAccount)
        await account.attach(fixture.store)
        for unavailable in [ICloudAccountState.noAccount, .restricted, .temporarilyUnavailable, .couldNotDetermine] {
            await fixture.transport.setICloud(unavailable)
            await account.refresh()
            XCTAssertEqual(fixture.store.scope, "guest")
            XCTAssertNotNil(fixture.store.plan)
            XCTAssertFalse(account.canEnableSync)
            XCTAssertFalse(account.enabled)
        }
        await fixture.transport.setICloud(.available(accountID: "test-icloud"))
        await account.refresh()
        XCTAssertTrue(account.canEnableSync)
        XCTAssertFalse(account.enabled)
        XCTAssertEqual(fixture.store.scope, "guest")
        XCTAssertThrowsError(try fixture.profileBytes(fixture.scope.id))
        let before = [await fixture.transport.loadAttempts, await fixture.transport.saveAttempts]
        XCTAssertEqual(before, [0, 0])

        let optIn = try XCTUnwrap(account.setEnabled(true, from: account.syncPreferenceControl))
        await optIn.value
        XCTAssertFalse(account.enabled)
        XCTAssertEqual(account.learnerAction?.action, .prepare)
        XCTAssertEqual(fixture.store.scope, "guest")
        XCTAssertEqual(fixture.store.theme, "light", "Discovery must not switch away from local study.")
        XCTAssertNil(try fixture.store.loadSyncBase())
        let after = await fixture.transport.lifecycleCounts()
        let remote = await fixture.transport.record
        XCTAssertEqual(after, [1, 0, 0, 0, 0])
        XCTAssertNil(remote)

        account.setEnabled(false, from: account.syncPreferenceControl)
        XCTAssertEqual(try fixture.profileBytes("guest"), guest)
        XCTAssertEqual(try fixture.profileBytes(legacy), oldBytes)
        XCTAssertEqual(try fixture.profileBytes(priorTest), testBytes)
        try fixture.store.activate(legacy)
        XCTAssertEqual(try fixture.store.loadSyncBase(), oldBase)
    }

    @MainActor func testColdPairPreferenceCannotResumeLearnerIOAfterWithdrawalAndReplay() async throws {
        let fixture = try ICloudFixture()
        await fixture.transport.setRecord(try existingConsentFixtureRecord(for: fixture.scope))
        defer { fixture.cleanup() }
        let key = "privateSyncConsentScopeID"
        let originalChoice = try XCTUnwrap(fixture.defaults.string(forKey: key))
        fixture.defaults.removeObject(forKey: key)
        let first = fixture.makeAccount()
        await first.attach(fixture.store)
        let optIn = try XCTUnwrap(first.setEnabled(true, from: first.syncPreferenceControl))
        await optIn.value
        await confirmExistingJoin(first)
        let firstIO = [await fixture.transport.loadAttempts, await fixture.transport.saveAttempts]
        XCTAssertEqual(firstIO, [1, 0], "Consent alone does not write an unchanged schema-4 record")
        first.setEnabled(false, from: first.syncPreferenceControl)
        let localProfile = fixture.store.scope
        let previousProfile = try fixture.profileBytes(localProfile)
        let previousBase = try XCTUnwrap(fixture.store.loadSyncBase())
        let previousRemote = await fixture.transport.record

        fixture.defaults.set(originalChoice, forKey: key)
        let reopenedStore = StudyStore(directory: fixture.root, defaults: fixture.defaults)
        let reopened = fixture.makeAccount()
        await reopened.attach(reopenedStore)
        XCTAssertEqual(reopenedStore.scope, "guest")
        XCTAssertTrue(reopened.canEnableSync)
        XCTAssertFalse(reopened.enabled)
        XCTAssertTrue(reopened.hasPreviousSyncChoice)
        let afterColdOpen = [await fixture.transport.loadAttempts, await fixture.transport.saveAttempts]
        XCTAssertEqual(afterColdOpen, firstIO, "A replayed pair preference is not cold-start consent")
        XCTAssertEqual(try fixture.profileBytes(localProfile), previousProfile)
        try reopenedStore.activate(localProfile)
        XCTAssertEqual(try reopenedStore.loadSyncBase(), previousBase)
        try reopenedStore.activate("guest")
        let afterRemote = await fixture.transport.record
        XCTAssertEqual(afterRemote, previousRemote)
        await reopened.refresh()
        await reopened.sync()
        let afterRefresh = [await fixture.transport.loadAttempts, await fixture.transport.saveAttempts]
        XCTAssertEqual(afterRefresh, firstIO)
        let fresh = try XCTUnwrap(reopened.setEnabled(true, from: reopened.syncPreferenceControl))
        await fresh.value
        await confirmExistingJoin(reopened)
        let afterFresh = [await fixture.transport.loadAttempts, await fixture.transport.saveAttempts]
        XCTAssertEqual(afterFresh, [2, 0])
        XCTAssertNil(fixture.defaults.object(forKey: key), "New consent is not written as an old-format permission")
    }

    @MainActor func testFailedLocalRemovalCannotAuthorizeSyncOnColdOpenOrAccountRecovery() async throws {
        let suite = "AtelierFailedConsentRemoval-\(UUID())"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(ConsentRemovalFailingDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let scope = CloudScope(iCloudAccountID: "test-icloud", storeID: AccountController.storeID)
        let key = "privateSyncConsentScopeID"
        let transport = FakePrivateStore()
        func makeAccount() -> AccountController {
            lifecycleController(transport,
                              defaults: defaults, notifications: NotificationCenter())
        }
        defaults.set(scope.id, forKey: key)
        defaults.refusesRemoval = true
        await transport.setICloud(.temporarilyUnavailable)
        let offlineStore = StudyStore(directory: root, defaults: defaults)
        let offline = makeAccount()
        await offline.attach(offlineStore)
        XCTAssertFalse(offline.enabled)
        XCTAssertFalse(offline.canEnableSync)
        XCTAssertTrue(offline.hasPreviousSyncChoice, "Local withdrawal remains available without iCloud")
        offline.setEnabled(false, from: offline.syncPreferenceControl)
        XCTAssertFalse(offline.enabled)
        XCTAssertTrue(offline.hasPreviousSyncChoice)
        XCTAssertEqual(defaults.string(forKey: key), scope.id, "The fixture refuses to remove the old value")
        XCTAssertTrue(offlineStore.syncMessage.contains("could not be removed"))

        await transport.setICloud(.available(accountID: "test-icloud"))
        await offline.refresh()
        let coldStore = StudyStore(directory: root, defaults: defaults)
        let cold = makeAccount()
        await cold.attach(coldStore)
        XCTAssertEqual(coldStore.scope, "guest")
        XCTAssertTrue(cold.canEnableSync)
        XCTAssertFalse(cold.enabled)
        XCTAssertTrue(cold.hasPreviousSyncChoice)
        let noIO = [await transport.loadAttempts, await transport.saveAttempts]
        XCTAssertEqual(noIO, [0, 0])
        defaults.refusesRemoval = false
        cold.setEnabled(false, from: cold.syncPreferenceControl)
        XCTAssertFalse(cold.hasPreviousSyncChoice)
        XCTAssertNil(defaults.object(forKey: key))
    }

    @MainActor func testTurnOffPreventsLearnerDispatchAfterHeldTransportAccountCheck() async throws {
        for beforeSave in [false, true] {
            let fixture = try ICloudFixture()
            await fixture.transport.setRecord(try existingConsentFixtureRecord(for: fixture.scope))
            defer { fixture.cleanup() }
            fixture.defaults.removeObject(forKey: "privateSyncConsentScopeID")
            let account = fixture.makeAccount()
            await account.attach(fixture.store)
            let optIn = try XCTUnwrap(account.setEnabled(true, from: account.syncPreferenceControl))
            await optIn.value
            await confirmExistingJoin(account)
            XCTAssertTrue(account.enabled)
            fixture.store.set("pref/theme", "dark")
            await fixture.transport.ignoreWriteCancellation()
            await fixture.transport.pauseAccountCheck(after: beforeSave ? 2 : 0)
            let inFlight = Task { await account.sync() }
            await fixture.transport.waitForPausedAccountCheck()
            let before = [await fixture.transport.loadAttempts, await fixture.transport.saveAttempts]
            account.setEnabled(false, from: account.syncPreferenceControl)
            await fixture.transport.resumeAccountCheck()
            await inFlight.value
            let after = [await fixture.transport.loadAttempts, await fixture.transport.saveAttempts]
            XCTAssertFalse(account.enabled)
            XCTAssertEqual(after, before, "A learner \(beforeSave ? "save" : "read") not yet dispatched must stay blocked after Turn Off")
        }
    }

    @MainActor func testDifferentICloudAccountDoesNotInheritConsentOnNotificationOrColdAttach() async throws {
        enum Path: CaseIterable { case notification, unavailableThenNotification, coldAttach }
        for path in Path.allCases {
            let f = try ICloudFixture()
            await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
            defer { f.cleanup() }
            let first = f.makeAccount()
            f.store.toggleRead(.text)
            let guest = try f.profileBytes("guest")
            await first.attach(f.store)
            await discoverAndJoin(first)
            XCTAssertTrue(first.enabled)
            f.store.set("pref/theme", "dark")
            let previousScope = f.store.scope
            let previous = try f.profileBytes(previousScope)
            let oldControl = first.syncPreferenceControl
            let loadsBefore = await f.transport.loadAttempts
            let savesBefore = await f.transport.saveAttempts
            if path == .unavailableThenNotification {
                await f.transport.setICloud(.temporarilyUnavailable)
                let delivered = await f.postICloudChange()
                XCTAssertEqual(delivered, 1)
                XCTAssertFalse(first.enabled, "An account notification ends the previous membership.")
                XCTAssertFalse(first.canEnableSync)
                XCTAssertEqual(f.store.scope, "guest")
            }

            let differentID = "synthetic-other-icloud"
            let different = CloudScope(iCloudAccountID: differentID, storeID: AccountController.storeID)
            await f.transport.setICloud(.available(accountID: differentID))
            let existing = try existingConsentFixtureRecord(for: different)
            await f.transport.setRecord(existing) // Synthetic fixture, not automatic record creation.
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
            XCTAssertEqual(store.scope, "guest")
            XCTAssertTrue(account.canEnableSync)
            XCTAssertFalse(account.enabled, "\(path) inherited the previous opt-in")
            XCTAssertNil(account.setEnabled(true, from: oldControl))
            await account.sync()
            let loadsAfter = await f.transport.loadAttempts
            let savesAfter = await f.transport.saveAttempts
            let beforeOptIn = await f.transport.record
            XCTAssertEqual([loadsAfter, savesAfter], [loadsBefore, savesBefore], "\(path) performed learner I/O for the new account")
            XCTAssertEqual(beforeOptIn, existing)
            XCTAssertEqual(try f.profileBytes("guest"), guest)
            XCTAssertEqual(try f.profileBytes(previousScope), previous)

            await discoverAndJoin(account)
            let fresh = await f.transport.record
            XCTAssertEqual(fresh?.revision.scopeID, different.id)
            XCTAssertNotEqual(store.scope, previousScope)
            XCTAssertNotEqual(store.scope, different.id)
            XCTAssertTrue(account.enabled)
        }
    }

    @MainActor func testLegacyUnboundOptInNeverAuthorizesTheFirstVerifiedICloudAccount() async throws {
        let suite = "AtelierUnboundConsent-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        defaults.set(true, forKey: "privateSyncEnabled")
        let scope = CloudScope(iCloudAccountID: "test-icloud", storeID: AccountController.storeID)
        let transport = FakePrivateStore()
        await transport.setRecord(try existingConsentFixtureRecord(for: scope))
        let store = StudyStore(directory: directory, defaults: defaults)
        let account = lifecycleController(transport,
                                        defaults: defaults, notifications: NotificationCenter())
        await account.attach(store)
        XCTAssertEqual(store.scope, "guest")
        XCTAssertTrue(account.canEnableSync)
        XCTAssertFalse(account.enabled)
        XCTAssertNil(defaults.object(forKey: "privateSyncEnabled"))
        XCTAssertNil(defaults.object(forKey: "privateSyncConsentScopeID"))
        let inheritedReads = await transport.loadAttempts
        let inheritedWrites = await transport.saveAttempts
        XCTAssertEqual([inheritedReads, inheritedWrites], [0, 0])
        await discoverAndJoin(account)
        XCTAssertNil(defaults.object(forKey: "privateSyncConsentScopeID"))
        let newReads = await transport.loadAttempts
        let newWrites = await transport.saveAttempts
        XCTAssertEqual([newReads, newWrites], [1, 0])
    }

    @MainActor func testSameICloudAccountResumesWithinCurrentSessionButColdAttachRequiresConsent() async throws {
        let f = try ICloudFixture()
        await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
        defer { f.cleanup() }
        let first = f.makeAccount()
        await first.attach(f.store)
        await discoverAndJoin(first)
        first.networkAvailabilityChanged(false)
        await f.transport.setICloud(.temporarilyUnavailable)
        await first.refresh()
        XCTAssertTrue(first.enabled)
        XCTAssertFalse(first.canEnableSync)
        let reads = await f.transport.loadAttempts
        let writes = await f.transport.saveAttempts
        await f.transport.setICloud(.available(accountID: "test-icloud"))
        await first.networkAvailabilityChanged(true)?.value
        XCTAssertTrue(first.enabled)
        XCTAssertTrue(first.ready)
        let afterRecovery = (await f.transport.loadAttempts, await f.transport.saveAttempts)
        XCTAssertEqual([afterRecovery.0, afterRecovery.1], [reads + 1, writes])
        let reopened = f.makeAccount()
        let store = StudyStore(directory: f.root, defaults: f.defaults)
        await reopened.attach(store)
        XCTAssertFalse(reopened.enabled)
        XCTAssertTrue(reopened.canEnableSync)
        XCTAssertEqual(store.scope, "guest")
        let afterReopen = (await f.transport.loadAttempts, await f.transport.saveAttempts)
        XCTAssertEqual([afterReopen.0, afterReopen.1], [afterRecovery.0, afterRecovery.1])
    }

    @MainActor func testRememberedSyncResumesOnlyTheVerifiedProfileAndLeavesEarlierWorkHeld() async throws {
        let f = try ICloudFixture()
        defer { f.cleanup() }
        let keychain = RelaunchKeychainFixture()
        await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
        f.store.set("pref/language", "zh")
        let guest = try f.profileBytes("guest")
        let first = keychain.controller(in: f)
        await first.attach(f.store)
        await discoverAndJoin(first)
        let profile = f.store.scope
        await first.setEnabled(false, from: first.syncPreferenceControl)?.value
        f.store.set("pref/rate", 0.75)
        await discoverAndJoin(first)
        XCTAssertNotNil(try f.store.appleRejoinHold())
        f.store.set("pref/theme", "dark")
        let cold = keychain.controller(in: f)
        let reopened = StudyStore(directory: f.root, defaults: f.defaults)
        await cold.attach(reopened)
        XCTAssertTrue(cold.enabled)
        XCTAssertEqual(reopened.scope, profile)
        XCTAssertEqual(try f.profileBytes("guest"), guest)
        let payload = try await f.transport.record.map { try CourseRecordPayload.decode($0.payload) }
        XCTAssertEqual(try payload?.get("pref/theme", as: String.self), "dark")
        XCTAssertNil(payload?.entries["pref/rate"])
        XCTAssertNil(payload?.entries["pref/language"])
        let held = try reopened.appleRejoinHold()
        XCTAssertTrue(held?.matching(reopened.replica).contains("pref/rate") == true)
    }

    @MainActor func testRememberedSyncWaitsForUnlockAndReconnectAndCanBeWithdrawnWhileLocked() async throws {
        for withdraw in [false, true] {
            let f = try ICloudFixture()
            defer { f.cleanup() }
            let keychain = RelaunchKeychainFixture()
            await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
            let first = keychain.controller(in: f)
            await first.attach(f.store)
            await discoverAndJoin(first)
            let profile = f.store.scope
            let reads = await f.transport.learnerFetches
            let writes = await f.transport.saveAttempts
            keychain.locked = true
            await f.transport.setICloud(.noAccount)
            let cold = keychain.controller(in: f)
            cold.networkAvailabilityChanged(false)
            let reopened = StudyStore(directory: f.root, defaults: f.defaults)
            await cold.attach(reopened)
            XCTAssertEqual(cold.relaunchStatus, .waiting)
            XCTAssertFalse(cold.enabled)
            XCTAssertEqual(reopened.scope, "guest")
            if withdraw { await cold.setEnabled(false, from: cold.syncPreferenceControl)?.value }
            keychain.locked = false
            await f.transport.setICloud(.temporarilyUnavailable)
            if withdraw {
                await cold.refresh()
            } else {
                let gate = keychain.holdRead()
                let retry = Task { await cold.checkICloudFromSettings() }
                await fulfillment(of: [gate.entered], timeout: 4)
                XCTAssertEqual(cold.relaunchStatus, .checking)
                XCTAssertFalse(cold.canCheckICloudFromSettings)
                await cold.checkICloudFromSettings()
                gate.release()
                await retry.value
            }
            XCTAssertEqual(cold.relaunchStatus, withdraw ? .none : .waiting)
            let pausedReads = await f.transport.learnerFetches
            let pausedWrites = await f.transport.saveAttempts
            XCTAssertEqual([pausedReads, pausedWrites], [reads, writes])
            await f.transport.setICloud(.available(accountID: "test-icloud"))
            if withdraw {
                let nextCold = keychain.controller(in: f)
                await nextCold.attach(StudyStore(directory: f.root, defaults: f.defaults))
                XCTAssertFalse(nextCold.enabled)
                let deniedReads = await f.transport.learnerFetches
                XCTAssertEqual(deniedReads, reads)
            } else {
                await cold.networkAvailabilityChanged(true)?.value
                XCTAssertTrue(cold.enabled)
                XCTAssertEqual(reopened.scope, profile)
            }
        }
    }

    @MainActor func testRememberedSyncRejectsMissingOrMismatchedAuthorityBeforeLearnerIO() async throws {
        enum Change: CaseIterable { case missingKey, copiedAnchor, newInstallation, replacedProfile, differentAccount, unconfirmedReset }
        for change in Change.allCases {
            let f = try ICloudFixture()
            defer { f.cleanup() }
            let keychain = RelaunchKeychainFixture()
            await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
            let first = keychain.controller(in: f)
            await first.attach(f.store)
            await discoverAndJoin(first)
            XCTAssertNotNil(keychain.data)
            switch change {
            case .missingKey: keychain.data = nil
            case .copiedAnchor:
                let anchor = f.root.appendingPathComponent("private-sync-relaunch-v1/anchor.json")
                try Data(contentsOf: anchor).write(to: anchor, options: .atomic)
            case .newInstallation: keychain.installation = "replacement-installation"
            case .replacedProfile:
                _ = try f.store.markSyncRelaunchProfile()
            case .differentAccount:
                await f.transport.setICloud(.available(accountID: "synthetic-other-icloud"))
            case .unconfirmedReset:
                try f.store.saveStudyResetState(.init(attemptedReset: .init(previousEpoch: f.store.epoch,
                                                                         epoch: UUID().uuidString, sequence: 1)))
            }
            let reads = await f.transport.learnerFetches
            let writes = await f.transport.saveAttempts
            let cold = keychain.controller(in: f)
            let reopened = StudyStore(directory: f.root, defaults: f.defaults)
            await cold.attach(reopened)
            XCTAssertFalse(cold.enabled, "\(change) must require a new explicit choice")
            XCTAssertEqual(reopened.scope, "guest")
            XCTAssertNil(keychain.data)
            let deniedReads = await f.transport.learnerFetches
            let deniedWrites = await f.transport.saveAttempts
            XCTAssertEqual([deniedReads, deniedWrites], [reads, writes])
        }
    }

    @MainActor func testRememberedSyncRejectsReplacementAndTurnOffDuringVerification() async throws {
        for withdraw in [false, true] {
            let f = try ICloudFixture()
            defer { f.cleanup() }
            let keychain = RelaunchKeychainFixture()
            await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
            let first = keychain.controller(in: f)
            await first.attach(f.store)
            await discoverAndJoin(first)
            f.store.set("pref/theme", "dark")
            let writes = await f.transport.saveAttempts
            let cold = keychain.controller(in: f)
            let reopened = StudyStore(directory: f.root, defaults: f.defaults)
            if withdraw {
                await f.transport.pauseAccountCheck(after: 1)
                let attach = Task { await cold.attach(reopened) }
                await f.transport.waitForPausedAccountCheck()
                await cold.setEnabled(false, from: cold.syncPreferenceControl)?.value
                await f.transport.resumeAccountCheck()
                await attach.value
            } else {
                await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
                await cold.attach(reopened)
            }
            XCTAssertFalse(cold.enabled)
            XCTAssertEqual(reopened.scope, "guest")
            XCTAssertNil(keychain.data)
            let deniedWrites = await f.transport.saveAttempts
            XCTAssertEqual(deniedWrites, writes)
        }
    }

    @MainActor func testRememberedSyncDoesNotTreatCancelledOrInterruptedOptInAsACommit() async throws {
        let f = try ICloudFixture()
        defer { f.cleanup() }
        let keychain = RelaunchKeychainFixture()
        await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
        let first = keychain.controller(in: f)
        await first.attach(f.store)
        await first.setEnabled(true, from: first.syncPreferenceControl)?.value
        first.cancelSyncSetup(try XCTUnwrap(first.syncSetupPresentation))
        XCTAssertNil(keychain.data)
        keychain.refuseInsertion = true
        await discoverAndJoin(first)
        XCTAssertTrue(first.enabled)
        XCTAssertEqual(first.relaunchStatus, .sessionOnly)
        XCTAssertNil(keychain.data)
        let reads = await f.transport.learnerFetches
        let cold = keychain.controller(in: f)
        let reopened = StudyStore(directory: f.root, defaults: f.defaults)
        await cold.attach(reopened)
        XCTAssertFalse(cold.enabled)
        XCTAssertEqual(reopened.scope, "guest")
        let deniedReads = await f.transport.learnerFetches
        XCTAssertEqual(deniedReads, reads)
    }

    @MainActor func testRememberedSyncReportsAndRetriesWithdrawalWhenBothStoresAreUnavailable() async throws {
        let f = try ICloudFixture()
        defer { f.cleanup() }
        let keychain = RelaunchKeychainFixture()
        await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
        let account = keychain.controller(in: f)
        await account.attach(f.store)
        await discoverAndJoin(account)
        let anchor = f.root.appendingPathComponent("private-sync-relaunch-v1/anchor.json")
        let displaced = f.root.appendingPathComponent("displaced-anchor.json")
        try FileManager.default.moveItem(at: anchor, to: displaced)
        try FileManager.default.createSymbolicLink(at: anchor, withDestinationURL: displaced)
        keychain.locked = true
        await account.setEnabled(false, from: account.syncPreferenceControl)?.value
        XCTAssertFalse(account.enabled)
        XCTAssertEqual(account.relaunchStatus, .withdrawalFailed)
        XCTAssertNotNil(keychain.data)
        try FileManager.default.removeItem(at: anchor)
        try FileManager.default.moveItem(at: displaced, to: anchor)
        keychain.locked = false
        await account.setEnabled(false, from: account.syncPreferenceControl)?.value
        XCTAssertEqual(account.relaunchStatus, .none)
        XCTAssertNil(keychain.data)
        let cold = keychain.controller(in: f)
        await cold.attach(StudyStore(directory: f.root, defaults: f.defaults))
        XCTAssertFalse(cold.enabled)
    }

    @MainActor func testRememberedSyncHeldCheckLeavesGuestEditsOpenAndRejectsDuplicateCheck() async throws {
        let f = try ICloudFixture()
        defer { f.cleanup() }
        let keychain = RelaunchKeychainFixture()
        await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
        let first = keychain.controller(in: f)
        await first.attach(f.store)
        await discoverAndJoin(first)
        let syncedProfile = f.store.scope
        let reopened = StudyStore(directory: f.root, defaults: f.defaults)
        let cold = keychain.controller(in: f)
        let gate = keychain.holdRead(after: 1)
        let attach = Task { await cold.attach(reopened) }
        await fulfillment(of: [gate.entered], timeout: 4)
        XCTAssertEqual(cold.relaunchStatus, .checking)
        XCTAssertTrue(cold.checkingAccounts)
        XCTAssertFalse(cold.canEnableSync)
        XCTAssertFalse(cold.canReviewRemoval)
        XCTAssertFalse(cold.canResetStudyLocally)
        let guestEpoch = reopened.epoch
        cold.resetStudyLocally(generation: reopened.generation, epoch: guestEpoch, from: cold.syncPreferenceControl)
        XCTAssertEqual(reopened.epoch, guestEpoch, "A saved profile check cannot redirect a local Reset to Guest")
        let reads = await f.transport.learnerFetches
        await cold.checkICloudFromSettings()
        let afterDuplicate = await f.transport.learnerFetches
        XCTAssertEqual(afterDuplicate, reads)
        reopened.set("pref/language", "zh")
        let guest = try f.profileBytes("guest")
        gate.release()
        await attach.value
        XCTAssertFalse(cold.enabled)
        XCTAssertEqual(cold.relaunchStatus, .guestChanged)
        XCTAssertEqual(reopened.scope, "guest")
        await cold.refresh()
        XCTAssertEqual(cold.relaunchStatus, .guestChanged)
        await cold.checkICloudFromSettings()
        XCTAssertTrue(cold.enabled)
        XCTAssertEqual(reopened.scope, syncedProfile)
        XCTAssertEqual(try f.profileBytes("guest"), guest)
        XCTAssertNotEqual(reopened.languagePreference, "zh")
    }

    @MainActor func testRememberedSyncDoesNotReplaceNewLocalExtraPractice() async throws {
        let f = try ICloudFixture()
        defer { f.cleanup() }
        let keychain = RelaunchKeychainFixture()
        await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
        let path = try XCTUnwrap(f.store.availablePaths.first { $0.id == "official:atelier-a1-extended/a1" })
        XCTAssertTrue(f.store.start(path: path, at: "original/a1-02", today: true))
        let first = keychain.controller(in: f)
        await first.attach(f.store)
        await discoverAndJoin(first)
        let syncedProfile = f.store.scope
        let reopened = StudyStore(directory: f.root, defaults: f.defaults)
        let assignment = try XCTUnwrap(reopened.assignment)
        let practice = try XCTUnwrap(reopened.laterWordPractice(in: assignment))
        let card = try XCTUnwrap(practice.next)
        let before = try f.profileBytes("guest")
        let edits = reopened.editGeneration
        let cold = keychain.controller(in: f)
        let gate = keychain.holdRead(after: 1)
        let attach = Task { await cold.attach(reopened) }
        await fulfillment(of: [gate.entered], timeout: 4)
        XCTAssertEqual(cold.relaunchStatus, .checking)
        let writes = await f.transport.saveAttempts
        reopened.reviewLaterWord(card.word.id, in: assignment)
        XCTAssertNil(reopened.error)
        XCTAssertNotEqual(reopened.editGeneration, edits)
        XCTAssertEqual(reopened.laterWordPractice(in: assignment)?.reviewedCount, 1)
        XCTAssertEqual(try f.profileBytes("guest"), before, "The review must not enter the guest replica")
        gate.release()
        await attach.value
        XCTAssertEqual(cold.relaunchStatus, .guestChanged)
        XCTAssertFalse(cold.enabled)
        XCTAssertEqual(reopened.scope, "guest")
        XCTAssertEqual(reopened.laterWordPractice(in: assignment)?.reviewedCount, 1)
        let afterWrites = await f.transport.saveAttempts
        XCTAssertEqual(afterWrites, writes)
        await cold.checkICloudFromSettings()
        XCTAssertEqual(reopened.scope, syncedProfile)
        let resumed = StudyStore(directory: f.root, defaults: f.defaults)
        XCTAssertEqual(resumed.laterWordPractice(in: try XCTUnwrap(resumed.assignment))?.reviewedCount, 1)
    }

    @MainActor func testRememberedSyncReopensSwitchedTodayWithExactNextChoiceAndHeldWork() async throws {
        let date = Date()
        let f = try ICloudFixture(now: { date })
        defer { f.cleanup() }
        let keychain = RelaunchKeychainFixture()
        await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
        let guestBefore = try f.profileBytes("guest")
        let first = keychain.controller(in: f)
        await first.attach(f.store)
        await discoverAndJoin(first)
        let scope = f.store.scope
        await first.setEnabled(false, from: first.syncPreferenceControl)?.value
        f.store.set("pref/rate", 0.75)
        let a = try XCTUnwrap(f.store.plan)
        let oldWord = try XCTUnwrap(a.words.first)
        XCTAssertTrue(f.store.review(oldWord))
        await discoverAndJoin(first)
        XCTAssertNotNil(try f.store.appleRejoinHold())

        let path = try XCTUnwrap(f.store.availablePaths.first { $0.id == "official:atelier-a1-extended/a1" })
        let bPath = try XCTUnwrap(f.store.availablePaths.first { $0.id == "official:atelier-a2-b1-extended/b1" })
        let next = try XCTUnwrap(f.store.availableLessons.first { $0.id == path.lessons.last })
        first.startNextLesson(from: try first.nextLessonStartControl(path: path, lesson: next, for: f.store), for: f.store)
        let context = f.store.nextLessonContext
        let originalPath = f.store.pathID
        let storeFile = f.root.appendingPathComponent("\(StudyStore.digest(scope)).json")
        let protectedCopy = f.root.appendingPathComponent("saved-profile-fixture.json")
        try FileManager.default.moveItem(at: storeFile, to: protectedCopy)
        try FileManager.default.createDirectory(at: storeFile, withIntermediateDirectories: false)
        let beforeFailure = f.store.replica.entries
        XCTAssertNil(f.store.changeStudyPath(bPath.id, timing: .today, from: context, expectedPath: originalPath))
        XCTAssertEqual(f.store.replica.entries, beforeFailure)
        XCTAssertEqual(f.store.plan, a)
        try FileManager.default.removeItem(at: storeFile)
        try FileManager.default.moveItem(at: protectedCopy, to: storeFile)
        f.store.error = nil

        XCTAssertEqual(f.store.changeStudyPath(bPath.id, timing: .today, from: context, expectedPath: originalPath), .today)
        let b = try XCTUnwrap(f.store.plan)
        let bWord = try XCTUnwrap(b.words.first)
        XCTAssertTrue(f.store.review(bWord))
        await first.sync()
        let nextChoices = try XCTUnwrap(f.store.appleNextChoices())
        XCTAssertEqual(nextChoices.options.map(\.id.lessonID), [next.id])
        let reopened = StudyStore(directory: f.root, defaults: f.defaults, now: { date })
        let cold = keychain.controller(in: f)
        await cold.attach(reopened)
        XCTAssertTrue(cold.enabled)
        XCTAssertEqual(reopened.scope, scope)
        XCTAssertEqual(reopened.plan, b)
        XCTAssertTrue(reopened.isReviewed(bWord))
        XCTAssertEqual(try reopened.appleNextChoices()?.observed, nextChoices.observed)
        XCTAssertTrue(try reopened.appleRejoinHold()?.matching(reopened.replica).contains("pref/rate") == true)
        let payload = try await f.transport.record.map { try CourseRecordPayload.decode($0.payload) }
        XCTAssertNil(payload?.entries["pref/rate"])
        XCTAssertEqual(try f.profileBytes("guest"), guestBefore)
        reopened.selectTodayPlan(reopened.todayChoice(for: a))
        XCTAssertEqual(reopened.plan, a)
        XCTAssertTrue(reopened.isReviewed(oldWord))
        XCTAssertEqual(try reopened.appleNextChoices()?.observed, nextChoices.observed)
    }

    @MainActor func testRememberedSyncHeldSaveCannotReviveConsentAfterTurnOff() async throws {
        let f = try ICloudFixture()
        defer { f.cleanup() }
        let keychain = RelaunchKeychainFixture()
        await f.transport.setRecord(try existingConsentFixtureRecord(for: f.scope))
        let account = keychain.controller(in: f)
        await account.attach(f.store)
        await account.setEnabled(true, from: account.syncPreferenceControl)?.value
        let gate = keychain.holdInsertion()
        let confirm = Task { await confirmExistingJoin(account) }
        await fulfillment(of: [gate.entered], timeout: 4)
        XCTAssertTrue(account.enabled)
        XCTAssertEqual(account.relaunchStatus, .saving)
        let writes = await f.transport.saveAttempts
        let withdrawal = account.setEnabled(false, from: account.syncPreferenceControl)
        XCTAssertFalse(account.enabled)
        XCTAssertEqual(account.relaunchStatus, .withdrawing)
        XCTAssertNil(account.setEnabled(false, from: account.syncPreferenceControl))
        gate.release()
        await confirm.value
        await withdrawal?.value
        XCTAssertEqual(account.relaunchStatus, .none)
        XCTAssertNil(keychain.data)
        let cold = keychain.controller(in: f)
        let reopened = StudyStore(directory: f.root, defaults: f.defaults)
        await cold.attach(reopened)
        XCTAssertEqual(reopened.scope, "guest")
        XCTAssertFalse(cold.enabled)
        let afterWithdrawal = await f.transport.saveAttempts
        XCTAssertEqual(afterWithdrawal, writes)
    }

    @MainActor func testLazyClientConfigurationFailureIsReportedWithoutStartingMonitor() async throws {
        let suite = "AtelierUnconfiguredClient-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory, defaults: defaults)
        let account = AccountController(configured: true, defaults: defaults, notifications: NotificationCenter(), clientFactory: {
            throw CloudFailure.notProvisioned
        }, networkUpdates: {
            XCTFail("A failed client factory must not start the monitor.")
            return AsyncStream { $0.finish() }
        })
        await account.attach(store)
        XCTAssertEqual(store.error, CloudFailure.notProvisioned.localizedDescription)
        await account.refresh()
        XCTAssertEqual(store.error, CloudFailure.notProvisioned.localizedDescription)
        XCTAssertFalse(account.enabled)
        XCTAssertFalse(account.canEnableSync)
        XCTAssertEqual(store.scope, "guest")
    }

    @MainActor func testCloudOffStartupUsesGuestStudyWithoutAccessingICloud() async throws {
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
        let account = AccountController(configured: false, notifications: notifications, dispatchAccountEvent: { _ in
            XCTFail("Cloud-off startup should not observe iCloud account changes")
        }, clientFactory: {
            XCTFail("Cloud-off must not construct an iCloud client")
            throw CloudFailure.notProvisioned
        }, networkUpdates: {
            XCTFail("Cloud-off must not start a network monitor")
            return AsyncStream { $0.finish() }
        })

        var guestReady = false
        await account.attach(store) { guestReady = true }
        await account.refresh()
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
        let (store, account, transport, _) = try await setup(directory, now: { now })
        await discoverAndJoin(account)
        let profile = store.scope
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
        XCTAssertEqual(store.scope, profile)
        XCTAssertTrue(store.syncMessage.contains("changes saved here"))
        XCTAssertTrue(store.syncMessage.contains("try Sync now later"))
        XCTAssertNil(store.error, "A known network interruption does not need a blocking alert")

        let attempts = await transport.saveAttempts
        XCTAssertEqual(attempts, attemptsBefore + 1, "A queued sync must not retry before the supplied delay")
        XCTAssertNil(account.networkAvailabilityChanged(true), "Reconnecting must not ignore the supplied retry delay")
        account.setEnabled(false, from: account.syncPreferenceControl)
        await discoverAndJoin(account)
        let afterFreshOptIn = await transport.saveAttempts
        XCTAssertEqual(afterFreshOptIn, attempts, "A fresh opt-in must still honor the server retry delay.")
        await account.refresh()
        let afterReconnect = await transport.saveAttempts
        XCTAssertEqual(afterReconnect, attempts)
        XCTAssertTrue(store.syncMessage.contains("try Sync now later"))
        now = now.advanced(by: .seconds(12))
        await account.refresh()
        let afterDelay = await transport.saveAttempts
        XCTAssertEqual(afterDelay, attempts, "Expiry must not release the older edit held at rejoin.")
        XCTAssertTrue(store.syncMessage.contains("earlier work"))
        XCTAssertEqual(store.theme, "dark")
        store.set("pref/language", "zh")
        await account.refresh()
        let record = await transport.record
        let wire = try CourseRecordPayload.decode(XCTUnwrap(record).payload)
        let afterFreshEdit = await transport.saveAttempts
        XCTAssertEqual(afterFreshEdit, attempts + 1)
        XCTAssertEqual(try wire.get("pref/language", as: String.self), "zh")
        XCTAssertNil(wire.entries["pref/theme"])
    }

    @MainActor func testWelcomeUsesLocalGuestEligibilityBeforeCloudAccountCheck() async throws {
        let suite = "AtelierWelcomeCheck-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "privateSyncEnabled")
        let store = StudyStore(directory: directory, defaults: defaults)
        let initialReplica = store.replica.entries
        let transport = FakePrivateStore()
        let account = lifecycleController(transport, defaults: defaults)
        var showedWelcome = false
        let failure = CloudFailure.recoverable(.accountCheck, retryAfter: nil)

        account.networkAvailabilityChanged(false)
        await transport.setAccountFailure(failure)
        await transport.pauseAccountCheck()
        let launch = Task { await account.attach(store) { showedWelcome = store.claimFirstLaunchWelcome() } }
        await transport.waitForPausedAccountCheck()
        XCTAssertTrue(showedWelcome)
        XCTAssertEqual(store.replica.entries, initialReplica)
        await transport.resumeAccountCheck()
        await launch.value
        XCTAssertEqual(store.error, failure.localizedDescription, "The welcome must not suppress a genuine account failure")
        XCTAssertEqual(store.replica.entries, initialReplica)
        XCTAssertNil(account.networkAvailabilityChanged(true), "A first launch without a verified scope must not auto-sync")
        XCTAssertFalse(account.ready)
        XCTAssertEqual(store.scope, "guest")
        let attempts = [await transport.loadAttempts, await transport.saveAttempts]
        XCTAssertEqual(attempts, [0, 0])
    }

    @MainActor func testPendingWriteUploadsOnReconnectBeforeReceiverForeground() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierReconnect-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
        let (sender, account, transport, _) = try await setup(root.appendingPathComponent("sender"))
        await discoverAndJoin(account)
        sender.set("pref/theme", "dark")
        await account.sync()
        let receiver = StudyStore(directory: root.appendingPathComponent("receiver"))
        let receivingAccount = lifecycleController(transport)
        await receivingAccount.attach(receiver)
        await discoverAndJoin(receivingAccount)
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
        await discoverAndJoin(account)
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
            let (store, account, transport, _) = try await setup(directory)
            await discoverAndJoin(account)
            let localProfile = store.scope
            account.networkAvailabilityChanged(false)
            await transport.failNextWrite(with: .recoverable(.network, retryAfter: nil))
            store.set("pref/theme", "dark")
            await account.sync()
            let attempts = await transport.saveAttempts

            await transport.setAccountFailure(.recoverable(.accountCheck, retryAfter: nil))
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
                try store.activate(localProfile)
            } else {
                XCTAssertEqual(finalAttempts, attempts + 1)
                XCTAssertTrue(account.ready)
                XCTAssertEqual(store.scope, localProfile)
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
        await discoverAndJoin(account)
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
        XCTAssertTrue(store.syncMessage.hasPrefix("Sync is off"))
        XCTAssertNil(store.error)
    }

    @MainActor func testReconnectRetryDoesNotWriteAfterPauseICloudSignOutAccountSwitchOrPermanentError() async throws {
        enum Scenario: CaseIterable { case pause, iCloudSignout, accountSwitch, permissionDenied }
        for scenario in Scenario.allCases {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierReconnect-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
            let (store, account, transport, _) = try await setup(directory)
            await discoverAndJoin(account)
            let localProfile = store.scope
            account.networkAvailabilityChanged(false)
            let failure = scenario == .permissionDenied ? CloudFailure.permissionDenied : .recoverable(.network, retryAfter: nil)
            await transport.failNextWrite(with: failure)
            store.set("pref/theme", "dark")
            await account.sync()
            let attempts = await transport.saveAttempts
            switch scenario {
            case .pause: account.setEnabled(false, from: account.syncPreferenceControl)
            case .iCloudSignout:
                await transport.setICloud(.noAccount)
                await account.refresh()
            case .accountSwitch: await transport.setICloud(.available(accountID: "other-synthetic-icloud"))
            case .permissionDenied: break
            }
            await account.networkAvailabilityChanged(true)?.value
            let finalAttempts = await transport.saveAttempts
            XCTAssertEqual(finalAttempts, attempts, "\(scenario) must not permit a retry write")
            switch scenario {
            case .pause:
                XCTAssertFalse(account.enabled)
                XCTAssertEqual(store.scope, localProfile)
            case .iCloudSignout:
                XCTAssertFalse(account.enabled)
                XCTAssertEqual(store.scope, "guest")
            case .accountSwitch:
                XCTAssertFalse(account.ready)
                XCTAssertEqual(store.scope, "guest")
                XCTAssertEqual(store.error, CloudFailure.accountChanged.localizedDescription)
            case .permissionDenied:
                XCTAssertEqual(store.error, failure.localizedDescription)
            }
            try store.activate(localProfile)
            XCTAssertEqual(store.theme, "dark", "\(scenario) must preserve the original profile's saved edit")
        }
    }

    @MainActor func testCurrentOfflineSwitchCanWithdrawActiveSync() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierOfflineWithdrawal-\(UUID().uuidString)")
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.set(previous, forKey: syncKey)
        }
        let (store, account, transport, scope) = try await setup(directory)
        await transport.setRecord(try existingConsentFixtureRecord(for: scope))
        await discoverAndJoin(account)
        store.toggleRead(.text)
        await account.sync()
        let localProfile = store.scope
        let profile = directory.appendingPathComponent("\(StudyStore.digest(localProfile)).json")
        let bytes = try Data(contentsOf: profile)
        let initialLoads = await transport.loadAttempts
        let initialSaves = await transport.saveAttempts
        XCTAssertEqual(initialSaves, 1)

        await transport.setICloud(.temporarilyUnavailable)
        await account.refresh()
        XCTAssertTrue(account.enabled)
        XCTAssertFalse(account.canEnableSync)
        XCTAssertEqual(store.scope, localProfile)
        XCTAssertNil(account.setEnabled(false, from: account.syncPreferenceControl))
        XCTAssertNil(UserDefaults.standard.object(forKey: syncKey))
        await transport.setICloud(.available(accountID: "test-icloud"))
        await account.refresh()
        XCTAssertFalse(account.enabled)
        XCTAssertTrue(account.canEnableSync)
        XCTAssertEqual(store.scope, localProfile)
        let finalLoads = await transport.loadAttempts
        let finalSaves = await transport.saveAttempts
        XCTAssertEqual(finalLoads, initialLoads)
        XCTAssertEqual(finalSaves, initialSaves)
        XCTAssertEqual(try Data(contentsOf: profile), bytes)
    }

    @MainActor func testEarlierOffControlWithdrawsSameDecisionWhileOffline() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDelayedOff-\(UUID().uuidString)")
        let syncKey = "privateSyncConsentScopeID"
        let previous = UserDefaults.standard.object(forKey: syncKey)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.set(previous, forKey: syncKey)
        }
        let (store, account, transport, scope) = try await setup(directory)
        await transport.setRecord(try existingConsentFixtureRecord(for: scope))
        await discoverAndJoin(account)
        let localProfile = store.scope
        store.toggleRead(.text)
        await account.sync()
        let oldControl = account.syncPreferenceControl
        let initialLoads = await transport.loadAttempts
        let initialSaves = await transport.saveAttempts
        XCTAssertEqual(initialSaves, 1)

        await transport.setICloud(.temporarilyUnavailable)
        await account.refresh()
        XCTAssertEqual(store.scope, localProfile)
        XCTAssertEqual(account.syncPreferenceControl, oldControl)
        XCTAssertTrue(account.enabled)
        XCTAssertNil(account.setEnabled(false, from: oldControl))
        XCTAssertNil(UserDefaults.standard.object(forKey: syncKey), "The displayed off action must still withdraw the same session decision.")
        await transport.setICloud(.available(accountID: "test-icloud"))
        await account.refresh()
        XCTAssertFalse(account.enabled)
        XCTAssertEqual(store.scope, localProfile)
        let preserved = StudyStore(directory: directory)
        try preserved.activate(localProfile)
        XCTAssertTrue(preserved.completed(.text))
        let afterRecoveryLoads = await transport.loadAttempts
        let afterRecoverySaves = await transport.saveAttempts
        XCTAssertEqual(afterRecoveryLoads, initialLoads)
        XCTAssertEqual(afterRecoverySaves, initialSaves)
        guard !account.enabled else { return }

        XCTAssertNil(account.setEnabled(true, from: oldControl))
        XCTAssertFalse(account.enabled, "The retired control cannot enable sync after revocation.")
        await discoverAndJoin(account)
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
        await discoverAndJoin(account)
        account.setEnabled(false, from: account.syncPreferenceControl)
        store.toggleRead(.text)
        let oldProfile = store.scope
        let originalFile = directory.appendingPathComponent("\(StudyStore.digest(oldProfile)).json")
        let originalBytes = try Data(contentsOf: originalFile)
        let displayedControl = account.syncPreferenceControl
        let newICloud = "different-synthetic-icloud"
        let other = CloudScope(iCloudAccountID: newICloud, storeID: AccountController.storeID)
        let existing = try existingConsentFixtureRecord(for: other)
        let readsBeforeChange = await transport.loadAttempts
        XCTAssertNotEqual(oldProfile, original.id)

        // Settings still shows A, but the next account verification will observe B.
        await transport.setRecord(existing)
        await transport.setICloud(.available(accountID: newICloud))
        await transport.pauseAccountCheck()
        XCTAssertEqual(store.scope, oldProfile)
        XCTAssertTrue(account.canEnableSync)
        let enable = try XCTUnwrap(account.setEnabled(true, from: displayedControl))
        await transport.waitForPausedAccountCheck()
        XCTAssertNotNil(pendingCancelID(account))
        await transport.resumeAccountCheck()
        await enable.value
        XCTAssertEqual(store.scope, "guest")
        XCTAssertFalse(account.ready)
        XCTAssertEqual(account.syncSettingsPresentation,
                       .preference(isOn: false, isAvailable: false, control: account.syncPreferenceControl))
        XCTAssertFalse(account.enabled, "An opt-in shown for A must not authorize B.")
        XCTAssertNil(UserDefaults.standard.object(forKey: syncKey))
        let changedLoads = await transport.loadAttempts
        let changedSaves = await transport.saveAttempts
        let afterVerification = await transport.record
        XCTAssertEqual(changedLoads, readsBeforeChange)
        XCTAssertEqual(changedSaves, 0)
        XCTAssertEqual(afterVerification, existing)
        XCTAssertEqual(try Data(contentsOf: originalFile), originalBytes)
        guard !account.enabled else { return }

        await account.refresh()
        await discoverAndJoin(account)
        XCTAssertTrue(account.enabled)
        let unchanged = await transport.record
        XCTAssertEqual(unchanged, existing)
        store.set("pref/theme", "light")
        await account.sync()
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
        let setup = try XCTUnwrap(account.syncSetupPresentation)
        XCTAssertNotNil(visibleCancel, "The request must be visible before the verification task runs.")
        await transport.waitForPausedAccountCheck()
        XCTAssertEqual(visibleCancel, pendingCancelID(account))
        XCTAssertFalse(account.enabled, "Opt-in must not take effect before verification.")
        XCTAssertNil(UserDefaults.standard.object(forKey: syncKey))
        account.cancelSyncSetup(setup)
        XCTAssertNil(account.syncSetupPresentation)
        XCTAssertEqual(account.syncSettingsPresentation,
                       .preference(isOn: false, isAvailable: true, control: account.syncPreferenceControl))
        await transport.resumeAccountCheck()
        await enable.value

        XCTAssertTrue(account.ready)
        XCTAssertEqual(store.scope, "guest")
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
        let scenarios: [(language: String, expectedError: String?)] = [
            ("en", failure.localizedDescription),
            ("zh", "Atelier 无权访问 iCloud 私有存储。"),
            ("en", nil)
        ]
        for (language, expectedError) in scenarios {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierPendingOutcome-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let (store, account, transport, scope) = try await setup(directory)
            store.set("pref/language", language)
            let fail = expectedError != nil
            await transport.setRecord(try existingConsentFixtureRecord(for: scope))
            await transport.setAccountFailure(fail ? failure : nil)
            await transport.pauseAccountCheck()
            guard case .preference(false, true, let control) = account.syncSettingsPresentation else {
                return XCTFail("The verified off display must offer opt-in.")
            }
            let enable = try XCTUnwrap(account.setEnabled(true, from: control))
            let setup = try XCTUnwrap(account.syncSetupPresentation)
            await transport.waitForPausedAccountCheck()
            let oldCancel = pendingCancelID(account)
            XCTAssertNotNil(oldCancel)
            XCTAssertFalse(account.enabled)
            await transport.resumeAccountCheck()
            await enable.value

            if let oldCancel { account.cancelSyncOptIn(oldCancel) }
            XCTAssertEqual(account.syncSettingsPresentation,
                           .preference(isOn: false, isAvailable: fail, control: account.syncPreferenceControl))
            XCTAssertEqual(account.learnerAction?.action, fail ? nil : .join)
            if fail {
                XCTAssertNil(account.syncSetupPresentation)
            } else {
                let join = try XCTUnwrap(account.learnerAction)
                XCTAssertTrue(account.canConfirmLearnerAction(join), "The current Join stays available")
                XCTAssertNil(account.setEnabled(true, from: account.syncPreferenceControl),
                             "Only a competing setup attempt is unavailable")
                let reviewing = try XCTUnwrap(account.syncSetupPresentation)
                XCTAssertEqual(reviewing.id, setup.id)
                XCTAssertEqual(reviewing.step, .confirmation(join))
                account.cancelSyncSetup(setup)
                XCTAssertEqual(account.syncSetupPresentation, reviewing)
                await confirmExistingJoin(account)
                XCTAssertNil(account.syncSetupPresentation)
            }
            XCTAssertEqual(account.enabled, !fail)
            XCTAssertNil(UserDefaults.standard.object(forKey: syncKey))
            XCTAssertEqual(store.error, expectedError, language)
            if let expectedError { XCTAssertEqual(store.syncMessage, expectedError, language) }
            let loads = await transport.loadAttempts
            let saves = await transport.saveAttempts
            XCTAssertEqual(loads, fail ? 0 : 1)
            XCTAssertEqual(saves, 0)
        }
    }

    @MainActor func testCompetingVerificationOrICloudSignOutRetiresOnlyItsOwnPendingControl() async throws {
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
            let originalSetup = try XCTUnwrap(account.syncSetupPresentation)
            await transport.waitForPausedAccountCheck()
            let staleCancel = pendingCancelID(account)
            XCTAssertNotNil(staleCancel)
            if signOut { await transport.setICloud(.noAccount) }
            await account.refresh()
            XCTAssertNil(account.syncSetupPresentation)
            XCTAssertEqual(account.syncSettingsPresentation,
                           .preference(isOn: false, isAvailable: !signOut, control: account.syncPreferenceControl))

            if !signOut {
                let later = account.setEnabled(true, from: account.syncPreferenceControl)
                XCTAssertNotNil(later)
                let currentCancel = pendingCancelID(account)
                let currentSetup = try XCTUnwrap(account.syncSetupPresentation)
                XCTAssertNotNil(currentCancel)
                XCTAssertNotEqual(currentCancel, staleCancel)
                if let staleCancel { account.cancelSyncOptIn(staleCancel) }
                account.cancelSyncSetup(originalSetup)
                XCTAssertEqual(pendingCancelID(account), currentCancel)
                XCTAssertEqual(account.syncSetupPresentation, currentSetup)
                await later?.value
                await confirmExistingJoin(account)
            }
            await transport.resumeAccountCheck()
            await original.value
            if let staleCancel { account.cancelSyncOptIn(staleCancel) }

            XCTAssertEqual(store.scope == "guest", signOut)
            if !signOut { XCTAssertNotEqual(store.scope, scope.id) }
            XCTAssertEqual(account.syncSettingsPresentation,
                           .preference(isOn: !signOut, isAvailable: !signOut, control: account.syncPreferenceControl))
            XCTAssertNil(UserDefaults.standard.object(forKey: syncKey))
            let reads = await transport.loadAttempts
            let saves = await transport.saveAttempts
            XCTAssertEqual([reads, saves], [signOut ? 0 : 1, 0])
        }
    }

    @MainActor private func pendingCancelID(_ account: AccountController) -> UUID? {
        guard case .verifying(let cancelID) = account.syncSettingsPresentation else { return nil }
        return cancelID
    }

    private func existingConsentFixtureRecord(for scope: CloudScope) throws -> VersionedRecord {
        lifecycleFixtureRecord(scope: scope)
    }

    @MainActor func testForegroundVerificationSupersedesLaunchWithoutAccountChangeAlert() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierAccountCheck-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID")
        let transport = FakePrivateStore()
        let client = AtelierCloudClient(store: transport)
        let store = StudyStore(directory: directory)
        let account = lifecycleController(transport, client: client)

        await transport.pauseAccountCheck()
        let launch = Task { await account.attach(store) }
        await transport.waitForPausedAccountCheck()
        await account.refresh()
        let verifiedScope = store.scope
        XCTAssertEqual(verifiedScope, "guest")
        XCTAssertTrue(account.ready)

        await transport.resumeAccountCheck()
        await launch.value
        XCTAssertNil(store.error)
        XCTAssertTrue(account.ready)
        XCTAssertEqual(account.iCloudStatus, "iCloud is available on this device")
        XCTAssertEqual(store.scope, verifiedScope)
    }

    @MainActor func testAccountNotificationStillIsolatesChangedScopeAndCurrentErrorsSurface() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierAccountCheck-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (store, account, transport, _) = try await setup(directory)
        await discoverAndJoin(account)
        let previousProfile = store.scope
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
        XCTAssertNotEqual(newScope, previousProfile)
        XCTAssertEqual(newScope, "guest")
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
        XCTAssertEqual(account.iCloudStatus, "Couldn’t check iCloud")
        XCTAssertEqual(store.scope, newScope)
        try store.activate(previousProfile)
        XCTAssertEqual(store.theme, "dark")
    }

    @MainActor func testSupersededSyncCannotInvalidateTheLatestVerification() async throws {
        for switchesAccount in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSyncAccount-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
            let (store, account, transport, oldScope) = try await setup(directory)
            await discoverAndJoin(account)
            let previousProfile = store.scope
            let initialWrites = await transport.saveCount()
            store.set("pref/theme", "light")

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
            XCTAssertEqual(verifiedScope == previousProfile, !switchesAccount)
            XCTAssertEqual(store.theme, switchesAccount ? "system" : "light")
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
                let newScope = CloudScope(iCloudAccountID: "new-synthetic-icloud", storeID: AccountController.storeID)
                await transport.setRecord(try existingConsentFixtureRecord(for: newScope))
                await discoverAndJoin(account)
                XCTAssertNotEqual(store.scope, previousProfile)
                XCTAssertNotEqual(store.scope, newScope.id)
                store.set("pref/theme", "light")
                await account.sync()
            }
            XCTAssertTrue(store.syncMessage.hasPrefix("Synced"))
            let finalWrites = await transport.saveCount()
            XCTAssertEqual(finalWrites, initialWrites + 1)
            let savedScope = await transport.record?.revision.scopeID
            XCTAssertEqual(savedScope, switchesAccount
                ? CloudScope(iCloudAccountID: "new-synthetic-icloud", storeID: AccountController.storeID).id
                : oldScope.id)

            await transport.setICloud(.available(accountID: "unverified-synthetic-icloud"))
            await account.sync()
            XCTAssertEqual(store.scope, "guest")
            XCTAssertFalse(account.ready)
            XCTAssertFalse(account.enabled)
            XCTAssertEqual(store.error, CloudFailure.accountChanged.localizedDescription)
            let writesAfterUnverifiedChange = await transport.saveCount()
            XCTAssertEqual(writesAfterUnverifiedChange, finalWrites)
        }
    }

    @MainActor private func setup(_ directory: URL, now: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now })
        async throws -> (StudyStore, AccountController, FakePrivateStore, CloudScope) {
        UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID")
        let transport = FakePrivateStore()
        let client = AtelierCloudClient(store: transport)
        let state = try await client.refreshAccount(storeID: AccountController.storeID)
        let scope = try XCTUnwrap(state.scope)
        let store = StudyStore(directory: directory)
        await transport.setRecord(try existingConsentFixtureRecord(for: scope))
        let account = lifecycleController(transport, client: client, now: now)
        await account.attach(store)
        XCTAssertEqual(store.scope, "guest")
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
        let (first, firstAccount, transport, _) = try await setup(root.appendingPathComponent("first"))
        await discoverAndJoin(firstAccount)
        let firstPlan = try XCTUnwrap(first.plan)
        let firstWord = firstPlan.words[0]
        let secondWord = firstPlan.words[1]
        first.set("pref/rate", 1.25)
        first.review(firstWord)
        await firstAccount.sync()

        let second = StudyStore(directory: root.appendingPathComponent("second"), defaults: secondDefaults)
        let client = AtelierCloudClient(store: transport)
        let secondAccount = lifecycleController(transport, client: client)
        await secondAccount.attach(second)
        XCTAssertEqual(second.scope, "guest")
        await discoverAndJoin(secondAccount)
        XCTAssertEqual(second.scope, first.scope)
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
        await discoverAndJoin(account)
        store.set("pref/theme", "dark")
        var remote = Replica()
        try remote.set("pref/language", "zh", device: UUID().uuidString)
        let serverRecord = await transport.record
        let active = try XCTUnwrap(serverRecord)
        await transport.setConflict(VersionedRecord(payload: try JSONEncoder().encode(remote), schemaVersion: CloudProjection.appleCourseSchema,
            revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("remote".utf8),
                                    generation: active.generation, version: active.recordVersion,
                                    serverVersion: fixtureServerVersion("remote", key: "learner", scope: scope))))
        await account.sync()
        XCTAssertEqual(store.theme, "dark")
        XCTAssertEqual(store.language, "zh")
        XCTAssertTrue(store.syncMessage.hasPrefix("Synced"))
        XCTAssertNotNil(try store.loadSyncBase())
        let count = await transport.saveCount()
        XCTAssertEqual(count, 2)
        let reloaded = StudyStore(directory: directory)
        try reloaded.activate(store.scope)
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
            let apple = try CloudProjection.AppleCatalog(curriculum: course, bundled: XCTUnwrap(store.bundledCourses))
            await transport.setRecord(try existingConsentFixtureRecord(for: scope))
            await discoverAndJoin(account)
            let priorBase = try XCTUnwrap(store.loadSyncBase())
            let initialAttempts = await transport.saveAttempts
            XCTAssertEqual(initialAttempts, 0)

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
                    let later = try CloudProjection.export(store.replica, curriculum: course, apple: apple)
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
            await discoverAndJoin(account)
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
        await discoverAndJoin(account)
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
        await discoverAndJoin(account)
        store.set("pref/theme", "dark")
        await transport.setRecord(nil)
        let before = await transport.saveCount()
        await account.sync()
        let after = await transport.saveCount()
        XCTAssertEqual(before, after)
        XCTAssertEqual(store.theme, "dark")
        XCTAssertTrue(store.syncMessage.hasPrefix("Not synced"))
        XCTAssertTrue(store.error?.contains("Nothing was merged or confirmed removed") == true)
    }
    @MainActor func testUnsupportedCloudSchemaIsNotOverwritten() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSyncTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removeObject(forKey: "privateSyncConsentScopeID") }
        let (store, account, transport, scope) = try await setup(directory)
        store.set("pref/theme", "dark")
        let unversioned = VersionedRecord(payload: try CourseRecordPayload.encode(Replica()), schemaVersion: CloudProjection.appleCourseSchema,
                                           revision: CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("unversioned".utf8)))
        for incompatible in (CloudProjection.readableSchemas + [99]).map({ lifecycleFixtureRecord(scope: scope, schema: $0) }) + [unversioned] {
            await transport.setRecord(incompatible)
            if account.enabled { await account.sync() }
            else { await discoverAndJoin(account) }
            let count = await transport.saveCount()
            let retained = await transport.record
            XCTAssertEqual(count, 0)
            XCTAssertEqual(retained, incompatible)
            XCTAssertNil(try store.loadSyncBase())
            XCTAssertFalse(store.usesAppleCourseRecord)
            XCTAssertEqual(store.theme, "dark")
            XCTAssertFalse(account.enabled)
            XCTAssertTrue(store.error?.contains("incompatible") == true)
            let reads = await transport.loadAttempts
            XCTAssertEqual(reads, 0, "Discovery must not admit an unversioned or unsupported record to ordinary sync.")
        }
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
        defaults.set(UUID().uuidString, forKey: "replicaDevice")
        UserDefaults.standard.removeObject(forKey: syncKey)

        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let transport = FakePrivateStore()
        func controller() -> AccountController {
            let client = AtelierCloudClient(store: transport)
            return lifecycleController(transport, client: client, defaults: defaults)
        }
        let store = StudyStore(directory: directory, defaults: defaults, now: { day })
        let scope = CloudScope(iCloudAccountID: "test-icloud", storeID: AccountController.storeID)
        let account = controller()
        await account.attach(store)
        XCTAssertTrue(account.ready)
        XCTAssertEqual(store.scope, "guest")
        var wire = Replica()
        let epoch = UUID().uuidString
        try wire.set("progress/epoch", epoch, device: UUID().uuidString)
        await transport.setRecord(lifecycleFixtureRecord(scope: scope, payload: try CourseRecordPayload.encode(wire)))
        await discoverAndJoin(account)
        XCTAssertEqual(store.epoch, epoch)
        let initialAttempts = await transport.saveAttempts
        XCTAssertEqual(initialAttempts, 0)
        let acknowledged = try XCTUnwrap(store.loadSyncBase())
        let remote = await transport.record

        let plan = try XCTUnwrap(store.plan)
        XCTAssertEqual(plan.pathID, "original/a1")
        store.review(try XCTUnwrap(plan.words.first))
        // Schema 4 keeps local positions off the wire. Corrupt its actual shared next-day reference instead.
        let next = try XCTUnwrap(store.curriculum?.lessons.first { $0.id == "original/a2-01" })
        let tomorrow = StudyPlanner.dateKey(day.addingTimeInterval(86_400))
        store.set("\(store.prefix)/apple-next/\(tomorrow)/\(store.device)",
                  CloudProjection.AppleNextLesson(pathID: plan.pathID, lessonID: next.id, revision: next.revision,
                                                 lessonFingerprint: try CloudProjection.publicFingerprint(next)))
        let entries = store.replica.entries
        let profile = directory.appendingPathComponent("\(StudyStore.digest(store.scope)).json")
        let bytes = try Data(contentsOf: profile)

        let reopened = StudyStore(directory: directory, defaults: defaults, now: { day })
        let resumed = controller()
        await resumed.attach(reopened)
        XCTAssertFalse(resumed.enabled, "Reloading the profile does not renew sync consent.")
        let readsBeforeReload = await transport.loadAttempts
        let retry = try XCTUnwrap(resumed.setEnabled(true, from: resumed.syncPreferenceControl))
        await retry.value
        await confirmExistingJoin(resumed)
        let readsAfterReload = await transport.loadAttempts
        let attemptsAfterReload = await transport.saveAttempts
        let remoteAfterReload = await transport.record
        XCTAssertTrue(resumed.ready)
        XCTAssertFalse(resumed.enabled, "Invalid local work cannot establish a safe rejoin boundary.")
        XCTAssertEqual(readsAfterReload, readsBeforeReload, "Preparation must stop before any learner-record request.")
        XCTAssertEqual(attemptsAfterReload, initialAttempts, "Rejected metadata must never reach the save transport.")
        XCTAssertEqual(remoteAfterReload, remote)
        XCTAssertEqual(reopened.syncMessage, ContentError.invalid.localizedDescription)
        XCTAssertEqual(reopened.error, ContentError.invalid.localizedDescription)
        XCTAssertFalse(reopened.syncing)
        XCTAssertEqual(reopened.plan, plan)
        XCTAssertEqual(reopened.replica.entries, entries)
        XCTAssertEqual(try Data(contentsOf: profile), bytes)
        XCTAssertEqual(try reopened.loadSyncBase(), acknowledged)
    }

    @MainActor func testSixPathNamespaceDoesNotReinterpretAnOlderAcknowledgedBase() async throws {
        struct LegacyBase: Encodable {
            let payload: Data
            let revision: CloudRevision
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierLegacyBase-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (store, account, transport, scope) = try await setup(directory)
        let current = await transport.record
        let active = try XCTUnwrap(current)
        let profile = AccountController.profileID(scopeID: scope.id, key: active.revision.key,
                                                   version: try XCTUnwrap(active.recordVersion), generation: try XCTUnwrap(active.generation))
        try store.activate(profile)
        let oldPayload = try JSONEncoder().encode(Replica())
        let oldRevision = CloudRevision(scopeID: scope.id, key: "learner", systemFields: Data("old-base".utf8))
        let original = try JSONEncoder().encode(LegacyBase(payload: oldPayload, revision: oldRevision))
        try store.saveSyncBase(original)
        store.set("pref/theme", "dark")
        let unchanged = store.replica.entries

        await discoverAndJoin(account)

        let operations = [await transport.loadAttempts, await transport.saveAttempts]
        XCTAssertEqual(operations, [0, 0])
        XCTAssertEqual(try store.loadSyncBase(), original)
        XCTAssertEqual(store.replica.entries, unchanged)
        XCTAssertFalse(store.usesAppleCourseRecord)
        XCTAssertTrue(store.error?.contains("unsupported") == true)
    }
}
