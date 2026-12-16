import CloudKit
import Foundation
import Testing
@testable import AtelierCloud

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current += seconds; lock.unlock() }
}

/// In-memory server that stores real `CKRecord`s and writes through the real codec. It ASSUMES these CloudKit behaviours,
/// each listed for live confirmation in the README:
/// - a save without a change tag creates only when no record exists; otherwise serverRecordChanged with the server record;
/// - a save with a change tag commits only if the tag is still current when the save commits;
/// - a tagged save to a missing record fails with unknownItem and never creates;
/// - only locally edited keys are written (`changedKeys()`), and a key edited to nil is removed;
/// - every save produces a new change tag that is never reused.
/// Apple documents the change tag, not the archived system-field bytes, as a record's version, so every revision this
/// server hands out has distinct archive bytes around the current tag, and the server compares only the tag.
actor MemoryCloudServer: LearnerRecordStore, PrivateCloudRecordStore {
    enum Fault: Equatable {
        case loseReply, hold, refuse, switchAccountAfterCommit, dropGenerationOnNormalSave, replaceGenerationOnNormalSave
        /// A conflicting normal save returns the server record whatever its generation (a store without the store fence).
        case rawNormalConflict
        /// A normal save that also changes, or drops, the stored record version (a server not keeping unedited keys).
        case replaceVersionOnNormalSave, dropVersionOnNormalSave
        /// A normal save commits but replies (or, on conflict, reports the server) with this lifecycle pair, bypassing the
        /// codec: what any `PrivateCloudRecordStore` could hand to the client.
        case scriptedNormalReply(generation: String?, version: String?)
        case scriptedNormalConflict(generation: String?, version: String?)
        case scriptedNormalLoad(generation: String?, version: String?)
        /// A normal save commits but its reply is the submitted revision itself, as if no new change tag were issued.
        case replyAtSubmittedVersion
    }
    /// The server ignores one edited key, or every nil removal: the assumed key semantics failing.
    enum KeyFault: Equatable { case ignoreEditedKey(String), ignoreRemovals }
    private enum HeldWrite: Sendable {
        case create(LearnerRecordChange, String, CloudScope)
        case update(LearnerRecordChange, LearnerRecordRevision, String, CloudScope)
    }
    private struct Stored { let record: CKRecord; var tag: String }

    private var records: [String: Stored] = [:]
    private var serial = 0
    private var reads = 0
    private var account: ICloudAccountState = .available(accountID: "icloud-a")
    private var fault: Fault?
    private var keyFault: KeyFault?
    private var beforeDispatch: (@Sendable () -> Void)?
    private var held: [HeldWrite] = []
    private(set) var creates = 0
    private(set) var dispatchedWrites = 0
    /// The archived system fields each normal save was conditioned on, as received.
    private(set) var dispatchedConditions: [Data] = []

    func set(account: ICloudAccountState) { self.account = account }
    func failNextWrite(_ fault: Fault) { self.fault = fault }
    func breakNextUpdate(_ fault: KeyFault) { keyFault = fault }
    /// Runs inside the next write after its preflight, just before the dispatch check (a slow account check).
    func runBeforeNextDispatch(_ action: @escaping @Sendable () -> Void) { beforeDispatch = action }

    /// Commits the admitted writes whose replies were lost, now, against the current record.
    @discardableResult
    func deliverHeld() -> [LearnerWriteResult] {
        let pending = held
        held = []
        return pending.map {
            switch $0 {
            case .create(let change, let key, let scope): performCreate(change, key, scope)
            case .update(let change, let revision, let key, let scope): performUpdate(change, revision, key, scope)
            }
        }
    }

    func deleteExternally(key: String, scope: CloudScope) { records[name(key, scope)] = nil }

    func image(key: String, scope: CloudScope) -> (values: [String: Data], tag: String)? {
        guard let stored = records[name(key, scope)] else { return nil }
        var values: [String: Data] = [:]
        for key in stored.record.allKeys() {
            values[key] = (try? NSKeyedArchiver.archivedData(withRootObject: stored.record[key] as Any, requiringSecureCoding: true)) ?? Data()
        }
        return (values, stored.tag)
    }

    func restoreImage(_ image: (values: [String: Data], tag: String), key: String, scope: CloudScope) {
        let record = CKRecord(recordType: CloudKitRecordStore.recordType, recordID: CloudRecordCodec.recordID(key: key, scope: scope))
        for (field, data) in image.values {
            record[field] = (try? NSKeyedUnarchiver.unarchivedObject(
                ofClasses: [NSString.self, NSNumber.self, NSData.self], from: data)) as? CKRecordValue
        }
        records[name(key, scope)] = Stored(record: record, tag: image.tag)
    }

    func keys(key: String, scope: CloudScope) -> [String] { records[name(key, scope)]?.record.allKeys().sorted() ?? [] }

    func describedValues(key: String, scope: CloudScope) -> [String] {
        guard let record = records[name(key, scope)]?.record else { return [] }
        return record.allKeys().map { key in
            if let data = record[key] as? Data { return key + "=" + String(decoding: data, as: UTF8.self) }
            return key + "=" + String(describing: record[key] as Any)
        }
    }

    func inject(field: String, value: CKRecordValue, key: String, scope: CloudScope) {
        guard var stored = records[name(key, scope)] else { return }
        stored.record[field] = value
        stored.tag = nextTag()
        records[name(key, scope)] = stored
    }

    // MARK: LearnerRecordStore

    func fetchLearnerRecord(key: String, scope: CloudScope) throws -> LearnerRecordSnapshot? {
        guard let stored = records[name(key, scope)] else { return nil }
        return snapshot(stored, key, scope)
    }

    func createLearnerRecord(_ change: LearnerRecordChange, key: String, scope: CloudScope) throws -> LearnerWriteResult {
        try dispatch(.create(change, key, scope), dispatchIf: { true }) { performCreate(change, key, scope) }
    }

    func updateLearnerRecord(_ change: LearnerRecordChange, revision: LearnerRecordRevision, key: String,
                             scope: CloudScope, dispatchIf: @escaping @Sendable () -> Bool) throws -> LearnerWriteResult {
        try dispatch(.update(change, revision, key, scope), dispatchIf: dispatchIf) { performUpdate(change, revision, key, scope) }
    }

    // MARK: PrivateCloudRecordStore (normal update-only sync)

    private var suspendAccountCheck = false
    private var suspendSaveAfterCommit = false
    private var suspendedWaiter: CheckedContinuation<Void, Never>?
    private var suspendedResume: CheckedContinuation<Void, Never>?

    /// The next account check (or the next normal save, after it commits) waits until `resumeSuspended()`.
    func suspendNextAccountCheck() { suspendAccountCheck = true }
    func suspendNextNormalSaveAfterCommit() { suspendSaveAfterCommit = true }
    private var suspendLoad = false
    func suspendNextNormalLoad() { suspendLoad = true }
    func waitUntilSuspended() async {
        if suspendedResume != nil { return }
        await withCheckedContinuation { suspendedWaiter = $0 }
    }
    func resumeSuspended() { suspendedResume?.resume(); suspendedResume = nil }
    private func suspendHere() async {
        await withCheckedContinuation { continuation in
            suspendedResume = continuation
            suspendedWaiter?.resume()
            suspendedWaiter = nil
        }
    }

    /// A record from before the lifecycle: payload and schema only.
    func seedLegacy(payload: Data, key: String, scope: CloudScope) {
        let record = CKRecord(recordType: CloudKitRecordStore.recordType, recordID: CloudRecordCodec.recordID(key: key, scope: scope))
        record[LearnerRecordField.payload] = payload as CKRecordValue
        record[LearnerRecordField.schemaVersion] = 4 as CKRecordValue
        records[name(key, scope)] = Stored(record: record, tag: nextTag())
    }

    func accountState() async -> ICloudAccountState {
        if suspendAccountCheck {
            suspendAccountCheck = false
            await suspendHere()
        }
        return account
    }

    func load(key: String, scope: CloudScope) async throws -> VersionedRecord? {
        if suspendLoad {
            suspendLoad = false
            await suspendHere()
        }
        guard let stored = records[name(key, scope)] else { return nil }
        if case .scriptedNormalLoad(let generation, let version)? = fault {
            fault = nil
            return VersionedRecord(payload: Data("server".utf8), schemaVersion: 4,
                                   revision: CloudRevision(scopeID: scope.id, key: key, systemFields: systemFields(stored),
                                                           generation: generation, version: version,
                                                           serverVersion: serverVersion(stored)))
        }
        return try versioned(stored, key, scope)
    }

    func save(payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
              revision: CloudRevision) async throws -> CloudSaveResult {
        dispatchedWrites += 1
        dispatchedConditions.append(revision.systemFields)
        guard var stored = records[name(key, scope)] else { return .conflict(server: nil) }
        guard Self.tag(of: revision.systemFields) == stored.tag else {
            if case .scriptedNormalConflict(let generation, let version)? = fault {
                fault = nil
                return .conflict(server: VersionedRecord(payload: Data("server".utf8), schemaVersion: 4,
                                                         revision: CloudRevision(scopeID: scope.id, key: key, systemFields: systemFields(stored),
                                                                                 generation: generation, version: version,
                                                                                 serverVersion: serverVersion(stored))))
            }
            if fault == .rawNormalConflict, let decoded = try? versioned(stored, key, scope) {
                fault = nil
                return .conflict(server: decoded)
            }
            // Mirrors CloudKitRecordStore.save's conflict handling.
            if let decoded = try? versioned(stored, key, scope), decoded.revision.sameLifecyclePair(as: revision) {
                return .conflict(server: decoded)
            }
            if stored.record[LearnerRecordField.version] is String { return .conflict(server: nil) }
            throw CloudFailure.malformedRecord
        }
        let local = CKRecord(recordType: CloudKitRecordStore.recordType, recordID: stored.record.recordID)
        local[LearnerRecordField.payload] = payload as CKRecordValue
        local[LearnerRecordField.schemaVersion] = schemaVersion as CKRecordValue
        for field in local.changedKeys() { stored.record[field] = local[field] }
        if fault == .dropGenerationOnNormalSave {
            fault = nil
            stored.record[LearnerRecordField.generation] = nil   // a server that didn't keep unedited keys
        }
        if fault == .replaceVersionOnNormalSave {
            fault = nil
            stored.record[LearnerRecordField.version] = LearnerRecordLifecycle.freshIdentifier() as CKRecordValue
        }
        if fault == .dropVersionOnNormalSave {
            fault = nil
            stored.record[LearnerRecordField.version] = nil
        }
        if fault == .replaceGenerationOnNormalSave {
            fault = nil
            let version = stored.record[LearnerRecordField.version] as? String ?? ""
            stored.record[LearnerRecordField.generation] = LearnerRecordLifecycle.freshGeneration(boundTo: version) as CKRecordValue
        }
        stored.tag = nextTag()
        records[name(key, scope)] = stored
        if suspendSaveAfterCommit {
            suspendSaveAfterCommit = false
            await suspendHere()
        }
        if fault == .replyAtSubmittedVersion {
            fault = nil
            return .saved(VersionedRecord(payload: payload, schemaVersion: schemaVersion, revision: revision))
        }
        if case .scriptedNormalReply(let generation, let version)? = fault {
            fault = nil
            return .saved(VersionedRecord(payload: payload, schemaVersion: schemaVersion,
                                          revision: CloudRevision(scopeID: scope.id, key: key, systemFields: systemFields(stored),
                                                                  generation: generation, version: version,
                                                                  serverVersion: serverVersion(stored))))
        }
        return .saved(try versioned(stored, key, scope))
    }

    // MARK: Semantics

    private func dispatch(_ write: HeldWrite, dispatchIf: () -> Bool,
                          _ perform: () -> LearnerWriteResult) throws -> LearnerWriteResult {
        let current = fault
        switch current {
        case .loseReply?, .hold?, .refuse?, .switchAccountAfterCommit?: fault = nil
        default: break
        }
        if current == .refuse { throw LearnerWriteError.notSent(.recoverable(.network, retryAfter: nil)) }
        beforeDispatch?()
        beforeDispatch = nil
        guard dispatchIf() else { throw LearnerWriteError.dispatchRefused }
        dispatchedWrites += 1
        switch current {
        case .hold:
            held.append(write)
            throw LearnerWriteError.uncertain(.recoverable(.network, retryAfter: nil))
        case .loseReply:
            _ = perform()
            throw LearnerWriteError.uncertain(.recoverable(.network, retryAfter: nil))
        case .switchAccountAfterCommit:
            let result = perform()
            account = .available(accountID: "icloud-b")
            return result
        default:
            return perform()
        }
    }

    private func performCreate(_ change: LearnerRecordChange, _ key: String, _ scope: CloudScope) -> LearnerWriteResult {
        if let stored = records[name(key, scope)] { return .conflict(snapshot(stored, key, scope)) }
        let record = CKRecord(recordType: CloudKitRecordStore.recordType, recordID: CloudRecordCodec.recordID(key: key, scope: scope))
        LearnerRecordCodec.apply(change, to: record)
        let stored = Stored(record: record, tag: nextTag())
        records[name(key, scope)] = stored
        creates += 1
        return .saved(snapshot(stored, key, scope))
    }

    private func performUpdate(_ change: LearnerRecordChange, _ revision: LearnerRecordRevision, _ key: String,
                               _ scope: CloudScope) -> LearnerWriteResult {
        guard var stored = records[name(key, scope)] else { return .missing }
        guard Self.tag(of: revision.systemFields) == stored.tag else { return .conflict(snapshot(stored, key, scope)) }
        let local = CKRecord(recordType: CloudKitRecordStore.recordType, recordID: stored.record.recordID)
        LearnerRecordCodec.apply(change, to: local)
        let ignoring = keyFault
        keyFault = nil
        for field in local.changedKeys() {
            if ignoring == .ignoreEditedKey(field) { continue }
            if ignoring == .ignoreRemovals, local[field] == nil { continue }
            stored.record[field] = local[field]
        }
        stored.tag = nextTag()
        records[name(key, scope)] = stored
        return .saved(snapshot(stored, key, scope))
    }

    private func snapshot(_ stored: Stored, _ key: String, _ scope: CloudScope) -> LearnerRecordSnapshot {
        LearnerRecordCodec.snapshot(fieldsOf: stored.record, systemFields: systemFields(stored), serverVersion: serverVersion(stored),
                                    key: key, scope: scope)
    }

    private func versioned(_ stored: Stored, _ key: String, _ scope: CloudScope) throws -> VersionedRecord {
        // Mirrors CloudRecordCodec.decode, including the strict shape for lifecycle records.
        guard let payload = stored.record[LearnerRecordField.payload] as? Data,
              let schema = stored.record[LearnerRecordField.schemaVersion] as? NSNumber, schema.intValue > 0,
              !LearnerRecordCodec.isLifecycleRecord(stored.record)
                || LearnerRecordCodec.isExactlyActive(stored.record, key: key, scope: scope) else {
            throw CloudFailure.malformedRecord
        }
        return VersionedRecord(payload: payload, schemaVersion: schema.intValue,
                               revision: CloudRevision(scopeID: scope.id, key: key, systemFields: systemFields(stored),
                                                       generation: stored.record[LearnerRecordField.generation] as? String,
                                                       version: stored.record[LearnerRecordField.version] as? String,
                                                       serverVersion: serverVersion(stored)))
    }

    private func name(_ key: String, _ scope: CloudScope) -> String {
        CloudRecordCodec.recordID(key: key, scope: scope).recordName
    }

    private func nextTag() -> String { serial += 1; return "tag-\(serial)" }

    /// Distinct bytes on every read of the same version; only the embedded tag is meaningful to the server.
    private func systemFields(_ stored: Stored) -> Data {
        reads += 1
        return Data("\(stored.tag)\u{0}read-\(reads)".utf8)
    }

    /// Through the production derivation, from the stored record's own type and ID and its current tag.
    private func serverVersion(_ stored: Stored) -> ServerRecordVersion? {
        CloudRecordCodec.serverVersion(of: stored.record, changeTag: stored.tag)
    }

    static func tag(of systemFields: Data) -> String { String(decoding: systemFields.prefix { $0 != 0 }, as: UTF8.self) }
}

