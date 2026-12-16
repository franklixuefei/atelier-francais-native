import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import AtelierCloud

/// Revision identity: separate reads of one server version are the same version (Apple documents the change tag as the
/// version token, not the archived system-field bytes), while another tag, zone, owner, record type, account, key,
/// lifecycle pair or content never is. Conditional saves still send the original archived bytes.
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
        _ = await lifecycle.prepare(key: key, scope: scope)
        guard case .blank(let blank) = try await observe() else { throw CloudFailure.malformedRecord }
        let consent = try await lifecycle.grantConsent(to: .blank(blank), scope: scope)
        guard case .activated(let record, let membership) = await lifecycle.activate(
            blank, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: scope) else {
            throw CloudFailure.malformedRecord
        }
        await client.adopt(membership)
        return (record, membership)
    }

    func load() async throws -> VersionedRecord { try #require(try await client.load(key: key, scope: scope)) }

    func save(_ text: String, on revision: CloudRevision) async throws -> CloudSaveResult {
        try await client.save(payload: Data(text.utf8), schemaVersion: 4, key: key, scope: scope, revision: revision)
    }
}

/// The app's predecessor-digest pattern: SHA-256 of canonical JSON.
private func canonicalDigest<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return Data(SHA256.hash(data: try encoder.encode(value)))
}

private let testScope = CloudScope(iCloudAccountID: "icloud-a", storeID: "atelier-device-icloud-v1")

private func learnerRecord(recordType: String = CloudKitRecordStore.recordType,
                           recordID: CKRecord.ID = CloudRecordCodec.recordID(key: key, scope: testScope)) -> CKRecord {
    CKRecord(recordType: recordType, recordID: recordID)
}

// MARK: - Same version across reads

@Test func separateReadsOfOneVersionAreTheSameVersionAndSaveTheirOwnBytes() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock)
    _ = try await a.enroll()
    let first = try await a.load(), second = try await a.load()
    // The representation differs (as CloudKit may archive it differently); the version doesn't.
    #expect(first != second && first.revision != second.revision)
    #expect(first.revision.isSameVersion(as: second.revision) && first.isSameRecord(as: second))
    let identity = try #require(first.revision.identity)
    #expect(second.revision.identity == identity)
    #expect(try canonicalDigest(identity) == canonicalDigest(try #require(second.revision.identity)))
    #expect(try canonicalDigest(first.revision) != canonicalDigest(second.revision), "why a representation digest can't bind")
    // The conditional save is sent with the exact archived bytes of the revision it was given.
    guard case .saved(let saved) = try await a.save("x", on: first.revision) else { Issue.record("save"); return }
    #expect(await server.dispatchedConditions.last == first.revision.systemFields)
    #expect(!saved.revision.isSameVersion(as: first.revision) && !saved.revision.isSameVersion(as: second.revision))
    #expect(saved.isSameRecord(as: try await a.load()))
    // The superseded reads are a stale condition: the server refuses them.
    guard case .conflict(let current?) = try await a.save("y", on: second.revision) else { Issue.record("stale save"); return }
    #expect(current.isSameRecord(as: saved))
}

@Test func lifecycleAndNormalReadsOfOneVersionAgree() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock)
    _ = try await a.enroll()
    guard case .active(let offered) = try await a.observe(), case .active(let latest) = try await a.observe() else {
        Issue.record("observe"); return
    }
    // Peer Reset's offer against a later observation, joining or not.
    #expect(latest.versionedRecord.isSameRecord(as: offered.versionedRecord))
    #expect(try await a.load().isSameRecord(as: offered.versionedRecord))
    guard case .saved = try await a.save("advanced", on: offered.versionedRecord.revision) else { Issue.record("save"); return }
    guard case .active(let advanced) = try await a.observe() else { Issue.record("observe"); return }
    #expect(!advanced.versionedRecord.isSameRecord(as: offered.versionedRecord))
}

