import CryptoKit
import Foundation

public enum ICloudAccountState: Equatable, Sendable {
    /// Container-specific pseudonymous fingerprint, not a raw Apple account identifier.
    case available(accountID: String)
    case noAccount
    case restricted
    case temporarilyUnavailable
    case couldNotDetermine
}

public struct CloudScope: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let iCloudAccountID: String
    public let storeID: String

    init(iCloudAccountID: String, storeID: String) {
        self.iCloudAccountID = iCloudAccountID
        self.storeID = storeID
        id = digest(["scope-device-icloud-v1", iCloudAccountID, storeID])
    }
}

public struct CloudAccountState: Equatable, Sendable {
    public let iCloud: ICloudAccountState
    public let scope: CloudScope?
}

public enum RecoverableCloudFailure: Equatable, Sendable {
    case network
    case serviceUnavailable
    case rateLimited
    case quotaExceeded
    case accountCheck
    case operationCancelled
}

public enum CloudFailure: Error, Equatable, Sendable {
    case invalidStoreID
    case invalidRecordKey
    case invalidSchemaVersion
    case payloadTooLarge
    case accountChanged
    case iCloudUnavailable(ICloudAccountState)
    case revisionMismatch
    case malformedRecord
    case notProvisioned
    case permissionDenied
    case recoverable(RecoverableCloudFailure, retryAfter: TimeInterval?)
    /// Numeric CloudKit error code only; underlying messages may contain identifiers.
    case cloudKit(code: Int)
}

extension CloudFailure: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidStoreID, .invalidRecordKey, .invalidSchemaVersion:
            "The sync request is invalid."
        case .payloadTooLarge:
            "The learner record is too large to sync."
        case .accountChanged:
            "The device iCloud account changed. Check iCloud again before syncing."
        case .iCloudUnavailable:
            "Private iCloud storage is unavailable. Check the device's iCloud account."
        case .revisionMismatch:
            "The sync revision belongs to a different account or record."
        case .malformedRecord:
            "The cloud record cannot be read safely."
        case .notProvisioned:
            "CloudKit is not configured for this app or its record schema."
        case .permissionDenied:
            "The app does not have permission to access private CloudKit storage."
        case .recoverable:
            "Sync could not finish. Local work should be kept and retried."
        case .cloudKit:
            "CloudKit rejected the sync request."
        }
    }
}

/// One server version of a record as CloudKit identifies it: the verified record type, record ID (name, zone and zone
/// owner) and change tag, kept only as a digest. Apple documents the change tag, not the archived system-field bytes,
/// as the token that distinguishes versions of the same record.
struct ServerRecordVersion: Codable, Hashable, Sendable {
    let digest: String

    /// nil for an absent or malformed change tag or an incomplete record ID.
    init?(recordType: String, recordName: String, zoneName: String, zoneOwner: String, changeTag: String?) {
        guard let changeTag, Self.isWellFormed(changeTag), !recordType.isEmpty, !recordName.isEmpty, !zoneName.isEmpty,
              !zoneOwner.isEmpty else { return nil }
        digest = AtelierCloud.digest(["server-record-version-v1", recordType, recordName, zoneName, zoneOwner, changeTag])
    }

    /// The tag is opaque: only an empty, oversized or control-character value is treated as malformed.
    static func isWellFormed(_ changeTag: String) -> Bool {
        !changeTag.isEmpty && changeTag.utf8.count <= 1_024
            && !changeTag.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    init(from decoder: any Decoder) throws {
        digest = try decoder.singleValueContainer().decode(String.self)
        guard isDigest(digest) else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "")) }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(digest)
    }
}

/// Which server version a revision was read at, stable across separate reads of that version. Equal identities mean the
/// same scope (device iCloud account and store), record key, record type and ID, change tag and lifecycle pair. An
/// opaque digest: it contains no raw identifier and grants nothing by itself.
public struct CloudRevisionIdentity: Codable, Hashable, Sendable {
    let value: String

    init(scopeID: String, key: String, serverVersion: ServerRecordVersion, generation: String?, version: String?) {
        func optional(_ value: String?) -> String { value.map { "some:" + $0 } ?? "none" }
        value = digest(["cloud-revision-identity-v1", scopeID, key, serverVersion.digest, optional(generation), optional(version)])
    }

    public init(from decoder: any Decoder) throws {
        value = try decoder.singleValueContainer().decode(String.self)
        guard isDigest(value) else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "")) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// Preserve with the local merge base. Never synthesize a revision or reuse it on another key. `==` compares the