/// One device: its own client (account verification) and lifecycle, on the shared server.
private struct Device {
    let client: AtelierCloudClient
    let lifecycle: LearnerRecordLifecycle
    let scope: CloudScope

    static func make(_ server: MemoryCloudServer, _ clock: TestClock) async throws -> Device {
        let client = AtelierCloudClient(store: server)
        let scope = try #require(try await client.refreshAccount(storeID: "atelier-device-icloud-v1").scope)
        return Device(client: client, lifecycle: LearnerRecordLifecycle(store: server, scopeVerifier: client,
                                                                        clock: { [clock] in clock.now }), scope: scope)
    }
}

private let key = "learner"
private let emptyLearner = Data(#"{"schema":4,"plans":[],"settings":{},"bookmarks":[]}"#.utf8)

// MARK: - Test oracle

/// Separate reads of one version carry different archive bytes, so oracles compare observations across reads by their
/// verified server version: the archived bytes are dropped; scope, key, present keys, server version and every field
/// must still match.
func stable(_ revision: LearnerRecordRevision) -> LearnerRecordRevision {
    LearnerRecordRevision(scopeID: revision.scopeID, key: revision.key, systemFields: Data(), presentKeys: revision.presentKeys,
                          serverVersion: revision.serverVersion)
}

func stable(_ blank: BlankLearnerRecord) -> BlankLearnerRecord {
    BlankLearnerRecord(version: blank.version, revision: stable(blank.revision))
}

func stable(_ active: ActiveLearnerRecord) -> ActiveLearnerRecord {
    ActiveLearnerRecord(version: active.version, generation: active.generation, schemaVersion: active.schemaVersion,
                        payload: active.payload, revision: stable(active.revision))
}

func stable(_ observation: LearnerRecordObservation) -> LearnerRecordObservation {
    switch observation {
    case .absent: .absent
    case .blank(let blank): .blank(stable(blank))
    case .active(let active): .active(stable(active))
    case .unrecognized(let revision): .unrecognized(stable(revision))
    }
}

func stable(_ outcome: PrepareOutcome) -> PrepareOutcome {
    switch outcome {
    case .prepared(let blank): .prepared(stable(blank))
    case .alreadyPresent(let observation): .alreadyPresent(stable(observation))
    case .notSent, .outcomeUnknown: outcome
    }
}

func stable(_ outcome: ActivationOutcome) -> ActivationOutcome {
    switch outcome {
    case .activated(let active, let membership): .activated(stable(active), membership)
    case .recordChanged(let observation): .recordChanged(stable(observation))
    case .notConfirmed(let observation): .notConfirmed(stable(observation))
    case .consentRefused, .recordMissing, .notSent, .outcomeUnknown: outcome
    }
}

func stable(_ resolution: ActivationResolution) -> ActivationResolution {
    switch resolution {
    case .activated(let active, let membership): .activated(stable(active), membership)
    case .notActivated(let observation): .notActivated(stable(observation))
    }
}

func stable(_ outcome: JoinOutcome) -> JoinOutcome {
    switch outcome {
    case .joined(let active, let membership): .joined(stable(active), membership)
    case .recordChanged(let observation): .recordChanged(stable(observation))
    case .consentRefused, .recordMissing: outcome
    }
}

func stable(_ outcome: ClearOutcome) -> ClearOutcome {
    switch outcome {
    case .cleared(let blank): .cleared(stable(blank))
    case .recordChanged(let observation): .recordChanged(stable(observation))
    case .notConfirmed(let observation): .notConfirmed(stable(observation))
    case .recordMissing, .notSent, .outcomeUnknown: outcome
    }
}

func stable(_ resolution: ClearResolution) -> ClearResolution {
    switch resolution {
    case .cleared(let observation): .cleared(stable(observation))
    case .notCleared(let observation): .notCleared(stable(observation))
    }
}

func stable(_ status: GenerationStatus) -> GenerationStatus {
    switch status {
    case .current(let active): .current(stable(active))
    case .ended(let observation): .ended(stable(observation))
    case .notProven(let observation): .notProven(stable(observation))
    }
}

private func observe(_ d: Device) async throws -> LearnerRecordObservation {
    try await d.lifecycle.observe(key: key, scope: d.scope)
}

private func blank(_ observation: LearnerRecordObservation, sourceLocation: SourceLocation = #_sourceLocation) throws -> BlankLearnerRecord {
    guard case .blank(let blank) = observation else {
        Issue.record("expected a blank record, got \(observation)", sourceLocation: sourceLocation)
        throw CloudFailure.malformedRecord
    }
    return blank
}

private func active(_ observation: LearnerRecordObservation, sourceLocation: SourceLocation = #_sourceLocation) throws -> ActiveLearnerRecord {
    guard case .active(let active) = observation else {
        Issue.record("expected an active record, got \(observation)", sourceLocation: sourceLocation)
        throw CloudFailure.malformedRecord
    }
    return active
}

/// Explicit preparation, fresh consent on the observed blank, activation with the empty initial state.
private func enroll(_ d: Device, prepare: Bool = true, clearFirst: Bool = false,
                    sourceLocation: SourceLocation = #_sourceLocation) async throws
    -> (ActiveLearnerRecord, LearnerSyncMembership) {
    if prepare, case .outcomeUnknown = await d.lifecycle.prepare(key: key, scope: d.scope) {
        Issue.record("prepare", sourceLocation: sourceLocation)
    }
    if clearFirst, case .outcomeUnknown = await d.lifecycle.clear(try await observe(d), scope: d.scope) {
        Issue.record("clear", sourceLocation: sourceLocation)
    }
    let observed = try blank(try await observe(d), sourceLocation: sourceLocation)
    let consent = try await d.lifecycle.grantConsent(to: .blank(observed), scope: d.scope)
    let outcome = await d.lifecycle.activate(observed, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: d.scope)
    guard case .activated(let record, let membership) = outcome else {
        Issue.record("activation: \(outcome)", sourceLocation: sourceLocation)
        throw CloudFailure.malformedRecord
    }
    await d.client.adopt(membership)
    return (record, membership)
}

// MARK: - Preparation and activation

@Test func explicitPreparationCreatesOnlyADataFreeVersionRecord() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock), b = try await Device.make(server, clock)
    guard case .prepared(let prepared) = await a.lifecycle.prepare(key: key, scope: a.scope) else {
        Issue.record("prepare"); return
    }
    #expect(await server.keys(key: key, scope: a.scope) == ["lifecycleFormat", "recordVersion"])
    #expect(LearnerRecordLifecycle.isIdentifier(prepared.version))
    #expect(stable(try await observe(b)) == stable(.blank(prepared)))
    // The blank is never empty progress for normal sync, and a second preparation writes nothing.
    await #expect(throws: CloudFailure.malformedRecord) { try await a.client.load(key: key, scope: a.scope) }
    #expect(stable(await b.lifecycle.prepare(key: key, scope: b.scope)) == stable(.alreadyPresent(.blank(prepared))))
    #expect(await server.creates == 1)
}

