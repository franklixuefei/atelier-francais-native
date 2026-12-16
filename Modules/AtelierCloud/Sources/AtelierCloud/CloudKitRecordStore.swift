import CloudKit
import Foundation

/// Uses only the explicitly selected container's private database and default record zone.
public actor CloudKitRecordStore: PrivateCloudRecordStore {
    public static let recordType = "AtelierLearnerRecord"
    public static let accountChangedNotification = Notification.Name.CKAccountChanged

    private let container: CKContainer
    private let containerIdentifier: String
    var database: CKDatabase { container.privateCloudDatabase }

    public init(containerIdentifier: String) {
        self.containerIdentifier = containerIdentifier
        container = CKContainer(identifier: containerIdentifier)
    }

    public func accountState() async throws -> ICloudAccountState {
        do {
            let status = try await container.accountStatus()
            switch status {
            case .available:
                let user = try await container.userRecordID()
                return .available(accountID: Self.accountFingerprint(containerIdentifier: containerIdentifier,
                                                                      recordName: user.recordName))
            case .noAccount: return .noAccount
            case .restricted: return .restricted
            case .temporarilyUnavailable: return .temporarilyUnavailable
            case .couldNotDetermine: return .couldNotDetermine
            @unknown default: return .couldNotDetermine
            }
        } catch {
            let failure = mappedFailure(error)
            if case .iCloudUnavailable(let state)? = failure as? CloudFailure { return state }
            throw failure
        }
    }

    static func accountFingerprint(containerIdentifier: String, recordName: String) -> String {
        digest(["icloud", containerIdentifier, recordName])
    }

    public func load(key: String, scope: CloudScope) async throws -> VersionedRecord? {
        try validate(key: key)
        try await verifyAccount(scope)
        let record: CKRecord
        do {
            record = try await database.record(for: CloudRecordCodec.recordID(key: key, scope: scope))
        } catch let error as CKError where error.code == .unknownItem {
            try await verifyAccount(scope)
            return nil
        } catch {
            throw mappedFailure(error)
        }
        try await verifyAccount(scope)
        return try CloudRecordCodec.decode(record, key: key, scope: scope)
    }

    public func save(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
        revision: CloudRevision
    ) async throws -> CloudSaveResult {
        try await save(payload: payload, schemaVersion: schemaVersion, key: key, scope: scope,
                       revision: revision, reportingDispatch: false)
    }

    public func saveReportingDispatch(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope, revision: CloudRevision
    ) async throws -> CloudSaveResult {
        try await save(payload: payload, schemaVersion: schemaVersion, key: key, scope: scope,
                       revision: revision, reportingDispatch: true)
    }

    private func save(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope, revision: CloudRevision, reportingDispatch: Bool
    ) async throws -> CloudSaveResult {
        let id: CKRecord.ID
        let record: CKRecord
        do {
            try validate(key: key, payload: payload, schemaVersion: schemaVersion)
            id = CloudRecordCodec.recordID(key: key, scope: scope)
            guard revision.scopeID == scope.id, revision.key == key else { throw CloudFailure.revisionMismatch }
            record = try CloudRecordCodec.restore(revision)
            guard record.recordID == id, record.recordType == Self.recordType,
                  CloudRecordCodec.restoredVersionMatches(record, changeTag: record.recordChangeTag, revision.serverVersion)
            else { throw CloudFailure.revisionMismatch }
            record["payload"] = payload as CKRecordValue
            record["schemaVersion"] = schemaVersion as CKRecordValue
            try await verifyAccount(scope)
        } catch {
            if reportingDispatch { throw CloudSaveNotDispatched(LearnerRecordLifecycle.failure(error)) }
            throw error
        }
        do {
            // This path is update-only and retains the loaded change tag.
            let result = try await database.modifyRecords(
                saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false
            )
            guard let save = result.saveResults[id] else { throw CloudFailure.malformedRecord }
            let saved = try save.get()
            try await verifyAccount(scope)
            return .saved(try CloudRecordCodec.decode(saved, key: key, scope: scope))
        } catch let error as CKError where error.code == .serverRecordChanged {
            try await verifyAccount(scope)
            guard let server = error.serverRecord else { throw CloudFailure.malformedRecord }
            // A lifecycle record of another generation, or a cleared one, is not a merge base for this revision.
            if let decoded = try? CloudRecordCodec.decode(server, key: key, scope: scope),
               decoded.revision.sameLifecyclePair(as: revision) {
                return .conflict(server: decoded)
            }
            if server[LearnerRecordField.version] is String { return .conflict(server: nil) }
            throw CloudFailure.malformedRecord
        } catch let error as CKError where error.code == .unknownItem {
            try await verifyAccount(scope)
            return .conflict(server: nil)
        } catch {
            throw mappedFailure(error)
        }
    }

    func verifyAccount(_ scope: CloudScope) async throws {
        let state = try await accountState()
        guard case let .available(accountID) = state else { throw CloudFailure.iCloudUnavailable(state) }
        guard accountID == scope.iCloudAccountID else { throw CloudFailure.accountChanged }
        try Task.checkCancellation()
    }
}

