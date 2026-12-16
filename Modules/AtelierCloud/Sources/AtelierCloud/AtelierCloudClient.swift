import Foundation

/// Account-gated transport only: the app owns durable local state and semantic three-way merges.
public actor AtelierCloudClient {
    private let store: any PrivateCloudRecordStore
    private var storeID: String?
    private var account: CloudAccountState?
    private var generation: UInt64 = 0
    /// Lifecycle memberships this device may sync, by scope ID and record key. Each adoption has its own token, so an
    /// operation admitted under one adoption can't continue under a later one, even of the same generation.
    private struct Adoption { let membership: LearnerSyncMembership; let token: UInt64 }
    private var memberships: [String: Adoption] = [:]
    private var adoptions: UInt64 = 0

    public init(store: any PrivateCloudRecordStore) {
        self.store = store
    }

    /// Verifies only the current device iCloud account for this store.
    @discardableResult
    public func refreshAccount(storeID: String) async throws -> CloudAccountState {
        guard !storeID.isEmpty, storeID.utf8.count <= 1_024 else { throw CloudFailure.invalidStoreID }
        generation &+= 1
        let requestGeneration = generation
        self.storeID = storeID
        account = nil
        let result = try await readAccount(storeID: storeID)
        guard requestGeneration == generation else { throw CloudFailure.accountChanged }
        account = result
        return result
    }

    /// Allows normal sync of this lifecycle generation. Pass only a membership from `LearnerRecordLifecycle.activate`
    /// or `join`. Without one, lifecycle records are refused (`.revisionMismatch`), so no stale local work is merged
    /// into or saved over another generation. Records outside the lifecycle are unaffected.
    public func adopt(_ membership: LearnerSyncMembership) {
        adoptions &+= 1
        memberships[membershipKey(membership.scopeID, membership.key)] = Adoption(membership: membership, token: adoptions)
    }

    /// Stops normal sync of any generation for this scope and key, for example after Turn Off or a removal. An operation
    /// already past its account check fails without dispatching; one already dispatched can't be retracted, but is never
    /// acknowledged.
    public func endMembership(scopeID: String, key: String) {
        memberships[membershipKey(scopeID, key)] = nil
    }

    /// Immediately invalidate in-flight results when an iCloud account notification arrives.
    public func invalidateAccount() {
        generation &+= 1
        account = nil
    }

    public func load(key: String, scope: CloudScope) async throws -> VersionedRecord? {
        try validate(key: key)
        let admission = adoptionToken(scope: scope, key: key)
        let requestGeneration = try await verify(scope: scope)
        guard adoptionToken(scope: scope, key: key) == admission else { throw CloudFailure.revisionMismatch }
        try Task.checkCancellation()
        let record = try await store.load(key: key, scope: scope)
        try await verifyAfterOperation(scope: scope, generation: requestGeneration)
        guard adoptionToken(scope: scope, key: key) == admission else { throw CloudFailure.revisionMismatch }
        if let record {
            guard record.revision.scopeID == scope.id, record.revision.key == key else { throw CloudFailure.revisionMismatch }
            _ = try admit(record.revision, scope: scope, key: key)
        }
        return record
    }

    public func save(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
        revision: CloudRevision
    ) async throws -> CloudSaveResult {
        try await save(payload: payload, schemaVersion: schemaVersion, key: key, scope: scope,
                       revision: revision, reportingDispatch: false)
    }

    /// Performs the same conditional update, distinguishing a proven pre-dispatch refusal from an unknown outcome.
    public func saveReportingDispatch(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
        revision: CloudRevision
    ) async throws -> CloudSaveResult {
        try await save(payload: payload, schemaVersion: schemaVersion, key: key, scope: scope,
                       revision: revision, reportingDispatch: true)
    }

    private func save(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
        revision: CloudRevision, reportingDispatch: Bool
    ) async throws -> CloudSaveResult {
        let admission: UInt64?
        let requestGeneration: UInt64
        do {
            try validate(key: key, payload: payload, schemaVersion: schemaVersion)
            guard revision.scopeID == scope.id, revision.key == key else { throw CloudFailure.revisionMismatch }
            admission = try admit(revision, scope: scope, key: key)
            requestGeneration = try await verify(scope: scope)
            // Ended or re-adopted while the account was checked: this operation belongs to the earlier decision.
            guard adoptionToken(scope: scope, key: key) == admission else { throw CloudFailure.revisionMismatch }
            try Task.checkCancellation()
        } catch {
            if reportingDispatch { throw CloudSaveNotDispatched(LearnerRecordLifecycle.failure(error)) }
            throw error
        }
        let result: CloudSaveResult
        if reportingDispatch {
            result = try await store.saveReportingDispatch(payload: payload, schemaVersion: schemaVersion, key: key, scope: scope,
                                                           revision: revision)
        } else {
            result = try await store.save(payload: payload, schemaVersion: schemaVersion, key: key, scope: scope, revision: revision)
        }
        try await verifyAfterOperation(scope: scope, generation: requestGeneration)
        // Already submitted work can't be retracted, but it never acknowledges into a later membership.
        guard adoptionToken(scope: scope, key: key) == admission else { throw CloudFailure.revisionMismatch }
        switch result {
        case .saved(let saved):
            guard saved.revision.scopeID == scope.id, saved.revision.key == key else {
                throw CloudFailure.revisionMismatch
            }
            // The save edits only payload and schema, so the record must still carry the revision's exact pair.
            guard saved.schemaVersion == schemaVersion, saved.payload == payload,
                  saved.revision.sameLifecyclePair(as: revision) else {
                throw CloudFailure.malformedRecord
            }
            // CloudKit gives every save a new change tag: a reply at the submitted version is not this save.
            guard !saved.revision.isSameVersion(as: revision) else { throw CloudFailure.malformedRecord }
        case .conflict(let server?) where !server.revision.sameLifecyclePair(as: revision):
            // Another generation, or the same generation under another version, is never a merge base.
            return .conflict(server: nil)
        case .conflict:
            break
        }
        return result
    }

    /// For `LearnerRecordLifecycle`: verifies `scope` is the current device iCloud scope. The returned value changes
    /// whenever accounts are refreshed or invalidated.
    public func verifyCurrent(scope: CloudScope) async throws -> CloudScopeCheck {
        CloudScopeCheck(token: try await verify(scope: scope))
    }

    private func membershipKey(_ scopeID: String, _ key: String) -> String { digest([scopeID, key]) }

    private func adoptionToken(scope: CloudScope, key: String) -> UInt64? {
        memberships[membershipKey(scope.id, key)]?.token
    }

    /// With an adopted membership, only its exact (generation, version) pair is admitted, never an unversioned record.
    /// Without one, only records outside the lifecycle are (the unchanged path for other callers).
    private func admit(_ revision: CloudRevision, scope: CloudScope, key: String) throws -> UInt64? {
        if let adoption = memberships[membershipKey(scope.id, key)] {
            guard revision.generation == adoption.membership.generation, revision.version == adoption.membership.version else {
                throw CloudFailure.revisionMismatch
            }
            return adoption.token
        }
        guard revision.generation == nil, revision.version == nil else { throw CloudFailure.revisionMismatch }
        return nil
    }

    private func readAccount(storeID: String) async throws -> CloudAccountState {
        let iCloud = try await store.accountState()
        let scope: CloudScope?
        if case let .available(accountID) = iCloud {
            guard !accountID.isEmpty else { throw CloudFailure.recoverable(.accountCheck, retryAfter: nil) }
            scope = CloudScope(iCloudAccountID: accountID, storeID: storeID)
        } else {
            scope = nil
        }
        return CloudAccountState(iCloud: iCloud, scope: scope)
    }

    private func verify(scope: CloudScope) async throws -> UInt64 {
        let requestGeneration = generation
        guard let storeID, let account else { throw CloudFailure.accountChanged }
        let current = try await readAccount(storeID: storeID)
        guard requestGeneration == generation else { throw CloudFailure.accountChanged }
        guard case .available = current.iCloud else {
            self.account = current
            throw CloudFailure.iCloudUnavailable(current.iCloud)
        }
        guard current.scope == scope, account.scope == scope else {
            self.account = current
            throw CloudFailure.accountChanged
        }
        return requestGeneration
    }

    private func verifyAfterOperation(scope: CloudScope, generation: UInt64) async throws {
        guard self.generation == generation else { throw CloudFailure.accountChanged }
        let checkedGeneration = try await verify(scope: scope)
        guard checkedGeneration == generation else { throw CloudFailure.accountChanged }
    }
}