@Test func theProductionDecodersDeriveOneIdentityFromARealRecord() throws {
    let record = learnerRecord()
    let version = LearnerRecordLifecycle.freshIdentifier()
    LearnerRecordCodec.apply(LearnerRecordChange(format: 1, version: version,
                                                 generation: LearnerRecordLifecycle.freshGeneration(boundTo: version),
                                                 schemaVersion: 4, payload: emptyLearner), to: record)
    // Only the change tag is supplied: CloudKit sets it on server records and it can't be set offline.
    let normal = try CloudRecordCodec.decode(record, changeTag: "t7", key: key, scope: testScope)
    guard case .active(let active) = LearnerRecordLifecycle.classify(
        try LearnerRecordCodec.snapshot(record, changeTag: "t7", key: key, scope: testScope)) else {
        Issue.record("classify"); return
    }
    #expect(active.versionedRecord.isSameRecord(as: normal))
    let later = try CloudRecordCodec.decode(record, changeTag: "t8", key: key, scope: testScope)
    #expect(!later.revision.isSameVersion(as: normal.revision))
    for tag in [nil, "", String(repeating: "t", count: 1_025), "t\u{0}7", "t\n7"] as [String?] {
        #expect(throws: CloudFailure.malformedRecord) { try CloudRecordCodec.decode(record, changeTag: tag, key: key, scope: testScope) }
        #expect(throws: CloudFailure.malformedRecord) {
            try LearnerRecordCodec.snapshot(record, changeTag: tag, key: key, scope: testScope)
        }
    }
}

// MARK: - Distinct versions

@Test func serverVersionsCoverTheTagRecordTypeNameZoneAndOwner() throws {
    let base = try #require(CloudRecordCodec.serverVersion(of: learnerRecord(), changeTag: "t1"))
    #expect(CloudRecordCodec.serverVersion(of: learnerRecord(), changeTag: "t1") == base)
    let id = CloudRecordCodec.recordID(key: key, scope: testScope)
    let variants: [(String, CKRecord, String)] = [
        ("tag", learnerRecord(), "t2"),
        ("record type", learnerRecord(recordType: "OtherRecord"), "t1"),
        ("record name", learnerRecord(recordID: CKRecord.ID(recordName: id.recordName + "x")), "t1"),
        ("zone", learnerRecord(recordID: CKRecord.ID(recordName: id.recordName, zoneID: CKRecordZone.ID(
            zoneName: "OtherZone", ownerName: CKCurrentUserDefaultName))), "t1"),
        ("owner", learnerRecord(recordID: CKRecord.ID(recordName: id.recordName, zoneID: CKRecordZone.ID(
            zoneName: CKRecordZone.ID.defaultZoneName, ownerName: "_otherOwner"))), "t1")
    ]
    for (name, record, tag) in variants {
        #expect(CloudRecordCodec.serverVersion(of: record, changeTag: tag) != base, "\(name)")
    }
    // The decoders accept only the scope's own record ID and type, so another zone, owner or type never decodes.
    for (name, record, _) in variants.dropFirst() {
        #expect(throws: CloudFailure.malformedRecord, "\(name)") {
            try LearnerRecordCodec.snapshot(record, changeTag: "t1", key: key, scope: testScope)
        }
    }
    for tag in [nil, "", String(repeating: "t", count: 1_025), "t\u{7f}"] as [String?] {
        #expect(CloudRecordCodec.serverVersion(of: learnerRecord(), changeTag: tag) == nil)
    }
}

