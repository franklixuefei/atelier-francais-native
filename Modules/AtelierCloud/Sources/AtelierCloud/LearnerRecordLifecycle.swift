import CryptoKit
import Foundation

// MARK: - Record shape

/// Field names of the one ordinary private learner record (never the Users record).
/// - A blank record holds only `lifecycleFormat` and `recordVersion`: format metadata and a fresh random version.
/// - An active record adds `generation` (the opt-in generation, bound to the version it was activated on) and the
///   opaque learner `schemaVersion` and `payload`.
public enum LearnerRecordField {
    public static let format = "lifecycleFormat"
    public static let version = "recordVersion"
    public static let generation = "generation"
    public static let schemaVersion = "schemaVersion"
    public static let payload = "payload"
    static let blankKeys: Set<String> = [format, version]
    static let activeKeys: Set<String> = [format, version, generation, schemaVersion, payload]
}

/// The exact server version of the learner record when it was observed: opaque CloudKit system fields (with the change
/// tag), the keys present at that version and its verified server version. Bound to one scope and record key. `==`
/// compares the stored representation; separate reads of one version can differ in their archived bytes.
public struct LearnerRecordRevision: Codable, Equatable, Sendable {
    public let scopeID: String
    public let key: String
    let systemFields: Data
    let presentKeys: [String]
    /// nil on a revision persisted before this was recorded, or from a store that doesn't verify one.
    let serverVersion: ServerRecordVersion?

    init(scopeID: String, key: String, systemFields: Data, presentKeys: [String], serverVersion: ServerRecordVersion? = nil) {
        self.scopeID = scopeID
        self.key = key
        self.systemFields = systemFields
        self.presentKeys = presentKeys.sorted()
        self.serverVersion = serverVersion
    }

    /// Binds consent to this scope, key and verified server version (record type, ID and change tag), never to the
    /// archived bytes, so a re-read of the same version still matches. A revision without a verified server version (from
    /// another `LearnerRecordStore`, or persisted earlier) binds only its exact archived bytes, as before; the two kinds
    /// never match each other.
    var digest: Data {
        if let serverVersion { return digestBytes(["learner-record-revision-v1", scopeID, key, serverVersion.digest]) }
        return digestBytes(["learner-record-revision-bytes-v1", scopeID, key, systemFields.base64EncodedString()])
    }
}

/// Typed values read from the record. Known keys holding the wrong type are listed in `malformedKeys`.
struct LearnerRecordFields: Equatable, Sendable {
    var format: Int?
    var version: String?
    var generation: String?
    var schemaVersion: Int?
    var payload: Data?
    var malformedKeys: [String] = []
}

/// One server version of the record, as returned by a `LearnerRecordStore`.
public struct LearnerRecordSnapshot: Equatable, Sendable {
    let revision: LearnerRecordRevision
    let fields: LearnerRecordFields
}

/// Values to write and keys to remove. Only locally edited keys are sent; a removed key is sent as nil.
public struct LearnerRecordChange: Equatable, Sendable {
    var format: Int?
    var version: String?
    var generation: String?
    var schemaVersion: Int?
    var payload: Data?
    var removedKeys: [String] = []
}

public enum LearnerWriteResult: Equatable, Sendable {
    case saved(LearnerRecordSnapshot)
    /// The server holds a different version (or, for a create, any record). Nothing was written.
    case conflict(LearnerRecordSnapshot)
    /// A conditional update found no record. Nothing was written, and nothing was created.
    case missing
}

public enum LearnerWriteError: Error, Equatable, Sendable {
    /// Refused before dispatch: CloudKit received nothing.
    case notSent(CloudFailure)
    /// The caller's `dispatchIf` check failed immediately before dispatch (for example, expired consent). Nothing sent.
    case dispatchRefused
    /// Dispatched, but the reply is missing or couldn't be accepted. The write may or may not have committed.
    case uncertain(CloudFailure)
}

