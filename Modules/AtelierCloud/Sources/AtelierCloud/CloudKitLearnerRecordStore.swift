import CloudKit
import Foundation

/// Lifecycle operations on the same container, private database, default zone, record type and record ID as normal
/// sync. The lifecycle brackets every call with its own account check; this adapter also checks the account itself.
extension CloudKitRecordStore: LearnerRecordStore {
    public func fetchLearnerRecord(key: String, scope: CloudScope) async throws -> LearnerRecordSnapshot? {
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
        return try LearnerRecordCodec.snapshot(record, key: key, scope: scope)
    }

    public func createLearnerRecord(_ change: LearnerRecordChange, key: String,
                                    scope: CloudScope) async throws -> LearnerWriteResult {
        do { try validate(key: key, payload: change.payload, schemaVersion: change.schemaVersion) } catch {
            throw LearnerWriteError.notSent(LearnerRecordLifecycle.failure(error))
        }
        let record = CKRecord(recordType: Self.recordType, recordID: CloudRecordCodec.recordID(key: key, scope: scope))
        return try await write(record, change, key: key, scope: scope, isCreate: true, dispatchIf: { true })
    }

    public func updateLearnerRecord(_ change: LearnerRecordChange, revision: LearnerRecordRevision, key: String,
                                    scope: CloudScope,
                                    dispatchIf: @escaping @Sendable () -> Bool) async throws -> LearnerWriteResult {
        let record: CKRecord
        do {
            try validate(key: key, payload: change.payload, schemaVersion: change.schemaVersion)
            guard revision.scopeID == scope.id, revision.key == key else { throw CloudFailure.revisionMismatch }
            record = try LearnerRecordCodec.restore(revision)
            guard record.recordID == CloudRecordCodec.recordID(key: key, scope: scope),
                  record.recordType == Self.recordType,
                  CloudRecordCodec.restoredVersionMatches(record, changeTag: record.recordChangeTag, revision.serverVersion) else {
                throw CloudFailure.revisionMismatch
            }
        } catch {
            throw LearnerWriteError.notSent(LearnerRecordLifecycle.failure(error))
        }
        return try await write(record, change, key: key, scope: scope, isCreate: false, dispatchIf: dispatchIf)
    }

    private func write(_ record: CKRecord, _ change: LearnerRecordChange, key: String, scope: CloudScope,
                       isCreate: Bool, dispatchIf: @Sendable () -> Bool) async throws -> LearnerWriteResult {
        LearnerRecordCodec.apply(change, to: record)
        do {
            try await verifyAccount(scope)
        } catch {
            throw LearnerWriteError.notSent(LearnerRecordLifecycle.failure(mappedFailure(error)))
        }
        guard dispatchIf() else { throw LearnerWriteError.dispatchRefused }
        let serverRecord: CKRecord
        do {
            // One record, one conditional save: create-only without a change tag, compare-and-set with one.
            let result = try await database.modifyRecords(
                saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false
            )
            guard let save = result.saveResults[record.recordID] else {
                throw LearnerWriteError.uncertain(.malformedRecord)
            }
            let saved = try save.get()
            try await verifyAccount(scope)
            return .saved(try LearnerRecordCodec.snapshot(saved, key: key, scope: scope))
        } catch let error as CKError where error.code == .serverRecordChanged {
            guard let server = error.serverRecord else { throw LearnerWriteError.uncertain(.malformedRecord) }
            serverRecord = server
        } catch let error as CKError where error.code == .unknownItem && !isCreate {
            return .missing
        } catch let error as LearnerWriteError {
            throw error
        } catch {
            throw LearnerWriteError.uncertain(LearnerRecordLifecycle.failure(mappedFailure(error)))
        }
        do {
            try await verifyAccount(scope)
            return .conflict(try LearnerRecordCodec.snapshot(serverRecord, key: key, scope: scope))
        } catch {
            // Dispatched and rejected, but the rejection can't be used: report it as uncertain, never as not sent.
            throw LearnerWriteError.uncertain(LearnerRecordLifecycle.failure(mappedFailure(error)))
        }
    }
}