@Test func anotherAccountKeyLifecyclePairOrContentIsNeverTheSameRecord() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock)
    _ = try await a.enroll()
    let read = try await a.load()
    let r = read.revision
    func copy(scopeID: String? = nil, key: String? = nil, generation: String?? = .none, version: String?? = .none) -> CloudRevision {
        CloudRevision(scopeID: scopeID ?? r.scopeID, key: key ?? r.key, systemFields: r.systemFields,
                      generation: generation ?? r.generation, version: version ?? r.version, serverVersion: r.serverVersion)
    }
    #expect(copy().isSameVersion(as: r), "control: every component equal")
    let otherAccount = CloudScope(iCloudAccountID: "icloud-b", storeID: "atelier-device-icloud-v1")
    let otherStore = CloudScope(iCloudAccountID: "icloud-a", storeID: "another-store")
    let fresh = LearnerRecordLifecycle.freshIdentifier()
    let distinct: [(String, CloudRevision)] = [
        ("account", copy(scopeID: otherAccount.id)), ("store", copy(scopeID: otherStore.id)), ("key", copy(key: "other")),
        ("generation", copy(generation: .some(LearnerRecordLifecycle.freshGeneration(boundTo: r.version ?? "")))),
        ("version", copy(version: .some(fresh))), ("no generation", copy(generation: .some(nil))),
        ("no pair", copy(generation: .some(nil), version: .some(nil)))
    ]
    for (name, revision) in distinct {
        #expect(!revision.isSameVersion(as: r) && revision.identity != r.identity, "\(name)")
        let sameContent = VersionedRecord(payload: read.payload, schemaVersion: read.schemaVersion, revision: revision)
        #expect(!sameContent.isSameRecord(as: read), "\(name): equal content under another identity")
    }
    // Same version, different content: the version matches, the record doesn't.
    let otherPayload = VersionedRecord(payload: Data("other".utf8), schemaVersion: read.schemaVersion, revision: r)
    let otherSchema = VersionedRecord(payload: read.payload, schemaVersion: read.schemaVersion + 1, revision: r)
    #expect(otherPayload.revision.isSameVersion(as: r) && !otherPayload.isSameRecord(as: read))
    #expect(!otherSchema.isSameRecord(as: read))
}

// MARK: - Legacy, malformed and absent versions

private struct F9832aacRevision: Encodable {
    let scopeID: String
    let key: String
    let systemFields: Data
    let generation: String?
    let version: String?
}

@Test func revisionsWithoutAServerVersionDecodeAndSaveButNeverMatch() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock)
    await server.seedLegacy(payload: Data("legacy".utf8), key: key, scope: a.scope)
    let read = try await a.load()
    #expect(read.revision.identity != nil)
    // A base persisted by f9832aac has no server version: it decodes, has no identity, matches nothing.
    let old = try JSONEncoder().encode(F9832aacRevision(scopeID: read.revision.scopeID, key: key,
                                                        systemFields: read.revision.systemFields, generation: nil, version: nil))
    let legacy = try JSONDecoder().decode(CloudRevision.self, from: old)
    #expect(legacy.identity == nil && !legacy.isSameVersion(as: legacy) && !legacy.isSameVersion(as: read.revision))
    let legacyRecord = VersionedRecord(payload: read.payload, schemaVersion: read.schemaVersion, revision: legacy)
    #expect(!legacyRecord.isSameRecord(as: legacyRecord) && !legacyRecord.isSameRecord(as: read))
    // It can still be the condition of an update, under its own tag.
    guard case .saved(let saved) = try await a.save("next", on: legacy) else { Issue.record("legacy save"); return }
    #expect(await server.dispatchedConditions.last == legacy.systemFields && saved.revision.identity != nil)
    // A current revision round-trips with its identity; a corrupted one doesn't decode.
    let encoded = try JSONEncoder().encode(saved.revision)
    let decoded = try JSONDecoder().decode(CloudRevision.self, from: encoded)
    #expect(decoded == saved.revision && decoded.isSameVersion(as: saved.revision))
    var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let stored = try #require(object["serverVersion"] as? String)
    #expect(stored.count == 64 && !stored.contains("tag-"), "a digest, not the raw tag")
    object["serverVersion"] = "zz"
    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(CloudRevision.self, from: try JSONSerialization.data(withJSONObject: object))
    }
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(CloudRevisionIdentity.self, from: Data(#""zz""#.utf8)) }
}

@Test func aLegacyRevisionGainsNoLifecycleAuthority() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock)
    _ = try await a.enroll()
    let read = try await a.load()
    let old = try JSONEncoder().encode(F9832aacRevision(scopeID: read.revision.scopeID, key: key,
                                                        systemFields: read.revision.systemFields,
                                                        generation: read.revision.generation, version: read.revision.version))
    let legacy = try JSONDecoder().decode(CloudRevision.self, from: old)
    let unversioned = try JSONDecoder().decode(CloudRevision.self, from: try JSONEncoder().encode(F9832aacRevision(
        scopeID: read.revision.scopeID, key: key, systemFields: read.revision.systemFields, generation: nil, version: nil)))
    let writes = await server.dispatchedWrites
    // Under the adopted membership, an unversioned legacy revision is refused before dispatch, as before.
    await #expect(throws: CloudSaveNotDispatched.self) {
        try await a.client.saveReportingDispatch(payload: Data("x".utf8), schemaVersion: 4, key: key, scope: a.scope,
                                                 revision: unversioned)
    }
    #expect(await server.dispatchedWrites == writes)
    // A legacy revision with the exact pair still updates (the server enforces its tag) but is never a "same" match.
    #expect(!legacy.isSameVersion(as: read.revision))
    guard case .saved = try await a.save("x", on: legacy) else { Issue.record("save"); return }
}