@Test func activationNeedsFreshConsentBoundToTheExactObservedBlank() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock), b = try await Device.make(server, clock)
    _ = await a.lifecycle.prepare(key: key, scope: a.scope)
    let first = try blank(try await observe(a))
    let consent = try await a.lifecycle.grantConsent(to: .blank(first), scope: a.scope)
    let writes = await server.dispatchedWrites
    // Expired, misdirected and wrong-purpose consent never reaches CloudKit.
    clock.advance(LearnerRecordLifecycle.defaultConsentLifetime)
    #expect(await a.lifecycle.activate(first, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope)
            == .consentRefused(.expired))
    let fresh = try await a.lifecycle.grantConsent(to: .blank(first), scope: a.scope)
    let otherAccount = LearnerSyncConsent(purpose: .activateBlank, scopeID: fresh.scopeID, iCloudAccountID: "icloud-other",
                                          key: key, version: fresh.version, generation: nil, revisionDigest: fresh.revisionDigest,
                                          grantedAt: fresh.grantedAt, expiresAt: fresh.expiresAt)
    #expect(await a.lifecycle.activate(first, consent: otherAccount, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope)
            == .consentRefused(.otherScope))
    let joinPurpose = LearnerSyncConsent(purpose: .joinGeneration, scopeID: fresh.scopeID, iCloudAccountID: fresh.iCloudAccountID,
                                         key: key, version: fresh.version, generation: nil, revisionDigest: fresh.revisionDigest,
                                         grantedAt: fresh.grantedAt, expiresAt: fresh.expiresAt)
    #expect(await a.lifecycle.activate(first, consent: joinPurpose, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope)
            == .consentRefused(.wrongPurpose))
    #expect(await server.dispatchedWrites == writes)
    // Another device removes (rotates) the blank: the consent names a version that no longer exists.
    guard case .cleared(let rotated) = await b.lifecycle.clear(.blank(first), scope: b.scope) else { Issue.record("clear"); return }
    #expect(rotated.version != first.version)
    #expect(await a.lifecycle.activate(rotated, consent: fresh, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope)
            == .consentRefused(.otherRecord))
    #expect(stable(await a.lifecycle.activate(first, consent: fresh, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope))
            == stable(.recordChanged(.blank(rotated))), "the old blank's consent is void")
    // Fresh consent on the current blank activates it, starting from exactly the empty initial state.
    let current = try await a.lifecycle.grantConsent(to: .blank(rotated), scope: a.scope)
    guard case .activated(let record, let membership) = await a.lifecycle.activate(
        rotated, consent: current, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope) else { Issue.record("activate"); return }
    #expect(record.payload == emptyLearner && record.schemaVersion == 4 && record.version == rotated.version)
    #expect(LearnerRecordLifecycle.isGeneration(record.generation, boundTo: record.version))
    #expect(membership.generation == record.generation && membership.covers(record.versionedRecord))
    #expect(await server.keys(key: key, scope: a.scope) == ["generation", "lifecycleFormat", "payload", "recordVersion", "schemaVersion"])
}