/// Transport for the lifecycle. `CloudKitRecordStore` conforms; tests use an in-memory server.
public protocol LearnerRecordStore: Sendable {
    /// nil means CloudKit reported no record. A read of absence proves nothing about deletion.
    func fetchLearnerRecord(key: String, scope: CloudScope) async throws -> LearnerRecordSnapshot?
    /// Create-only (`.ifServerRecordUnchanged` on a record without a change tag). Only `prepare` calls it.
    func createLearnerRecord(_ change: LearnerRecordChange, key: String, scope: CloudScope) async throws -> LearnerWriteResult
    /// Conditional on the exact revision's change tag. Never creates: a missing record is `.missing`. `dispatchIf` is
    /// evaluated after every preflight step and immediately before dispatch; false means nothing is sent.
    func updateLearnerRecord(
        _ change: LearnerRecordChange, revision: LearnerRecordRevision, key: String, scope: CloudScope,
        dispatchIf: @escaping @Sendable () -> Bool
    ) async throws -> LearnerWriteResult
}

/// Opaque result of an account check. Equal values before and after an operation mean no account refresh or
/// invalidation happened in between.
public struct CloudScopeCheck: Equatable, Sendable {
    let token: UInt64
}

/// `AtelierCloudClient` conforms: it verifies the current device iCloud account for the scope.
public protocol CloudScopeVerifying: Sendable {
    func verifyCurrent(scope: CloudScope) async throws -> CloudScopeCheck
}

extension AtelierCloudClient: CloudScopeVerifying {}

// MARK: - Observations

public struct BlankLearnerRecord: Codable, Equatable, Sendable {
    public let version: String
    public let revision: LearnerRecordRevision
}

public struct ActiveLearnerRecord: Codable, Equatable, Sendable {
    public let version: String
    public let generation: String
    public let schemaVersion: Int
    public let payload: Data
    public let revision: LearnerRecordRevision

    /// The merge base for normal update-only sync (`AtelierCloudClient.save`), bound to this generation.
    public var versionedRecord: VersionedRecord {
        VersionedRecord(payload: payload, schemaVersion: schemaVersion,
                        revision: CloudRevision(scopeID: revision.scopeID, key: revision.key,
                                                systemFields: revision.systemFields, generation: generation, version: version,
                                                serverVersion: revision.serverVersion))
    }
}

public enum LearnerRecordObservation: Equatable, Sendable {
    /// CloudKit reported no record. Not proof of deletion.
    case absent
    case blank(BlankLearnerRecord)
    case active(ActiveLearnerRecord)
    /// Any other shape (legacy, malformed or from a newer format). It can only be cleared.
    case unrecognized(LearnerRecordRevision)
}

// MARK: - Consent and membership

public enum ConsentRefusal: Equatable, Sendable {
    case expired
    case notYetValid
    case wrongPurpose
    case otherScope
    case otherRecord
}

/// Fresh consent bound to the exact observed account, record and version. For activation it also binds the blank's
/// exact revision; for joining, the observed generation. It expires after the lifecycle's consent lifetime. The app
/// must create it only after the person affirmatively chooses on a screen showing that observation; the module can't
/// verify a human choice.
public struct LearnerSyncConsent: Codable, Equatable, Sendable {
    public enum Purpose: String, Codable, Sendable { case activateBlank, joinGeneration }
    public let purpose: Purpose
    public let scopeID: String
    public let iCloudAccountID: String
    public let key: String
    public let version: String
    public let generation: String?
    let revisionDigest: Data?
    public let grantedAt: Date
    public let expiresAt: Date
}

/// This device's local permission to sync one generation. Created only by `activate` or `join`.
public struct LearnerSyncMembership: Codable, Equatable, Sendable {
    public let scopeID: String
    public let iCloudAccountID: String
    public let key: String
    public let version: String
    public let generation: String

    init(_ active: ActiveLearnerRecord, scope: CloudScope) {
        scopeID = scope.id
        iCloudAccountID = scope.iCloudAccountID
        key = active.revision.key
        version = active.version
        generation = active.generation
    }