@Test func consentBindsTheServerVersionNotTheArchivedBytes() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock), b = try await Peer.make(server, clock)
    _ = await a.lifecycle.prepare(key: key, scope: a.scope)
    guard case .blank(let shown) = try await a.observe() else { Issue.record("observe"); return }
    let consent = try await a.lifecycle.grantConsent(to: .blank(shown), scope: a.scope)
    // The same blank version, read again with different bytes, is what the person consented to.
    guard case .blank(let reread) = try await a.observe() else { Issue.record("observe"); return }
    #expect(reread.revision != shown.revision)
    // Another device saves the blank unchanged: same fields and version, new change tag. That is another version.
    await server.inject(field: LearnerRecordField.version, value: shown.version as CKRecordValue, key: key, scope: b.scope)
    guard case .blank(let retagged) = try await b.observe() else { Issue.record("observe"); return }
    #expect(retagged.version == shown.version)
    let writes = await server.dispatchedWrites
    #expect(await a.lifecycle.activate(retagged, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope)
            == .consentRefused(.otherRecord))
    #expect(await server.dispatchedWrites == writes)
    // The consented version itself is stale on the server: refused by CloudKit, nothing written.
    guard case .recordChanged = await a.lifecycle.activate(reread, consent: consent, initialPayload: emptyLearner,
                                                           schemaVersion: 4, scope: a.scope) else { Issue.record("stale"); return }
    #expect(await server.keys(key: key, scope: a.scope) == ["lifecycleFormat", "recordVersion"])
    // Fresh consent on the current version, then a re-read of that version, activates.
    let current = try await a.lifecycle.grantConsent(to: .blank(retagged), scope: a.scope)
    guard case .blank(let again) = try await a.observe() else { Issue.record("observe"); return }
    guard case .activated = await a.lifecycle.activate(again, consent: current, initialPayload: emptyLearner, schemaVersion: 4,
                                                       scope: a.scope) else { Issue.record("activate"); return }
}