@Test func noSaveRetryOrRecoveryEverCreatesARecord() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock)
    let fabricated = CloudRevision(scopeID: a.scope.id, key: key, systemFields: Data("tag-0".utf8))
    #expect(try await a.client.save(payload: emptyLearner, schemaVersion: 4, key: key, scope: a.scope, revision: fabricated)
            == .conflict(server: nil))
    #expect(await a.lifecycle.clear(.absent, scope: a.scope) == .recordMissing)
    let (record, _) = try await enroll(a)
    await server.deleteExternally(key: key, scope: a.scope)
    #expect(try await a.client.save(payload: emptyLearner, schemaVersion: 4, key: key, scope: a.scope,
                                    revision: record.versionedRecord.revision) == .conflict(server: nil))
    #expect(await a.lifecycle.clear(.active(record), scope: a.scope) == .recordMissing)
    let staleBlank = BlankLearnerRecord(version: record.version, revision: record.revision)
    let consent = LearnerSyncConsent(purpose: .activateBlank, scopeID: a.scope.id, iCloudAccountID: a.scope.iCloudAccountID,
                                     key: key, version: record.version, generation: nil, revisionDigest: record.revision.digest,
                                     grantedAt: clock.now, expiresAt: clock.now.addingTimeInterval(60))
    #expect(await a.lifecycle.activate(staleBlank, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope)
            == .recordMissing)
    let pending = PendingActivation(scopeID: a.scope.id, key: key, version: record.version, generation: record.generation)
    #expect(try await a.lifecycle.resolve(pending, scope: a.scope) == .notActivated(.absent))
    #expect(try await observe(a) == .absent)
    #expect(await server.creates == 1, "only the one explicit preparation ever created the record")
}