enum LearnerRecordCodec {
    /// A server record: type, record ID and change tag must match before any field is interpreted.
    static func snapshot(_ record: CKRecord, key: String, scope: CloudScope) throws -> LearnerRecordSnapshot {
        try snapshot(record, changeTag: record.recordChangeTag, key: key, scope: scope)
    }

    /// `changeTag` is always the record's own `recordChangeTag`; it's a parameter only so tests can supply one offline.
    static func snapshot(_ record: CKRecord, changeTag: String?, key: String, scope: CloudScope) throws -> LearnerRecordSnapshot {
        guard record.recordType == CloudKitRecordStore.recordType,
              record.recordID == CloudRecordCodec.recordID(key: key, scope: scope),
              let serverVersion = CloudRecordCodec.serverVersion(of: record, changeTag: changeTag) else {
            throw CloudFailure.malformedRecord
        }
        return snapshot(fieldsOf: record, systemFields: systemFields(of: record), serverVersion: serverVersion, key: key,
                        scope: scope)
    }

    /// A record carrying any lifecycle field is a lifecycle record; normal sync accepts it only in the exact active shape.
    static func isLifecycleRecord(_ record: CKRecord) -> Bool {
        !Set(record.allKeys()).isDisjoint(with: [LearnerRecordField.format, LearnerRecordField.version, LearnerRecordField.generation])
    }

    static func isExactlyActive(_ record: CKRecord, key: String, scope: CloudScope) -> Bool {
        if case .active = LearnerRecordLifecycle.classify(snapshot(fieldsOf: record, systemFields: Data(), key: key, scope: scope)) {
            return true
        }
        return false
    }

    static func snapshot(fieldsOf record: CKRecord, systemFields: Data, serverVersion: ServerRecordVersion? = nil, key: String,
                         scope: CloudScope) -> LearnerRecordSnapshot {
        LearnerRecordSnapshot(
            revision: LearnerRecordRevision(scopeID: scope.id, key: key, systemFields: systemFields,
                                            presentKeys: record.allKeys(), serverVersion: serverVersion),
            fields: fields(of: record))
    }

    static func fields(of record: CKRecord) -> LearnerRecordFields {
        var fields = LearnerRecordFields()
        func integer(_ key: String) -> Int? {
            guard let value = record[key] else { return nil }
            guard let number = value as? NSNumber, number.doubleValue == Double(number.intValue) else {
                fields.malformedKeys.append(key)
                return nil
            }
            return number.intValue
        }
        func string(_ key: String) -> String? {
            guard let value = record[key] else { return nil }
            guard let text = value as? String else { fields.malformedKeys.append(key); return nil }
            return text
        }
        fields.format = integer(LearnerRecordField.format)
        fields.version = string(LearnerRecordField.version)
        fields.generation = string(LearnerRecordField.generation)
        fields.schemaVersion = integer(LearnerRecordField.schemaVersion)
        if let value = record[LearnerRecordField.payload] {
            if let data = value as? Data { fields.payload = data } else { fields.malformedKeys.append(LearnerRecordField.payload) }
        }
        return fields
    }

    /// Sets each given value and sets every removed key to nil, so each is a locally edited key of the save.
    static func apply(_ change: LearnerRecordChange, to record: CKRecord) {
        if let format = change.format { record[LearnerRecordField.format] = format as CKRecordValue }
        if let version = change.version { record[LearnerRecordField.version] = version as CKRecordValue }
        if let generation = change.generation { record[LearnerRecordField.generation] = generation as CKRecordValue }
        if let schema = change.schemaVersion { record[LearnerRecordField.schemaVersion] = schema as CKRecordValue }
        if let payload = change.payload { record[LearnerRecordField.payload] = payload as CKRecordValue }
        for key in change.removedKeys { record[key] = nil }
    }

    static func systemFields(of record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    static func restore(_ revision: LearnerRecordRevision) throws -> CKRecord {
        try CloudRecordCodec.restore(CloudRevision(scopeID: revision.scopeID, key: revision.key,
                                                   systemFields: revision.systemFields))
    }
}