@Test func aBlankWithoutAServerVersionBindsOnlyItsExactBytes() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock)
    _ = await a.lifecycle.prepare(key: key, scope: a.scope)
    guard case .blank(let first) = try await a.observe(), case .blank(let second) = try await a.observe() else {
        Issue.record("observe"); return
    }
    // As another LearnerRecordStore (or an older persisted observation) would hand them out: no verified server version.
    func unverified(_ blank: BlankLearnerRecord) -> BlankLearnerRecord {
        let r = blank.revision
        return BlankLearnerRecord(version: blank.version, revision: LearnerRecordRevision(
            scopeID: r.scopeID, key: r.key, systemFields: r.systemFields, presentKeys: r.presentKeys))
    }
    let u1 = unverified(first), u2 = unverified(second)
    func activate(_ blank: BlankLearnerRecord, _ consent: LearnerSyncConsent) async -> ActivationOutcome {
        await a.lifecycle.activate(blank, consent: consent, initialPayload: emptyLearner, schemaVersion: 4, scope: a.scope)
    }
    let verifiedConsent = try await a.lifecycle.grantConsent(to: .blank(first), scope: a.scope)
    let unverifiedConsent = try await a.lifecycle.grantConsent(to: .blank(u1), scope: a.scope)
    let writes = await server.dispatchedWrites
    // The two kinds of binding never match each other, and an unverified one matches only its own exact bytes.
    #expect(await activate(u1, verifiedConsent) == .consentRefused(.otherRecord))
    #expect(await activate(first, unverifiedConsent) == .consentRefused(.otherRecord))
    #expect(await activate(u2, unverifiedConsent) == .consentRefused(.otherRecord))
    #expect(await server.dispatchedWrites == writes)
    // Unchanged from before identities were recorded: the exact bytes the consent was granted on still activate.
    guard case .activated = await activate(u1, unverifiedConsent) else { Issue.record("activate"); return }
}

// MARK: - Dispatch

@Test func restoredSystemFieldsMustCarryTheComparedVersion() throws {
    let record = learnerRecord()
    let restored = try CloudRecordCodec.restore(CloudRevision(scopeID: testScope.id, key: key,
                                                              systemFields: LearnerRecordCodec.systemFields(of: record)))
    let t1 = CloudRecordCodec.serverVersion(of: record, changeTag: "t1")
    #expect(CloudRecordCodec.restoredVersionMatches(restored, changeTag: "t1", t1))
    #expect(!CloudRecordCodec.restoredVersionMatches(restored, changeTag: "t2", t1), "another version than was compared")
    #expect(CloudRecordCodec.restoredVersionMatches(restored, changeTag: "t2", nil), "a legacy revision under its own tag")
    #expect(!CloudRecordCodec.restoredVersionMatches(restored, changeTag: nil, nil) &&
            !CloudRecordCodec.restoredVersionMatches(restored, changeTag: "", t1), "no or malformed tag")
    // Offline system fields carry no tag, so the real adapter's own check refuses them before dispatch.
    #expect(!CloudRecordCodec.restoredVersionMatches(restored, changeTag: restored.recordChangeTag, t1))
}

@Test func anAcknowledgmentAtTheSubmittedVersionIsNotASave() async throws {
    let server = MemoryCloudServer(), clock = TestClock()
    let a = try await Peer.make(server, clock)
    _ = try await a.enroll()
    let read = try await a.load()
    await server.failNextWrite(.replyAtSubmittedVersion)
    let writes = await server.dispatchedWrites
    // Dispatched, so it's an unknown outcome on the reporting path, never "not sent".
    do {
        _ = try await a.client.saveReportingDispatch(payload: Data("x".utf8), schemaVersion: 4, key: key, scope: a.scope,
                                                     revision: read.revision)
        Issue.record("acknowledged")
    } catch let error as CloudFailure {
        #expect(error == .malformedRecord)
    }
    #expect(await server.dispatchedWrites == writes + 1)
    // Positive control: an ordinary save is acknowledged at a new version.
    let current = try await a.load()
    guard case .saved(let saved) = try await a.client.saveReportingDispatch(
        payload: Data("y".utf8), schemaVersion: 4, key: key, scope: a.scope, revision: current.revision) else {
        Issue.record("save"); return
    }
    #expect(!saved.revision.isSameVersion(as: current.revision))
}