    /// True only for a normal-sync record read or saved under this exact scope, key, generation and version.
    public func covers(_ record: VersionedRecord) -> Bool {
        record.revision.scopeID == scopeID && record.revision.key == key && record.revision.generation == generation
            && record.revision.version == version
    }

    public func status(in observation: LearnerRecordObservation) -> GenerationStatus {
        switch observation {
        case .absent, .unrecognized:
            return .notProven(observation)
        case .blank(let blank):
            guard blank.revision.scopeID == scopeID, blank.revision.key == key else { return .notProven(observation) }
            // A blank with this generation's own version could only come from a rollback, not a removal.
            return blank.version == version ? .notProven(observation) : .ended(observation)
        case .active(let active):
            guard active.revision.scopeID == scopeID, active.revision.key == key else { return .notProven(observation) }
            if active.generation == generation {
                return active.version == version ? .current(active) : .notProven(observation)
            }
            return .ended(observation)
        }
    }
}

public enum GenerationStatus: Equatable, Sendable {
    case current(ActiveLearnerRecord)
    /// Positively witnessed: the record exists without this generation (removed, or removed and replaced).
    case ended(LearnerRecordObservation)
    /// Absent, unrecognized or inconsistent. Never treat as deletion.
    case notProven(LearnerRecordObservation)
}

// MARK: - Outcomes

public struct PendingPreparation: Codable, Equatable, Sendable {
    public let scopeID: String
    public let key: String
    public let version: String
}

public enum PrepareOutcome: Equatable, Sendable {
    case prepared(BlankLearnerRecord)
    /// A record already exists. Nothing was written.
    case alreadyPresent(LearnerRecordObservation)
    case notSent(CloudFailure)
    case outcomeUnknown(PendingPreparation)
}

public enum PreparationResolution: Equatable, Sendable {
    case prepared(LearnerRecordObservation)
    case notPrepared(LearnerRecordObservation)
}

public struct PendingActivation: Codable, Equatable, Sendable {
    public let scopeID: String
    public let key: String
    public let version: String
    public let generation: String
}

public enum ActivationOutcome: Equatable, Sendable {
    case activated(ActiveLearnerRecord, LearnerSyncMembership)
    case consentRefused(ConsentRefusal)
    /// The record is no longer the consented blank. The consent is void; observe again and ask again.
    case recordChanged(LearnerRecordObservation)
    /// No record: nothing is created. Preparation is a separate explicit action.
    case recordMissing
    /// The server reply isn't exactly this activation. Observe before relying on it.
    case notConfirmed(LearnerRecordObservation)
    case notSent(CloudFailure)
    case outcomeUnknown(PendingActivation)
}

public enum ActivationResolution: Equatable, Sendable {
    case activated(ActiveLearnerRecord, LearnerSyncMembership)
    case notActivated(LearnerRecordObservation)
}

public enum JoinOutcome: Equatable, Sendable {
    case joined(ActiveLearnerRecord, LearnerSyncMembership)
    case consentRefused(ConsentRefusal)
    case recordChanged(LearnerRecordObservation)
    case recordMissing
}

public struct PendingClear: Codable, Equatable, Sendable {
    public let scopeID: String
    public let key: String
    public let version: String
    /// The generation the removal targeted, if the observed record was active.
    public let removedGeneration: String?
}

public enum ClearOutcome: Equatable, Sendable {
    /// Witnessed: the server's saved version is a blank carrying this request's fresh version and nothing else.
    case cleared(BlankLearnerRecord)
    /// The record changed since it was observed (an update or a replacement). Nothing was erased; ask again.
    case recordChanged(LearnerRecordObservation)
    /// Nothing to clear. NOT proof that anything was deleted.
    case recordMissing
    /// The server reply still holds other values. Not confirmed.
    case notConfirmed(LearnerRecordObservation)
    case notSent(CloudFailure)
    case outcomeUnknown(PendingClear)
}

