import Foundation

/// Account-gated transport only: the app owns durable local state and semantic three-way merges.
public actor AtelierCloudClient {
    private let identityProvider: any AppleIdentityChecking
    private let store: any PrivateCloudRecordStore
    private var identity: AppleIdentity?
    private var storeID: String?
    private var account: CloudAccountState?
    private var generation: UInt64 = 0

    public init(identityProvider: any AppleIdentityChecking, store: any PrivateCloudRecordStore) {
        self.identityProvider = identityProvider
        self.store = store
    }

    /// Passing nil signs out locally. An account switch invalidates all previously issued scopes.
    @discardableResult
    public func refreshAccount(identity: AppleIdentity?, storeID: String) async throws -> CloudAccountState {
        guard !storeID.isEmpty, storeID.utf8.count <= 1_024 else { throw CloudFailure.invalidStoreID }
        generation &+= 1
        let requestGeneration = generation
        self.identity = identity
        self.storeID = storeID
        account = nil
        let result = try await readAccount(identity: identity, storeID: storeID)
        guard requestGeneration == generation else { throw CloudFailure.accountChanged }
        account = result
        return result
    }

    /// Immediately invalidate in-flight results when a revocation/account notification arrives.
    public func invalidateAccount() {
        generation &+= 1
        account = nil
    }

    public func load(key: String, scope: CloudScope) async throws -> VersionedRecord? {
        try validate(key: key)
        let requestGeneration = try await verify(scope: scope)
        let record = try await store.load(key: key, scope: scope)
        try await verifyAfterOperation(scope: scope, generation: requestGeneration)
        return record
    }

    public func save(
        payload: Data, schemaVersion: Int, key: String, scope: CloudScope,
        revision: CloudRevision?
    ) async throws -> CloudSaveResult {
        try validate(key: key, payload: payload, schemaVersion: schemaVersion)
        if let revision, revision.scopeID != scope.id || revision.key != key {
            throw CloudFailure.revisionMismatch
        }
        let requestGeneration = try await verify(scope: scope)
        let result = try await store.save(
            payload: payload, schemaVersion: schemaVersion, key: key, scope: scope, revision: revision
        )
        try await verifyAfterOperation(scope: scope, generation: requestGeneration)
        if case .saved(let saved) = result {
            guard saved.revision.scopeID == scope.id, saved.revision.key == key else {
                throw CloudFailure.revisionMismatch
            }
            guard saved.schemaVersion == schemaVersion, saved.payload == payload else {
                throw CloudFailure.malformedRecord
            }
        }
        return result
    }

    private func readAccount(identity: AppleIdentity?, storeID: String) async throws -> CloudAccountState {
        let apple = try await credentialState(identity: identity)
        // A definitive Apple revocation must not wait for, or be hidden by, iCloud.
        if apple == .revoked {
            return CloudAccountState(apple: apple, iCloud: .couldNotDetermine, scope: nil)
        }
        let iCloud = try await store.accountState()
        let scope: CloudScope?
        if let identity, apple == .authorized, case let .available(accountID) = iCloud {
            scope = CloudScope(identity: identity, iCloudAccountID: accountID, storeID: storeID)
        } else {
            scope = nil
        }
        return CloudAccountState(apple: apple, iCloud: iCloud, scope: scope)
    }

    private func credentialState(identity: AppleIdentity?) async throws -> AppleCredentialState {
        guard let identity else { return .signedOut }
        return try await identityProvider.credentialState(for: identity)
    }

    private func verify(scope: CloudScope) async throws -> UInt64 {
        let requestGeneration = generation
        guard let storeID, let account else { throw CloudFailure.accountChanged }
        let current = try await readAccount(identity: identity, storeID: storeID)
        guard requestGeneration == generation else { throw CloudFailure.accountChanged }
        guard current.apple == .authorized else {
            self.account = current
            throw CloudFailure.appleCredential(current.apple)
        }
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