// MARK: - Races, lost replies and stale writers

@Test func delayedSetupVersusRemoval() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock), b = try await Device.make(server, clock)
    // 1. A's admitted activation is delayed; B's removal of the blank commits first.
    _ = await a.lifecycle.prepare(key: key, scope: a.scope)
    let first = try blank(try await observe(a))
    let consent = try await a.lifecycle.grantConsent(to: .blank(first), scope: a.scope)
    await server.failNextWrite(.hold)
    guard case .outcomeUnknown(let pending) = await a.lifecycle.activate(
        first, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope) else { Issue.record("held"); return }
    guard case .cleared(let rotated) = await b.lifecycle.clear(.blank(first), scope: b.scope) else { Issue.record("clear"); return }
    let delivered = await server.deliverHeld()
    guard case .conflict = delivered.first else { Issue.record("the delayed activation must not commit: \(delivered)"); return }
    #expect(stable(try await observe(a)) == stable(.blank(rotated)))
    #expect(stable(try await a.lifecycle.resolve(pending, scope: a.scope)) == stable(.notActivated(.blank(rotated))))
    // 2. A's activation commits first; B's removal decision was based on the blank, so it erases nothing.
    let (replacement, _) = try await enroll(a, prepare: false)
    #expect(stable(await b.lifecycle.clear(.blank(rotated), scope: b.scope)) == stable(.recordChanged(.active(replacement))))
    #expect(stable(try await observe(b)) == stable(.active(replacement)))
    // 3. B's removal of that generation is delayed; A updates first; the delayed removal commits nothing.
    let base = replacement
    await server.failNextWrite(.hold)
    guard case .outcomeUnknown(let pendingClear) = await b.lifecycle.clear(.active(base), scope: b.scope) else {
        Issue.record("held clear"); return
    }
    guard case .saved(let updated) = try await a.client.save(
        payload: Data("progress".utf8), schemaVersion: 4, key: key, scope: a.scope, revision: base.versionedRecord.revision) else {
        Issue.record("update"); return
    }
    let late = await server.deliverHeld()
    guard case .conflict = late.first else { Issue.record("the delayed clear must not commit over a newer version"); return }
    guard case .notCleared(.active(let survivor)) = try await b.lifecycle.resolve(pendingClear, scope: b.scope) else {
        Issue.record("not cleared"); return
    }
    #expect(survivor.payload == updated.payload && survivor.generation == base.generation)
    // 4. A delayed preparation never overwrites an existing record.
    await server.failNextWrite(.hold)
    guard case .outcomeUnknown = await b.lifecycle.prepare(key: key, scope: b.scope) else { Issue.record("held prepare"); return }
    _ = await server.deliverHeld()
    #expect(stable(try await observe(a)) == stable(.active(survivor)))
}

@Test func aStaleOfflineSaveNeverReachesANewGenerationAndRejoiningNeedsFreshConsent() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock), d = try await Device.make(server, clock)
    let (g1, _) = try await enroll(a)
    let joinConsent = try await d.lifecycle.grantConsent(to: try await observe(d), scope: d.scope)
    guard case .joined(let joined, let membershipD) = try await d.lifecycle.join(consent: joinConsent, scope: d.scope) else {
        Issue.record("join"); return
    }
    #expect(stable(joined) == stable(g1))
    await d.client.adopt(membershipD)
    let offlineBase = g1.versionedRecord
    // While D is offline: A removes, and the person re-enrolls with fresh consent on A.
    guard case .cleared = await a.lifecycle.clear(.active(g1), scope: a.scope) else { Issue.record("clear"); return }
    let (g2, membershipA) = try await enroll(a, prepare: false)
    #expect(g2.generation != g1.generation && g2.payload == emptyLearner)
    // D reconnects: its stale save gets no merge base, and the new generation is untouched.
    #expect(try await d.client.save(payload: Data("old-offline-work".utf8), schemaVersion: 4, key: key, scope: d.scope,
                                    revision: offlineBase.revision) == .conflict(server: nil))
    #expect(stable(try await observe(d)) == stable(.active(g2)))
    #expect(stable(membershipD.status(in: try await observe(d))) == stable(.ended(.active(g2))))
    #expect(stable(try await d.lifecycle.join(consent: joinConsent, scope: d.scope)) == stable(.recordChanged(.active(g2))), "old consent")
    // D can't even load the new generation to merge its old local replica into it (the reviewed counterexample).
    await #expect(throws: CloudFailure.revisionMismatch) { try await d.client.load(key: key, scope: d.scope) }
    let loaded = try #require(try await a.client.load(key: key, scope: a.scope))
    #expect(!membershipD.covers(loaded) && membershipA.covers(loaded))
    // Within one generation an ordinary stale save still gets the server record to merge with.
    guard case .saved = try await a.client.save(payload: Data("a-1".utf8), schemaVersion: 4, key: key, scope: a.scope,
                                                revision: g2.versionedRecord.revision) else { Issue.record("a-1"); return }
    guard case .conflict(let serverRecord?) = try await a.client.save(payload: Data("a-stale".utf8), schemaVersion: 4, key: key,
                                                                      scope: a.scope, revision: g2.versionedRecord.revision) else {
        Issue.record("same-generation conflict"); return
    }
    #expect(serverRecord.generation == g2.generation && serverRecord.payload == Data("a-1".utf8))
    // Rejoining needs fresh consent for the new generation.
    let rejoin = try await d.lifecycle.grantConsent(to: try await observe(d), scope: d.scope)
    guard case .joined(_, let membershipD2) = try await d.lifecycle.join(consent: rejoin, scope: d.scope) else { Issue.record("rejoin"); return }
    #expect(membershipD2.generation == g2.generation)
    await d.client.adopt(membershipD2)
    let rejoined = try #require(try await d.client.load(key: key, scope: d.scope))
    #expect(membershipD2.covers(rejoined))
    // A device that never consented gets nothing from normal sync either.
    let never = try await Device.make(server, clock)
    await #expect(throws: CloudFailure.revisionMismatch) { try await never.client.load(key: key, scope: never.scope) }
    let seen = try active(try await observe(never))
    await #expect(throws: CloudFailure.revisionMismatch) {
        try await never.client.save(payload: Data("unconsented".utf8), schemaVersion: 4, key: key, scope: never.scope,
                                    revision: seen.versionedRecord.revision)
    }
    #expect(try active(try await observe(never)).payload == seen.payload)
}