enum CloudRecordCodec {
    static func recordID(key: String, scope: CloudScope) -> CKRecord.ID {
        CKRecord.ID(recordName: digest(["record-v1", scope.id, key]))
    }

    static func decode(_ record: CKRecord, key: String, scope: CloudScope) throws -> VersionedRecord {
        try decode(record, changeTag: record.recordChangeTag, key: key, scope: scope)
    }

    /// `changeTag` is always the record's own `recordChangeTag`; it's a parameter only so tests can supply one offline.
    static func decode(_ record: CKRecord, changeTag: String?, key: String, scope: CloudScope) throws -> VersionedRecord {
        guard record.recordType == CloudKitRecordStore.recordType,
              record.recordID == recordID(key: key, scope: scope),
              let serverVersion = serverVersion(of: record, changeTag: changeTag),
              let payload = record["payload"] as? Data,
              let schema = record["schemaVersion"] as? NSNumber,
              schema.intValue > 0, schema.doubleValue == Double(schema.intValue),
              payload.count <= 512 * 1_024 else {
            throw CloudFailure.malformedRecord
        }
        if LearnerRecordCodec.isLifecycleRecord(record), !LearnerRecordCodec.isExactlyActive(record, key: key, scope: scope) {
            throw CloudFailure.malformedRecord
        }
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return VersionedRecord(
            payload: payload, schemaVersion: schema.intValue,
            revision: CloudRevision(scopeID: scope.id, key: key, systemFields: archiver.encodedData,
                                    generation: record[LearnerRecordField.generation] as? String,
                                    version: record[LearnerRecordField.version] as? String,
                                    serverVersion: serverVersion)
        )
    }

    /// The record's verified server version: its own record type, record ID (name, zone and zone owner) and change tag.
    static func serverVersion(of record: CKRecord, changeTag: String?) -> ServerRecordVersion? {
        ServerRecordVersion(recordType: record.recordType, recordName: record.recordID.recordName,
                            zoneName: record.recordID.zoneID.zoneName, zoneOwner: record.recordID.zoneID.ownerName,
                            changeTag: changeTag)
    }

    /// Restored system fields must carry a well-formed change tag and, when the revision recorded its server version,
    /// exactly that version: an update's condition is always the version its caller compared. A revision persisted
    /// before server versions were recorded still updates under its own tag.
    static func restoredVersionMatches(_ record: CKRecord, changeTag: String?, _ expected: ServerRecordVersion?) -> Bool {
        guard let restored = serverVersion(of: record, changeTag: changeTag) else { return false }
        return expected.map { $0 == restored } ?? true
    }

    static func restore(_ revision: CloudRevision) throws -> CKRecord {
        do {
            let unarchiver = try NSKeyedUnarchiver(forReadingFrom: revision.systemFields)
            unarchiver.requiresSecureCoding = true
            unarchiver.decodingFailurePolicy = .setErrorAndReturn
            defer { unarchiver.finishDecoding() }
            guard let record = CKRecord(coder: unarchiver), unarchiver.error == nil else {
                throw CloudFailure.revisionMismatch
            }
            return record
        } catch {
            throw CloudFailure.revisionMismatch
        }
    }
}

func mappedFailure(_ error: any Error) -> any Error {
    if error is CancellationError { return CancellationError() }
    if let failure = error as? CloudFailure { return failure }
    guard let error = error as? CKError else {
        return CloudFailure.recoverable(.accountCheck, retryAfter: nil)
    }
    let retry = error.retryAfterSeconds
    switch error.code {
    case .networkUnavailable, .networkFailure:
        return CloudFailure.recoverable(.network, retryAfter: retry)
    case .serviceUnavailable, .zoneBusy:
        return CloudFailure.recoverable(.serviceUnavailable, retryAfter: retry)
    case .requestRateLimited:
        return CloudFailure.recoverable(.rateLimited, retryAfter: retry)
    case .quotaExceeded:
        return CloudFailure.recoverable(.quotaExceeded, retryAfter: retry)
    case .operationCancelled:
        return CloudFailure.recoverable(.operationCancelled, retryAfter: retry)
    case .notAuthenticated:
        return CloudFailure.iCloudUnavailable(.noAccount)
    case .missingEntitlement, .badContainer, .badDatabase, .invalidArguments, .serverRejectedRequest:
        return CloudFailure.notProvisioned
    case .permissionFailure:
        return CloudFailure.permissionDenied
    case .accountTemporarilyUnavailable:
        return CloudFailure.iCloudUnavailable(.temporarilyUnavailable)
    default:
        return CloudFailure.cloudKit(code: error.errorCode)
    }
}