/// stored representation, including archived bytes that separate reads of one version need not share: use
/// `isSameVersion(as:)` to decide whether two reads are the same server version.
public struct CloudRevision: Codable, Equatable, Sendable {
    public let scopeID: String
    public let key: String
    /// The archived system fields sent back, unchanged, as the condition of an update.
    let systemFields: Data
    /// The learner-record lifecycle pair the revision was read with; both nil outside the lifecycle. Ordinary sync uses
    /// a lifecycle revision only while its exact pair is the adopted membership's.
    let generation: String?
    let version: String?
    /// The verified server version it was read at; nil on a revision persisted before this was recorded.
    let serverVersion: ServerRecordVersion?

    init(scopeID: String, key: String, systemFields: Data, generation: String? = nil, version: String? = nil,
         serverVersion: ServerRecordVersion? = nil) {
        self.scopeID = scopeID
        self.key = key
        self.systemFields = systemFields
        self.generation = generation
        self.version = version
        self.serverVersion = serverVersion
    }

    /// nil without a verified server version (for example a revision saved by an earlier build). Such a revision can
    /// still be the condition of an update, but it never matches any revision, including itself.
    public var identity: CloudRevisionIdentity? {
        guard let serverVersion else { return nil }
        return CloudRevisionIdentity(scopeID: scopeID, key: key, serverVersion: serverVersion, generation: generation,
                                     version: version)
    }

    /// True only when both revisions have an identity and the identities are equal.
    public func isSameVersion(as other: CloudRevision) -> Bool {
        guard let identity, let other = other.identity else { return false }
        return identity == other
    }

    func sameLifecyclePair(as other: CloudRevision) -> Bool {
        generation == other.generation && version == other.version
    }
}

public struct VersionedRecord: Equatable, Sendable {
    public let payload: Data
    public let schemaVersion: Int
    public let revision: CloudRevision

    public init(payload: Data, schemaVersion: Int, revision: CloudRevision) {
        self.payload = payload
        self.schemaVersion = schemaVersion
        self.revision = revision
    }

    /// Check with `LearnerSyncMembership.covers(_:)` before merging or saving.
    public var generation: String? { revision.generation }
    public var recordVersion: String? { revision.version }

    /// Validates the local lifecycle pair without checking iCloud or granting sync membership.
    public var hasBoundLearnerVersion: Bool {
        guard let generation, let recordVersion, LearnerRecordLifecycle.isIdentifier(recordVersion) else { return false }
        return LearnerRecordLifecycle.isGeneration(generation, boundTo: recordVersion)
    }

    /// The same server version (`CloudRevision.isSameVersion(as:)`) with byte-identical schema version and payload.
    public func isSameRecord(as other: VersionedRecord) -> Bool {
        revision.isSameVersion(as: other.revision) && schemaVersion == other.schemaVersion && payload == other.payload
    }
}

public enum CloudSaveResult: Equatable, Sendable {
    case saved(VersionedRecord)
    /// A nil server means the record was deleted, cleared or replaced by another lifecycle generation since the
    /// supplied revision was loaded. It is never a merge base.
    case conflict(server: VersionedRecord?)
}

/// Thrown only by the dispatch-reporting save path, when the update could not have reached the server.
public struct CloudSaveNotDispatched: Error, Sendable {
    public let failure: CloudFailure

    public init(_ failure: CloudFailure) { self.failure = failure }
}

public protocol PrivateCloudRecordStore: Sendable {
    func accountState() async throws -> ICloudAccountState
    func load(key: String, scope: CloudScope) async throws -> VersionedRecord?
    func save(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
        revision: CloudRevision
    ) async throws -> CloudSaveResult
    func saveReportingDispatch(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
        revision: CloudRevision
    ) async throws -> CloudSaveResult
}

public extension PrivateCloudRecordStore {
    func saveReportingDispatch(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
        revision: CloudRevision
    ) async throws -> CloudSaveResult {
        // A transport without a pre-dispatch proof must not classify failures as unsent.
        try await save(payload: payload, schemaVersion: schemaVersion, key: key, scope: scope, revision: revision)
    }
}

func digest(_ components: [String]) -> String {
    digestBytes(components).map { String(format: "%02x", $0) }.joined()
}

func digestBytes(_ components: [String]) -> Data {
    // Length prefixes prevent ambiguous concatenation of account and store components.
    let input = components.map { "\($0.utf8.count):\($0)" }.joined()
    return Data(SHA256.hash(data: Data(input.utf8)))
}

private func isDigest(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
}

func validate(key: String, payload: Data? = nil, schemaVersion: Int? = nil) throws {
    guard !key.isEmpty, key.utf8.count <= 1_024 else { throw CloudFailure.invalidRecordKey }
    if let payload, payload.count > 512 * 1_024 { throw CloudFailure.payloadTooLarge }
    if let schemaVersion, schemaVersion < 1 { throw CloudFailure.invalidSchemaVersion }
}