@Test func lostRepliesAreSettledOnlyByPositiveEvidence() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock), b = try await Device.make(server, clock)
    await server.failNextWrite(.loseReply)
    guard case .outcomeUnknown(let pendingPrepare) = await a.lifecycle.prepare(key: key, scope: a.scope) else { Issue.record(); return }
    guard case .prepared(.blank(let prepared)) = try await a.lifecycle.resolve(pendingPrepare, scope: a.scope) else { Issue.record(); return }
    #expect(prepared.version == pendingPrepare.version)
    // An activation that committed but lost its reply is recovered by its own random generation.
    let consent = try await a.lifecycle.grantConsent(to: .blank(prepared), scope: a.scope)
    await server.failNextWrite(.loseReply)
    guard case .outcomeUnknown(let lostActivation) = await a.lifecycle.activate(
        prepared, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope) else { Issue.record(); return }
    guard case .activated(let record, _) = try await a.lifecycle.resolve(lostActivation, scope: a.scope) else { Issue.record(); return }
    #expect(record.generation == lostActivation.generation)
    // A removal whose reply was lost, then a re-enrollment elsewhere: the fresh version still proves the removal.
    await server.failNextWrite(.loseReply)
    guard case .outcomeUnknown(let lostClear) = await a.lifecycle.clear(.active(record), scope: a.scope) else { Issue.record(); return }
    let (replacement, _) = try await enroll(b, prepare: false)
    #expect(stable(try await a.lifecycle.resolve(lostClear, scope: a.scope)) == stable(.cleared(.active(replacement))))
    #expect(replacement.version == lostClear.version)
    // A lost removal is not settled by another device's removal: positive evidence is this request's own version.
    await server.failNextWrite(.hold)
    guard case .outcomeUnknown(let overtaken) = await a.lifecycle.clear(.active(replacement), scope: a.scope) else { Issue.record(); return }
    guard case .cleared(let byB) = await b.lifecycle.clear(.active(replacement), scope: b.scope) else { Issue.record(); return }
    _ = await server.deliverHeld()
    #expect(stable(try await a.lifecycle.resolve(overtaken, scope: a.scope)) == stable(.notCleared(.blank(byB))))
    let (replacement2, _) = try await enroll(b, prepare: false)
    // A dispatched removal that hasn't committed is not confirmed.
    await server.failNextWrite(.hold)
    guard case .outcomeUnknown(let heldClear) = await a.lifecycle.clear(.active(replacement2), scope: a.scope) else { Issue.record(); return }
    #expect(stable(try await a.lifecycle.resolve(heldClear, scope: a.scope)) == stable(.notCleared(.active(replacement2))))
    // Neither is an activation that never committed.
    let never = PendingActivation(scopeID: a.scope.id, key: key, version: replacement2.version,
                                  generation: LearnerRecordLifecycle.freshIdentifier())
    #expect(stable(try await a.lifecycle.resolve(never, scope: a.scope)) == stable(.notActivated(.active(replacement2))))
}

// MARK: - Removal

@Test func removalLeavesOnlyAFreshVersionAndReEnrollmentStartsEmpty() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock)
    let (g1, _) = try await enroll(a)
    guard case .saved = try await a.client.save(
        payload: Data(#"{"schema":4,"settings":{"theme":"MARK-SETTING"},"bookmarks":["MARK-BOOKMARK"],"epoch":"MARK-EPOCH"}"#.utf8),
        schemaVersion: 4, key: key, scope: a.scope, revision: g1.versionedRecord.revision) else { Issue.record(); return }
    // A field from an older or newer build: the record is unrecognized, and removal still clears it.
    await server.inject(field: "legacyEpoch", value: "MARK-LEGACY" as CKRecordValue, key: key, scope: a.scope)
    let before = try await observe(a)
    guard case .unrecognized = before else { Issue.record("unrecognized: \(before)"); return }
    guard case .cleared(let cleared) = await a.lifecycle.clear(before, scope: a.scope) else { Issue.record("clear"); return }
    #expect(await server.keys(key: key, scope: a.scope) == ["lifecycleFormat", "recordVersion"])
    #expect(cleared.version != g1.version && LearnerRecordLifecycle.isIdentifier(cleared.version))
    let residue = await server.describedValues(key: key, scope: a.scope).joined(separator: " ")
    for marker in ["MARK-", g1.generation, g1.version, "schema", "payload"] { #expect(!residue.contains(marker), "residue: \(marker)") }
    // Re-enrollment: fresh consent on the new version, a new generation, exactly the empty initial state.
    let (g2, _) = try await enroll(a, prepare: false)
    #expect(g2.generation != g1.generation && g2.version == cleared.version && g2.payload == emptyLearner)
    let after = await server.describedValues(key: key, scope: a.scope).joined(separator: " ")
    for marker in ["MARK-", g1.generation, g1.version] { #expect(!after.contains(marker), "carried over: \(marker)") }
}

@Test func externalICloudDeletionIsNotProofAndIsNeverRecreatedImplicitly() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock), d = try await Device.make(server, clock)
    let (g1, membershipA) = try await enroll(a)
    await server.deleteExternally(key: key, scope: a.scope)
    #expect(try await observe(d) == .absent)
    #expect(membershipA.status(in: .absent) == .notProven(.absent), "a read of absence cannot prove deletion")
    #expect(try await a.client.save(payload: Data("x".utf8), schemaVersion: 4, key: key, scope: a.scope,
                                    revision: g1.versionedRecord.revision) == .conflict(server: nil))
    #expect(await server.creates == 1)
    // Only an explicit preparation creates again: a new version; nothing from the old generation; old consent useless.
    guard case .prepared(let reprepared) = await d.lifecycle.prepare(key: key, scope: d.scope) else { Issue.record(); return }
    #expect(reprepared.version != g1.version)
    #expect(membershipA.status(in: .blank(reprepared)) == .ended(.blank(reprepared)))
    #expect(await server.keys(key: key, scope: a.scope) == ["lifecycleFormat", "recordVersion"])
}

