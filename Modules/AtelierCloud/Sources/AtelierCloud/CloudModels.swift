import CryptoKit
import Foundation

public struct AppleIdentity: Codable, Equatable, Sendable {
    /// Persist in the app's Keychain, not in logs, preferences or the cloud payload.
    public let userID: String

    public init(userID: String) throws {
        guard !userID.isEmpty else { throw CloudFailure.invalidIdentity }
        self.userID = userID
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(userID: values.decode(String.self, forKey: .userID))
    }
}

public enum AppleCredentialState: Equatable, Sendable {
    case signedOut
    case authorized
    case revoked
    case notFound
    case transferred
}

public enum ICloudAccountState: Equatable, Sendable {
    /// Container-specific pseudonymous fingerprint, not an Apple sign-in user ID.
    case available(accountID: String)
    case noAccount
    case restricted
    case temporarilyUnavailable
    case couldNotDetermine
}

public struct CloudScope: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let appAccountID: String
    public let iCloudAccountID: String
    public let storeID: String

    init(identity: AppleIdentity, iCloudAccountID: String, storeID: String) {
        appAccountID = digest(["apple", identity.userID])
        self.iCloudAccountID = iCloudAccountID
        self.storeID = storeID
        id = digest(["scope-v1", appAccountID, iCloudAccountID, storeID])
    }
}

public struct CloudAccountState: Equatable, Sendable {
    public let apple: AppleCredentialState
    public let iCloud: ICloudAccountState
    public let scope: CloudScope?
}

public enum RecoverableCloudFailure: Equatable, Sendable {
    case network
    case serviceUnavailable
    case rateLimited
    case quotaExceeded
    case identityCheck
    case accountCheck
    case operationCancelled
}

public enum CloudFailure: Error, Equatable, Sendable {
    case invalidIdentity
    case invalidStoreID
    case invalidRecordKey
    case invalidSchemaVersion
    case payloadTooLarge
    case invalidCredential
    case accountChanged
    case appleCredential(AppleCredentialState)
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
        case .invalidIdentity, .invalidCredential:
            "Apple sign-in did not provide a valid app identity."
        case .invalidStoreID, .invalidRecordKey, .invalidSchemaVersion:
            "The sync request is invalid."
        case .payloadTooLarge:
            "The learner record is too large to sync."
        case .accountChanged:
            "The Apple or iCloud account changed. Refresh accounts before syncing."
        case .appleCredential:
            "Apple sign-in is no longer authorized. Sign in again before syncing."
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

/// Preserve with the local merge base. Never synthesize a revision or reuse it on another key.
public struct CloudRevision: Codable, Equatable, Sendable {
    public let scopeID: String
    public let key: String
    let systemFields: Data

    init(scopeID: String, key: String, systemFields: Data) {
        self.scopeID = scopeID
        self.key = key
        self.systemFields = systemFields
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
}

public enum CloudSaveResult: Equatable, Sendable {
    case saved(VersionedRecord)
    /// A nil server means the record was deleted since the supplied revision was loaded.
    case conflict(server: VersionedRecord?)
}

public protocol AppleIdentityChecking: Sendable {
    func credentialState(for identity: AppleIdentity) async throws -> AppleCredentialState
}

public protocol PrivateCloudRecordStore: Sendable {
    func accountState() async throws -> ICloudAccountState
    func load(key: String, scope: CloudScope) async throws -> VersionedRecord?
    func save(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
        revision: CloudRevision?
    ) async throws -> CloudSaveResult
}

func digest(_ components: [String]) -> String {
    // Length prefixes prevent ambiguous concatenation of account and store components.
    let input = components.map { "\($0.utf8.count):\($0)" }.joined()
    return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
}

func validate(key: String, payload: Data? = nil, schemaVersion: Int? = nil) throws {
    guard !key.isEmpty, key.utf8.count <= 1_024 else { throw CloudFailure.invalidRecordKey }
    if let payload, payload.count > 512 * 1_024 { throw CloudFailure.payloadTooLarge }
    if let schemaVersion, schemaVersion < 1 { throw CloudFailure.invalidSchemaVersion }
}