public enum ClearResolution: Equatable, Sendable {
    /// A blank with this clear's fresh version, or a later generation activated on that blank: the clear committed
    /// completely. The same version on the removed generation is an incomplete clear, not a removal.
    case cleared(LearnerRecordObservation)
    case notCleared(LearnerRecordObservation)
}

public enum LearnerLifecycleError: Error, Equatable, Sendable {
    case nothingToConsentTo
    case otherScope
}

// MARK: - Lifecycle

/// App-side lifecycle of the one private learner record: explicit preparation of a blank record, activation with
/// fresh consent, joining an active generation, and in-app removal that leaves only the disclosed version record.
/// Normal updates stay on `AtelierCloudClient.save` (update-only, generation-fenced). Every write is a single
/// CloudKit save with `.ifServerRecordUnchanged`. Only `prepare` creates, and nothing creates implicitly.
public actor LearnerRecordLifecycle {
    public static let format = 1
    public static let defaultConsentLifetime: TimeInterval = 300

    private let store: any LearnerRecordStore
    private let verifier: any CloudScopeVerifying
    private let consentLifetime: TimeInterval
    private let clock: @Sendable () -> Date

    public init(store: any LearnerRecordStore, scopeVerifier: any CloudScopeVerifying,
                consentLifetime: TimeInterval = LearnerRecordLifecycle.defaultConsentLifetime,
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        verifier = scopeVerifier
        self.consentLifetime = consentLifetime
        self.clock = clock
    }

    /// Reads the record. `.absent` is not evidence of deletion.
    public func observe(key: String, scope: CloudScope) async throws -> LearnerRecordObservation {
        try validate(key: key)
        let before = try await verifier.verifyCurrent(scope: scope)
        let snapshot = try await store.fetchLearnerRecord(key: key, scope: scope)
        guard try await verifier.verifyCurrent(scope: scope) == before else { throw CloudFailure.accountChanged }
        return try Self.observation(snapshot, key: key, scope: scope)
    }

    /// Explicit first preparation: create-only, with a fresh random version and no learner values.
    public func prepare(key: String, scope: CloudScope) async -> PrepareOutcome {
        do { try validate(key: key) } catch { return .notSent(Self.failure(error)) }
        let version = Self.freshIdentifier()
        let pending = PendingPreparation(scopeID: scope.id, key: key, version: version)
        let change = LearnerRecordChange(format: Self.format, version: version)
        switch await write(scope: scope, { try await self.store.createLearnerRecord(change, key: key, scope: scope) }) {
        case .notSent(let failure): return .notSent(failure)
        case .refused: return .notSent(.revisionMismatch) // No consent check here; nothing was dispatched.
        case .uncertain: return .outcomeUnknown(pending)
        case .result(let result):
            switch result {
            case .saved(let snapshot):
                if case .blank(let blank)? = try? Self.observation(snapshot, key: key, scope: scope), blank.version == version {
                    return .prepared(blank)
                }
                return .outcomeUnknown(pending)
            case .conflict(let snapshot):
                guard let observation = try? Self.observation(snapshot, key: key, scope: scope) else {
                    return .outcomeUnknown(pending)
                }
                return .alreadyPresent(observation)
            case .missing:
                return .outcomeUnknown(pending)
            }
        }
    }

    /// Call only after the person affirmatively chooses on a screen showing exactly this observation.
    public func grantConsent(to observation: LearnerRecordObservation, scope: CloudScope) throws -> LearnerSyncConsent {
        let now = clock()
        switch observation {
        case .blank(let blank):
            guard blank.revision.scopeID == scope.id else { throw LearnerLifecycleError.otherScope }
            return LearnerSyncConsent(purpose: .activateBlank, scopeID: scope.id, iCloudAccountID: scope.iCloudAccountID,
                                      key: blank.revision.key, version: blank.version, generation: nil,
                                      revisionDigest: blank.revision.digest, grantedAt: now,
                                      expiresAt: now.addingTimeInterval(consentLifetime))
        case .active(let active):
            guard active.revision.scopeID == scope.id else { throw LearnerLifecycleError.otherScope }
            return LearnerSyncConsent(purpose: .joinGeneration, scopeID: scope.id, iCloudAccountID: scope.iCloudAccountID,
                                      key: active.revision.key, version: active.version, generation: active.generation,
                                      revisionDigest: nil, grantedAt: now, expiresAt: now.addingTimeInterval(consentLifetime))
        case .absent, .unrecognized:
            throw LearnerLifecycleError.nothingToConsentTo
        }
    }

    /// Installs a fresh generation and the app's initial (empty) learner payload into the consented blank, by a
    /// conditional update on its exact revision. The module can't inspect the opaque payload; the app must pass its
    /// empty initial state, never earlier local data.
    public func activate(_ blank: BlankLearnerRecord, consent: LearnerSyncConsent, initialPayload: Data,
                         schemaVersion: Int, scope: CloudScope) async -> ActivationOutcome {
        let key = blank.revision.key
        do { try validate(key: key, payload: initialPayload, schemaVersion: schemaVersion) } catch {
            return .notSent(Self.failure(error))
        }
        guard blank.revision.scopeID == scope.id else { return .consentRefused(.otherScope) }
        let generation = Self.freshGeneration(boundTo: blank.version)
        let pending = PendingActivation(scopeID: scope.id, key: key, version: blank.version, generation: generation)
        let change = LearnerRecordChange(generation: generation, schemaVersion: schemaVersion, payload: initialPayload)
        // Checked again by the store immediately before dispatch, after its own preflight awaits.
        let stillValid: @Sendable () -> Bool = { [clock] in
            let now = clock()
            return now >= consent.grantedAt && now < consent.expiresAt
        }
        let outcome = await write(scope: scope, check: { now in
            Self.refusal(consent, purpose: .activateBlank, scope: scope, key: key, version: blank.version,
                         generation: nil, revisionDigest: blank.revision.digest, now: now)
        }, {
            try await self.store.updateLearnerRecord(change, revision: blank.revision, key: key, scope: scope,
                                                     dispatchIf: stillValid)
        })
        switch outcome {
        case .refused(let refusal): return .consentRefused(refusal)
        case .notSent(let failure): return .notSent(failure)
        case .uncertain: return .outcomeUnknown(pending)
        case .result(.missing): return .recordMissing
        case .result(.conflict(let snapshot)):
            guard let observation = try? Self.observation(snapshot, key: key, scope: scope) else {
                return .outcomeUnknown(pending)
            }
            return .recordChanged(observation)
        case .result(.saved(let snapshot)):
            guard let observation = try? Self.observation(snapshot, key: key, scope: scope) else {
                return .outcomeUnknown(pending)
            }
            if case .active(let active) = observation, active.generation == generation, active.version == blank.version,
               active.payload == initialPayload, active.schemaVersion == schemaVersion {
                return .activated(active, LearnerSyncMembership(active, scope: scope))
            }
            return .notConfirmed(observation)
        }
    }

    /// Joins the consented active generation without writing. The app then syncs from the server payload with
    /// `active.versionedRecord` as its base, never uploading earlier local data into it.
    public func join(consent: LearnerSyncConsent, scope: CloudScope) async throws -> JoinOutcome {
        let observation = try await observe(key: consent.key, scope: scope)
        if let refusal = Self.refusal(consent, purpose: .joinGeneration, scope: scope, key: consent.key,
                                      version: consent.version, generation: consent.generation, revisionDigest: nil,
                                      now: clock()) {
            return .consentRefused(refusal)
        }
        switch observation {
        case .absent: return .recordMissing
        case .active(let active) where active.generation == consent.generation && active.version == consent.version:
            return .joined(active, LearnerSyncMembership(active, scope: scope))
        default: return .recordChanged(observation)
        }
    }

    /// In-app removal: a conditional update on the exact observed revision that removes every key except the format
    /// metadata and writes a fresh random version. Works without sync or membership. `.absent` is never cleared.
    public func clear(_ observation: LearnerRecordObservation, scope: CloudScope) async -> ClearOutcome {
        let revision: LearnerRecordRevision
        var removedGeneration: String?
        switch observation {
        case .absent: return .recordMissing
        case .blank(let blank): revision = blank.revision
        case .active(let active): revision = active.revision; removedGeneration = active.generation
        case .unrecognized(let unrecognized): revision = unrecognized
        }
        guard revision.scopeID == scope.id else { return .notSent(.revisionMismatch) }
        let key = revision.key
        let version = Self.freshIdentifier()
        let pending = PendingClear(scopeID: scope.id, key: key, version: version, removedGeneration: removedGeneration)
        let change = LearnerRecordChange(
            format: Self.format, version: version,
            removedKeys: revision.presentKeys.filter { !LearnerRecordField.blankKeys.contains($0) })
        switch await write(scope: scope, {
            try await self.store.updateLearnerRecord(change, revision: revision, key: key, scope: scope, dispatchIf: { true })
        }) {
        case .notSent(let failure): return .notSent(failure)
        case .refused: return .notSent(.revisionMismatch) // No consent check here; nothing was dispatched.
        case .uncertain: return .outcomeUnknown(pending)
        case .result(.missing): return .recordMissing
        case .result(.conflict(let snapshot)):
            guard let current = try? Self.observation(snapshot, key: key, scope: scope) else { return .outcomeUnknown(pending) }
            return .recordChanged(current)
        case .result(.saved(let snapshot)):
            guard let current = try? Self.observation(snapshot, key: key, scope: scope) else { return .outcomeUnknown(pending) }
            if case .blank(let blank) = current, blank.version == version { return .cleared(blank) }
            return .notConfirmed(current)
        }
    }

    public func resolve(_ pending: PendingPreparation, scope: CloudScope) async throws -> PreparationResolution {
        guard pending.scopeID == scope.id else { throw CloudFailure.revisionMismatch }
        let observation = try await observe(key: pending.key, scope: scope)
        return Self.version(of: observation) == pending.version ? .prepared(observation) : .notPrepared(observation)
    }

    /// Activated only on positive evidence: the record carries this attempt's own random generation.
    public func resolve(_ pending: PendingActivation, scope: CloudScope) async throws -> ActivationResolution {
        guard pending.scopeID == scope.id else { throw CloudFailure.revisionMismatch }
        let observation = try await observe(key: pending.key, scope: scope)
        if case .active(let active) = observation, active.generation == pending.generation, active.version == pending.version {
            return .activated(active, LearnerSyncMembership(active, scope: scope))
        }
        return .notActivated(observation)
    }

    /// Cleared only on positive evidence: a blank with this clear's fresh version, or a different generation activated
    /// on that blank (activation needs an exact blank, so the clear was complete).
    public func resolve(_ pending: PendingClear, scope: CloudScope) async throws -> ClearResolution {
        guard pending.scopeID == scope.id else { throw CloudFailure.revisionMismatch }
        let observation = try await observe(key: pending.key, scope: scope)
        switch observation {
        case .blank(let blank) where blank.version == pending.version:
            return .cleared(observation)
        case .active(let active) where active.version == pending.version && active.generation != pending.removedGeneration:
            return .cleared(observation)
        default:
            return .notCleared(observation)
        }
    }

    // MARK: Internals

    private enum Written {
        case result(LearnerWriteResult)
        case refused(ConsentRefusal)
        case notSent(CloudFailure)
        case uncertain
    }

    /// Verifies the account, samples the clock for `check` after that, dispatches once, and verifies again. Any failure
    /// after dispatch is uncertain, never an acknowledgment.
    private func write(scope: CloudScope, check: (Date) -> ConsentRefusal? = { _ in nil },
                       _ dispatch: () async throws -> LearnerWriteResult) async -> Written {
        let before: CloudScopeCheck
        do {
            before = try await verifier.verifyCurrent(scope: scope)
            try Task.checkCancellation()
        } catch {
            return .notSent(Self.failure(error))
        }
        if let refusal = check(clock()) { return .refused(refusal) }
        let result: LearnerWriteResult
        do {
            result = try await dispatch()
        } catch LearnerWriteError.notSent(let failure) {
            return .notSent(failure)
        } catch LearnerWriteError.dispatchRefused {
            return .refused(.expired)
        } catch {
            return .uncertain
        }
        guard let after = try? await verifier.verifyCurrent(scope: scope), after == before else { return .uncertain }
        return .result(result)
    }

    static func refusal(_ consent: LearnerSyncConsent, purpose: LearnerSyncConsent.Purpose, scope: CloudScope,
                        key: String, version: String, generation: String?, revisionDigest: Data?,
                        now: Date) -> ConsentRefusal? {
        guard consent.purpose == purpose else { return .wrongPurpose }
        guard consent.scopeID == scope.id, consent.iCloudAccountID == scope.iCloudAccountID else { return .otherScope }
        guard consent.key == key, consent.version == version, consent.generation == generation,
              consent.revisionDigest == revisionDigest else { return .otherRecord }
        guard now >= consent.grantedAt else { return .notYetValid }
        guard now < consent.expiresAt else { return .expired }
        return nil
    }

    static func observation(_ snapshot: LearnerRecordSnapshot?, key: String, scope: CloudScope) throws
        -> LearnerRecordObservation {
        guard let snapshot else { return .absent }
        guard snapshot.revision.scopeID == scope.id, snapshot.revision.key == key else { throw CloudFailure.revisionMismatch }
        return classify(snapshot)
    }

    static func classify(_ snapshot: LearnerRecordSnapshot) -> LearnerRecordObservation {
        let fields = snapshot.fields
        let keys = Set(snapshot.revision.presentKeys)
        guard fields.malformedKeys.isEmpty, fields.format == format, let version = fields.version,
              isIdentifier(version) else { return .unrecognized(snapshot.revision) }
        if keys == LearnerRecordField.blankKeys {
            return .blank(BlankLearnerRecord(version: version, revision: snapshot.revision))
        }
        if keys == LearnerRecordField.activeKeys, let generation = fields.generation, isGeneration(generation, boundTo: version),
           let schema = fields.schemaVersion, schema > 0, let payload = fields.payload, payload.count <= 512 * 1_024 {
            return .active(ActiveLearnerRecord(version: version, generation: generation, schemaVersion: schema,
                                               payload: payload, revision: snapshot.revision))
        }
        return .unrecognized(snapshot.revision)
    }

    static func version(of observation: LearnerRecordObservation) -> String? {
        switch observation {
        case .blank(let blank): blank.version
        case .active(let active): active.version
        case .absent, .unrecognized: nil
        }
    }

    /// 128 random bits as lowercase hex; unrelated to any account, earlier version or generation.
    static func freshIdentifier() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }

    static func isIdentifier(_ value: String) -> Bool {
        value.count == 32 && value.allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// A generation is 128 random bits followed by a 128-bit digest binding them to the version the generation was
    /// activated on. So an active record whose version changed without its generation (an incomplete removal) is not
    /// an active generation. This is a consistency check, not a secret: any writer of the record could recompute it.
    static func freshGeneration(boundTo version: String) -> String {
        let nonce = freshIdentifier()
        return nonce + generationBinding(nonce: nonce, version: version)
    }

    static func isGeneration(_ value: String, boundTo version: String) -> Bool {
        guard value.count == 64, value.allSatisfy({ "0123456789abcdef".contains($0) }) else { return false }
        let nonce = String(value.prefix(32))
        return String(value.suffix(32)) == generationBinding(nonce: nonce, version: version)
    }

    private static func generationBinding(nonce: String, version: String) -> String {
        let digest = SHA256.hash(data: Data(("atelier-generation-v1:" + nonce + ":" + version).utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func failure(_ error: any Error) -> CloudFailure {
        if let failure = error as? CloudFailure { return failure }
        if error is CancellationError { return .recoverable(.operationCancelled, retryAfter: nil) }
        return .recoverable(.accountCheck, retryAfter: nil)
    }
}