@Test func aRolledBackRecordIsNeverTakenAsRemoval() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock)
    _ = await a.lifecycle.prepare(key: key, scope: a.scope)
    let preActivation = try #require(await server.image(key: key, scope: a.scope))
    let (_, membership) = try await enroll(a, prepare: false)
    await server.restoreImage(preActivation, key: key, scope: a.scope)
    let restored = try await observe(a)
    #expect(membership.status(in: restored) == .notProven(restored), "the same version without the generation is a rollback")
}

// MARK: - Accounts and the normal update path

@Test func accountChangesFenceTheLifecycle() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock)
    _ = await a.lifecycle.prepare(key: key, scope: a.scope)
    let observed = try blank(try await observe(a))
    let consent = try await a.lifecycle.grantConsent(to: .blank(observed), scope: a.scope)
    // The account changes after the activation commits: committed, but never acknowledged.
    await server.failNextWrite(.switchAccountAfterCommit)
    guard case .outcomeUnknown = await a.lifecycle.activate(observed, consent: consent, initialPayload: emptyLearner,
                                                            schemaVersion: 4, scope: a.scope) else { Issue.record(); return }
    // Before dispatch, an unavailable or different account sends nothing.
    let writes = await server.dispatchedWrites
    #expect(await a.lifecycle.prepare(key: key, scope: a.scope) == .notSent(.accountChanged))
    await server.set(account: .noAccount)
    #expect(await a.lifecycle.clear(.blank(observed), scope: a.scope) == .notSent(.iCloudUnavailable(.noAccount)))
    #expect(await server.dispatchedWrites == writes)
    await server.set(account: .available(accountID: "icloud-b"))
    let other = try #require(try await a.client.refreshAccount(storeID: "atelier-device-icloud-v1").scope)
    #expect(await a.lifecycle.activate(observed, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: other)
            == .consentRefused(.otherScope))
}

@Test func normalSavesStayUpdateOnlyAndKeepTheLifecycleFields() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock)
    let (g1, membership) = try await enroll(a)
    guard case .saved(let saved) = try await a.client.save(payload: Data("p".utf8), schemaVersion: 4, key: key, scope: a.scope,
                                                           revision: g1.versionedRecord.revision) else { Issue.record(); return }
    #expect(membership.covers(saved))
    #expect(await server.keys(key: key, scope: a.scope) == ["generation", "lifecycleFormat", "payload", "recordVersion", "schemaVersion"])
    let reread = try active(try await observe(a))
    #expect(reread.version == g1.version)
    // A removed record is no merge base: the conflict carries no server record.
    guard case .cleared = await a.lifecycle.clear(try await observe(a), scope: a.scope) else { Issue.record(); return }
    #expect(try await a.client.save(payload: Data("late".utf8), schemaVersion: 4, key: key, scope: a.scope,
                                    revision: saved.revision) == .conflict(server: nil))
    #expect(await server.creates == 1)
}

@Test func aSaveThatDidNotKeepTheGenerationIsNeverAcknowledged() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock)
    let (g1, _) = try await enroll(a)
    await server.failNextWrite(.dropGenerationOnNormalSave)
    await #expect(throws: CloudFailure.malformedRecord) {
        try await a.client.save(payload: Data("p".utf8), schemaVersion: 4, key: key, scope: a.scope,
                                revision: g1.versionedRecord.revision)
    }
    // A reply in the exact active shape but under another generation is not this save's acknowledgment either.
    let (g2, _) = try await enroll(a, prepare: false, clearFirst: true)
    await server.failNextWrite(.replaceGenerationOnNormalSave)
    await #expect(throws: CloudFailure.malformedRecord) {
        try await a.client.save(payload: Data("q".utf8), schemaVersion: 4, key: key, scope: a.scope,
                                revision: g2.versionedRecord.revision)
    }
}

@Test func aServerReplyThatIsNotExactlyTheWriteIsNeverAcknowledged() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock)
    _ = await a.lifecycle.prepare(key: key, scope: a.scope)
    let observed = try blank(try await observe(a))
    let consent = try await a.lifecycle.grantConsent(to: .blank(observed), scope: a.scope)
    // Activation whose payload the server didn't keep: committed something, but not this activation.
    await server.breakNextUpdate(.ignoreEditedKey(LearnerRecordField.payload))
    guard case .notConfirmed(let partial) = await a.lifecycle.activate(
        observed, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope) else {
        Issue.record("a partial activation must not be acknowledged"); return
    }
    guard case .unrecognized = partial else { Issue.record("\(partial)"); return }
    // A removal whose nil edits the server didn't apply is not confirmed: learner keys would remain.
    guard case .cleared = await a.lifecycle.clear(partial, scope: a.scope) else { Issue.record("reset to blank"); return }
    let (g1, membership) = try await enroll(a, prepare: false)
    await server.breakNextUpdate(.ignoreRemovals)
    // The old generation under the new version is bound to neither: unrecognized, so neither current nor removed.
    guard case .notConfirmed(let kept) = await a.lifecycle.clear(.active(g1), scope: a.scope),
          case .unrecognized = kept else { Issue.record("an incomplete removal must not be confirmed"); return }
    #expect(await server.keys(key: key, scope: a.scope).contains(LearnerRecordField.payload))
    #expect(membership.status(in: kept) == .notProven(kept), "neither current nor removed")
    // The same incomplete removal with a lost reply is not settled as cleared either.
    await server.breakNextUpdate(.ignoreRemovals)
    await server.failNextWrite(.loseReply)
    guard case .outcomeUnknown(let pending) = await a.lifecycle.clear(kept, scope: a.scope) else { Issue.record(); return }
    guard case .notCleared(.unrecognized) = try await a.lifecycle.resolve(pending, scope: a.scope) else {
        Issue.record("an incomplete removal must not resolve as cleared"); return
    }
}

@Test func theClientFenceStopsAnyStoreOfferingAnotherGenerationAsAMergeBase() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock), d = try await Device.make(server, clock)
    let (g1, _) = try await enroll(a)
    guard case .joined(_, let membershipD) = try await d.lifecycle.join(
        consent: try await d.lifecycle.grantConsent(to: .active(g1), scope: d.scope), scope: d.scope) else { Issue.record(); return }
    await d.client.adopt(membershipD)
    guard case .cleared = await a.lifecycle.clear(.active(g1), scope: a.scope) else { Issue.record(); return }
    _ = try await enroll(a, prepare: false)
    await server.failNextWrite(.rawNormalConflict)
    #expect(try await d.client.save(payload: Data("old".utf8), schemaVersion: 4, key: key, scope: d.scope,
                                    revision: g1.versionedRecord.revision) == .conflict(server: nil))
}

@Test func consentThatExpiresDuringThePreflightIsNeverDispatched() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock)
    _ = await a.lifecycle.prepare(key: key, scope: a.scope)
    let observed = try blank(try await observe(a))
    let consent = try await a.lifecycle.grantConsent(to: .blank(observed), scope: a.scope)
    clock.advance(LearnerRecordLifecycle.defaultConsentLifetime - 1)
    await server.runBeforeNextDispatch { [clock] in clock.advance(2) }   // a slow account check inside the store
    let writes = await server.dispatchedWrites
    #expect(await a.lifecycle.activate(observed, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope)
            == .consentRefused(.expired))
    #expect(await server.dispatchedWrites == writes)
    #expect(stable(try await observe(a)) == stable(.blank(observed)))
}

@Test func normalSyncRefusesALifecycleRecordOutsideTheExactActiveShape() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Device.make(server, clock)
    _ = try await enroll(a)
    await server.inject(field: "legacyEpoch", value: "old" as CKRecordValue, key: key, scope: a.scope)
    await #expect(throws: CloudFailure.malformedRecord) { try await a.client.load(key: key, scope: a.scope) }
    let observed = try await observe(a)
    guard case .unrecognized = observed else { Issue.record("\(observed)"); return }
    guard case .cleared = await a.lifecycle.clear(observed, scope: a.scope) else { Issue.record("removal still works"); return }
}

// MARK: - CKRecord codec

@Test func theRealAdapterRejectsAFabricatedRevisionBeforeDispatch() {
    // The in-memory server compares opaque bytes; the CloudKit adapter first restores them as CKRecord system fields.
    let revision = LearnerRecordRevision(scopeID: "s", key: key, systemFields: Data("tag-0".utf8), presentKeys: [])
    #expect(throws: CloudFailure.revisionMismatch) { try LearnerRecordCodec.restore(revision) }
}

@Test func aClearBuiltFromSystemFieldsEditsEveryRemovedKey() throws {
    let scope = CloudScope(iCloudAccountID: "icloud-a", storeID: "atelier-device-icloud-v1")
    let record = CKRecord(recordType: CloudKitRecordStore.recordType, recordID: CloudRecordCodec.recordID(key: key, scope: scope))
    LearnerRecordCodec.apply(LearnerRecordChange(format: 1, version: LearnerRecordLifecycle.freshIdentifier(),
                                                 generation: LearnerRecordLifecycle.freshIdentifier(), schemaVersion: 4,
                                                 payload: emptyLearner), to: record)
    record["legacyEpoch"] = "old" as CKRecordValue
    let revision = LearnerRecordRevision(scopeID: scope.id, key: key, systemFields: LearnerRecordCodec.systemFields(of: record),
                                         presentKeys: record.allKeys())
    let restored = try LearnerRecordCodec.restore(revision)
    #expect(restored.allKeys().isEmpty && restored.recordID == record.recordID)
    let version = LearnerRecordLifecycle.freshIdentifier()
    let removed = revision.presentKeys.filter { !LearnerRecordField.blankKeys.contains($0) }
    LearnerRecordCodec.apply(LearnerRecordChange(format: 1, version: version, removedKeys: removed), to: restored)
    #expect(Set(restored.changedKeys()) == Set(removed + ["lifecycleFormat", "recordVersion"]))
    #expect(restored.allKeys().sorted() == ["lifecycleFormat", "recordVersion"])
    #expect(restored[LearnerRecordField.version] as? String == version)
}

@Test func recordShapesAreClassifiedStrictly() throws {
    let scope = CloudScope(iCloudAccountID: "icloud-a", storeID: "atelier-device-icloud-v1")
    func classify(_ build: (CKRecord) -> Void) -> LearnerRecordObservation {
        let record = CKRecord(recordType: CloudKitRecordStore.recordType, recordID: CloudRecordCodec.recordID(key: key, scope: scope))
        build(record)
        return LearnerRecordLifecycle.classify(LearnerRecordCodec.snapshot(fieldsOf: record, systemFields: Data("t".utf8), key: key, scope: scope))
    }
    let version = LearnerRecordLifecycle.freshIdentifier()
    guard case .blank = classify({ $0["lifecycleFormat"] = 1 as CKRecordValue; $0["recordVersion"] = version as CKRecordValue }) else {
        Issue.record("blank"); return
    }
    let unrecognized: [(CKRecord) -> Void] = [
        { $0["lifecycleFormat"] = 1 as CKRecordValue; $0["recordVersion"] = 7 as CKRecordValue },               // wrong type
        { $0["lifecycleFormat"] = 2 as CKRecordValue; $0["recordVersion"] = version as CKRecordValue },         // newer format
        { $0["lifecycleFormat"] = 1 as CKRecordValue; $0["recordVersion"] = "not-random" as CKRecordValue },
        { $0["payload"] = emptyLearner as CKRecordValue; $0["schemaVersion"] = 4 as CKRecordValue },            // legacy
        { $0["lifecycleFormat"] = 1 as CKRecordValue; $0["recordVersion"] = version as CKRecordValue
          $0["payload"] = emptyLearner as CKRecordValue },                                                        // payload, no generation
    ]
    for build in unrecognized {
        guard case .unrecognized = classify(build) else { Issue.record("must be unrecognized"); continue }
    }
    // A server snapshot requires a change tag.
    let fresh = CKRecord(recordType: CloudKitRecordStore.recordType, recordID: CloudRecordCodec.recordID(key: key, scope: scope))
    #expect(throws: CloudFailure.malformedRecord) { try LearnerRecordCodec.snapshot(fresh, key: key, scope: scope) }
}
