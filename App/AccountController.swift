import AuthenticationServices
import AtelierCloud
import Security
import SwiftUI

@MainActor
final class AccountController: ObservableObject {
    @Published private(set) var appleStatus = "Not signed in"
    @Published private(set) var iCloudStatus = "Not configured · local study available"
    @Published private(set) var signedIn = false
    @Published private(set) var enabled = false
    @Published private(set) var ready = false
    @Published private(set) var enrollment: PrivateEnrollment?
    @Published private(set) var deletionStatus: PrivateDeletionStatus = .idle
    @Published private(set) var changingProfile = false
    private let provider = AppleIdentityProvider()
    private var identity: AppleIdentity?
    private var client: AtelierCloudClient?
    private var cloudScope: CloudScope?
    private weak var store: StudyStore?
    private var pending: Task<Void, Never>?
    private var accountGeneration = UUID()
    private var observedDeletedScope: String?
    private var pendingDeletionScope: String?
    private var refreshAfterProfileChange = false
    private let configurationOverride: Bool?
    private let credentials: AccountCredentialStorage
    init(client: AtelierCloudClient? = nil, identity: AppleIdentity? = nil, configured: Bool? = nil,
         credentials: AccountCredentialStorage = .keychain) {
        self.client = client
        self.identity = identity
        configurationOverride = configured
        self.credentials = credentials
    }
    var configured: Bool {
        if let configurationOverride { return configurationOverride }
        let value = Bundle.main.object(forInfoDictionaryKey: "AtelierCloudEnabled")
        return (value as? Bool) == true || (value as? NSString)?.boolValue == true
    }
    func attach(_ store: StudyStore) async {
        guard self.store == nil else { return }
        self.store = store
        guard configured else { return }
        do {
            if identity == nil, let user = try credentials.load() { identity = try AppleIdentity(userID: user) }
            signedIn = identity != nil
            enabled = UserDefaults.standard.bool(forKey: "privateSyncEnabled")
            // This constructor is intentionally never reached in the local-only build.
            if client == nil {
                let container = Bundle.main.object(forInfoDictionaryKey: "AtelierCloudContainer") as? String ?? ""
                guard !container.isEmpty else { throw CloudFailure.notProvisioned }
                client = AtelierCloudClient(identityProvider: provider, store: CloudKitRecordStore(containerIdentifier: container))
            }
            await refresh()
        } catch { store.error = error.localizedDescription }
    }
    func signIn(_ result: Result<ASAuthorization, Error>) async {
        guard configured, !changingProfile, deletionStatus != .revocationCleanup else { return }
        do {
            let authorization = try result.get()
            let newIdentity = try provider.identity(from: authorization)
            try credentials.save(newIdentity.userID)
            await invalidate()
            identity = newIdentity
            signedIn = true
            deletionStatus = .idle
            await refresh()
        } catch { store?.error = error.localizedDescription }
    }
    func setEnabled(_ value: Bool) async {
        guard !changingProfile else { return }
        enabled = value
        UserDefaults.standard.set(value, forKey: "privateSyncEnabled")
        if value { await refresh() }
        else {
            pending?.cancel()
            store?.syncMessage = "Sync paused · work is saved in this local profile"
        }
    }
    func signOut() async {
        guard !changingProfile else { return }
        do {
            try credentials.clear()
            identity = nil
            signedIn = false
            await invalidate()
            deletionStatus = .idle
            appleStatus = "Signed out"
            iCloudStatus = "Sync paused"
        } catch { store?.error = error.localizedDescription }
    }
    func invalidate() async {
        accountGeneration = UUID()
        pending?.cancel()
        ready = false
        enrollment = nil
        cloudScope = nil
        do { try store?.activate("guest") } catch { store?.error = error.localizedDescription }
        store?.syncMessage = "Accounts changed · previous profile isolated; local guest study available"
        await client?.invalidateAccount()
    }
    func accountNotification() async {
        await invalidate()
        if changingProfile { refreshAfterProfileChange = true }
        else { await refresh() }
    }
    func refresh(syncIfEnabled: Bool = true) async {
        guard !changingProfile, let client, let store else { return }
        let token = accountGeneration
        do {
            if let identity {
                for priorScope in store.verifiedProfiles(appleID: identity.userID).reversed() {
                    if try showPendingDeletion(for: priorScope, store: store) { break }
                }
            }
            let state = try await client.refreshAccount(identity: identity, storeID: "atelier-learner-v1")
            guard token == accountGeneration else { return }
            appleStatus = appleLabel(state.apple)
            iCloudStatus = cloudLabel(state.iCloud)
            signedIn = state.apple == .authorized
            if state.apple == .revoked, let identity {
                try clearRevokedIdentity(identity, store: store)
                return
            }
            ready = false
            if let scope = state.scope, let identity {
                cloudScope = scope
                store.rememberVerifiedProfile(scope: scope.id, appleID: identity.userID)
                if try showPendingDeletion(for: scope.id, store: store) {
                    if store.scope != "guest" { try store.activate("guest") }
                    return
                }
                if store.scope != scope.id { try store.activate(scope.id) }
                ready = true
                if deletionStatus == .pending || deletionStatus == .localCleanup {
                    deletionStatus = .idle
                }
                if enabled && syncIfEnabled { store.syncMessage = "Accounts verified · syncing…" }
                else if enabled { store.syncMessage = "Accounts verified · use Sync now to check progress" }
                else { store.syncMessage = "Private profile · sync paused" }
                if enabled && syncIfEnabled { await sync() }
            } else {
                cloudScope = nil
                enrollment = nil
                if store.scope != "guest" { try store.activate("guest") }
                store.syncMessage = "Sync unavailable · previous profile isolated; guest study available"
            }
        } catch {
            guard token == accountGeneration else { return }
            ready = false
            iCloudStatus = "Account check unavailable"
            store.syncMessage = "Not synced · account verification failed; existing offline work is preserved"
            store.error = error.localizedDescription
        }
    }
    func schedule() {
        guard enabled, ready, enrollment == nil, !changingProfile, store?.syncing == false else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            await self?.sync()
        }
    }
    func sync() async {
        guard enabled, ready, !changingProfile, let client, let context = context(), let store,
              store.scope == context.scope.id, let curriculum = store.curriculum, !store.syncing else { return }
        store.syncing = true
        defer { store.syncing = false }
        let scope = context.scope
        let generation = store.generation
        do {
            let bound = try store.cloudGeneration()
            var remote = try await client.load(key: PrivateCloudProfile.key, scope: scope)
            for _ in 0..<3 {
                try check(context)
                guard generation == store.generation, enabled, try store.cloudGeneration() == bound else { throw StoreError.accountChanged }
                switch try remote.map(PrivateCloudProfile.init(record:)) {
                case nil:
                    guard bound == nil, observedDeletedScope != scope.id, try store.loadSyncBase() == nil else {
                        throw PrivateCloudError.missingRecord
                    }
                    requireEnrollment(.firstProfile, store: store)
                    return
                case .deleted:
                    observedDeletedScope = scope.id
                    try store.purgeCloudProfile(scope.id)
                    requireEnrollment(.startAfterDeletion, store: store)
                    return
                case .legacy:
                    guard bound == nil, observedDeletedScope != scope.id else { throw PrivateCloudError.profileChanged }
                    requireEnrollment(.join, store: store)
                    return
                case .active(let cloudGeneration, let minimal):
                    guard cloudGeneration == bound else {
                        try store.activate("guest")
                        requireEnrollment(.join, store: store)
                        return
                    }
                    try store.merge(CloudProjection.receive(minimal, curriculum: curriculum, local: store.replica),
                                    expectedGeneration: generation)
                }
                guard let bound else { throw PrivateCloudError.invalidRecord }
                let projection = try CloudProjection.export(store.replica, curriculum: curriculum)
                let result = try await save(.active(bound, projection), replacing: remote, client: client, context: context)
                guard generation == store.generation, try store.cloudGeneration() == bound else { throw StoreError.accountChanged }
                switch result {
                case .saved(let saved):
                    guard case .active(bound, let acknowledged) = try PrivateCloudProfile(record: saved) else {
                        throw PrivateCloudError.invalidRecord
                    }
                    try acknowledge(saved, store: store)
                    if acknowledged.entries == (try CloudProjection.export(store.replica, curriculum: curriculum)).entries {
                        enrollment = nil
                        store.syncMessage = "Synced to private iCloud · \(Date().formatted(date: .omitted, time: .shortened))"
                        return
                    }
                    // Edits made while awaiting CloudKit remain local and are sent next.
                    remote = saved
                case .conflict(let server):
                    guard let server else { throw PrivateCloudError.missingRecord }
                    remote = server
                }
            }
            throw PrivateCloudError.busy
        } catch {
            guard isCurrent(context) else { return }
            store.syncMessage = "Not synced · local changes remain pending"
            if let failure = error as? CloudFailure {
                switch failure {
                case .appleCredential(.revoked):
                    do { try clearRevokedIdentity(context.identity, store: store) }
                    catch { store.error = error.localizedDescription; return }
                case .accountChanged, .appleCredential:
                    await invalidate()
                default: break
                }
            }
            store.error = error.localizedDescription
        }
    }

    func enroll(_ confirmation: Confirmation) async {
        guard case .enroll(let choice) = confirmation.action, choice == enrollment, enabled, !changingProfile,
              let context = context(confirmedBy: confirmation), let client,
              let store, let curriculum = store.curriculum, !store.syncing else { return }
        changingProfile = true
        do {
            let scope = context.scope
            guard try store.pendingDeletion(for: scope.id) == nil else { throw PrivateCloudError.profileChanged }
            let remote = try await client.load(key: PrivateCloudProfile.key, scope: scope)
            try check(context)
            let profile = try remote.map(PrivateCloudProfile.init(record:))
            let accepted: VersionedRecord
            switch (choice, profile) {
            case (.join, .active):
                guard let remote else { throw PrivateCloudError.invalidRecord }
                accepted = remote
            case (.join, .legacy(let projection, let schema)):
                guard try store.cloudGeneration(for: scope.id) == nil, observedDeletedScope != scope.id else {
                    throw PrivateCloudError.profileChanged
                }
                // Re-encode only the verified server snapshot, never the device's unbound replica.
                let verified = try CloudProjection.receive(projection, curriculum: curriculum, local: Replica(), schemaVersion: schema)
                let normalized = try CloudProjection.export(verified, curriculum: curriculum)
                accepted = try await createProfile(with: normalized, replacing: remote, client: client, context: context)
            case (.firstProfile, nil):
                guard observedDeletedScope != scope.id, try store.cloudGeneration(for: scope.id) == nil,
                      try store.loadSyncBase(for: scope.id) == nil else {
                    throw PrivateCloudError.missingRecord
                }
                accepted = try await createProfile(with: Replica(), replacing: nil, client: client, context: context)
            case (.startAfterDeletion, .deleted):
                accepted = try await createProfile(with: Replica(), replacing: remote, client: client, context: context)
            case (.startAfterDeletion, nil):
                throw PrivateCloudError.missingRecord
            default:
                throw PrivateCloudError.profileChanged
            }
            guard case .active(let generation, let projection) = try PrivateCloudProfile(record: accepted) else {
                throw PrivateCloudError.invalidRecord
            }
            let checked = try CloudProjection.receive(projection, curriculum: curriculum, local: Replica())
            if store.scope != scope.id { try store.activate(scope.id) }
            try store.adoptCloudProfile(checked, generation: generation)
            try acknowledge(accepted, store: store)
            if observedDeletedScope == scope.id { observedDeletedScope = nil }
            enrollment = nil
            deletionStatus = .idle
            store.syncMessage = "Private profile ready · sync is on"
        } catch {
            if isCurrent(context) {
                if (error as? CloudFailure) == .appleCredential(.revoked) {
                    do { try clearRevokedIdentity(context.identity, store: store) }
                    catch { store.error = error.localizedDescription }
                } else {
                    enrollment = nil
                    store.error = error.localizedDescription
                    store.syncMessage = "Private profile not connected · use Sync now to check again"
                }
            }
        }
        await finishProfileChange()
    }

    func deletePrivateProfile(_ confirmation: Confirmation) async {
        guard confirmation.action == .delete, let context = context(confirmedBy: confirmation) else { return }
        await runDeletion(context: context, allowNewIntent: true)
    }

    func retryPrivateProfileDeletion() async {
        guard let target = pendingDeletionScope, !changingProfile else { return }
        if context()?.scope.id != target { await refresh(syncIfEnabled: false) }
        guard let context = context(), context.scope.id == target else { return }
        await runDeletion(context: context, allowNewIntent: false)
    }

    private func runDeletion(context: VerifiedContext, allowNewIntent: Bool) async {
        guard !changingProfile, let client, let store, !store.syncing else { return }
        changingProfile = true
        pending?.cancel()
        enrollment = nil
        deletionStatus = .checking
        let id = context.scope.id
        do {
            var intent: PrivateDeletionIntent
            if let saved = try store.pendingDeletion(for: id) {
                intent = saved
            } else {
                guard allowNewIntent else { throw PrivateCloudError.profileChanged }
                if let bound = try store.cloudGeneration(for: id) {
                    intent = PrivateDeletionIntent(generation: bound)
                } else {
                    let original = try await client.load(key: PrivateCloudProfile.key, scope: context.scope)
                    try check(context)
                    intent = try PrivateDeletionIntent(observed: original.map(PrivateCloudProfile.init(record:)))
                }
                try store.saveDeletion(intent, for: id)
            }
            ready = false
            pendingDeletionScope = id
            if store.scope == id { try store.activate("guest") }
            deletionStatus = intent.resolution == nil ? .pending : .localCleanup
            store.syncMessage = "Profile deletion is pending · sync paused"
            if intent.resolution == nil {
                intent.resolution = try await fence(intent, client: client, context: context)
                try store.saveDeletion(intent, for: id)
            }
            deletionStatus = .localCleanup
            try finishDeletion(intent, store: store, context: context)
            await client.invalidateAccount()
        } catch {
            if deletionStatus == .checking { deletionStatus = .notStarted }
            if isCurrent(context) {
                if (error as? CloudFailure) == .appleCredential(.revoked) {
                    do { try clearRevokedIdentity(context.identity, store: store) }
                    catch { store.error = error.localizedDescription }
                } else {
                    store.error = error.localizedDescription
                }
            }
        }
        await finishProfileChange()
    }

    private func finishProfileChange() async {
        changingProfile = false
        guard refreshAfterProfileChange else { return }
        refreshAfterProfileChange = false
        await refresh()
    }

    private struct VerifiedContext {
        let scope: CloudScope
        let identity: AppleIdentity
        let token: UUID
    }

    enum Action: Equatable {
        case delete
        case enroll(PrivateEnrollment)
    }

    struct Confirmation {
        let action: Action
        fileprivate let scope: String
        fileprivate let token: UUID
        fileprivate let cachedGeneration: UUID?
    }

    private func context() -> VerifiedContext? {
        guard signedIn, let cloudScope, let identity else { return nil }
        return VerifiedContext(scope: cloudScope, identity: identity, token: accountGeneration)
    }

    var canManagePrivateProfile: Bool { context() != nil && !changingProfile && store?.syncing == false }

    func confirmation(for action: Action) -> Confirmation? {
        guard canManagePrivateProfile, let context = context(), let store else { return nil }
        do {
            let generation = try store.cloudGeneration(for: context.scope.id)
            return Confirmation(action: action, scope: context.scope.id, token: context.token, cachedGeneration: generation)
        } catch {
            store.error = error.localizedDescription
            return nil
        }
    }

    private func context(confirmedBy confirmation: Confirmation) -> VerifiedContext? {
        guard let store else { return nil }
        do {
            guard let context = context(), context.scope.id == confirmation.scope, context.token == confirmation.token,
                  try store.cloudGeneration(for: confirmation.scope) == confirmation.cachedGeneration else {
                throw PrivateCloudError.profileChanged
            }
            return context
        } catch {
            store.error = error.localizedDescription
            return nil
        }
    }

    private func showPendingDeletion(for scope: String, store: StudyStore) throws -> Bool {
        guard let intent = try store.pendingDeletion(for: scope) else {
            pendingDeletionScope = nil
            return false
        }
        pendingDeletionScope = scope
        deletionStatus = intent.resolution == nil ? .pending : .localCleanup
        store.syncMessage = "Profile deletion is pending · sync paused"
        return true
    }

    private func isCurrent(_ context: VerifiedContext) -> Bool {
        accountGeneration == context.token && cloudScope == context.scope && identity == context.identity
    }

    private func check(_ context: VerifiedContext) throws {
        try Task.checkCancellation()
        guard isCurrent(context) else { throw StoreError.accountChanged }
    }

    private func requireEnrollment(_ choice: PrivateEnrollment, store: StudyStore) {
        enrollment = choice
        store.syncMessage = "Private profile not connected · no local work was uploaded"
    }

    private func save(_ profile: PrivateCloudProfile, replacing remote: VersionedRecord?, client: AtelierCloudClient,
                      context: VerifiedContext) async throws -> CloudSaveResult {
        try check(context)
        let result = try await client.save(payload: profile.payload(), schemaVersion: PrivateCloudProfile.schema,
                                           key: PrivateCloudProfile.key, scope: context.scope, revision: remote?.revision)
        try check(context)
        return result
    }

    private func createProfile(with projection: Replica, replacing remote: VersionedRecord?, client: AtelierCloudClient,
                               context: VerifiedContext) async throws -> VersionedRecord {
        let generation = UUID()
        let result = try await save(.active(generation, projection), replacing: remote, client: client, context: context)
        guard case .saved(let accepted) = result else { throw PrivateCloudError.profileChanged }
        guard case .active(generation, _) = try PrivateCloudProfile(record: accepted) else { throw PrivateCloudError.invalidRecord }
        return accepted
    }

    private func fence(_ intent: PrivateDeletionIntent, client: AtelierCloudClient,
                       context: VerifiedContext) async throws -> PrivateDeletionIntent.Resolution {
        var remote = try await client.load(key: PrivateCloudProfile.key, scope: context.scope)
        for _ in 0..<3 {
            try check(context)
            let observed = try remote.map(PrivateCloudProfile.init(record:))
            if let resolution = intent.observedResolution(observed) { return resolution }
            if observed == nil, intent.target != .missing { throw PrivateCloudError.missingRecord }
            guard intent.permitsFence(of: observed) else { throw PrivateCloudError.profileChanged }
            switch try await save(.deleted, replacing: remote, client: client, context: context) {
            case .saved(let saved):
                guard case .deleted = try PrivateCloudProfile(record: saved) else { throw PrivateCloudError.invalidRecord }
                return .deleted
            case .conflict(let server):
                remote = server
            }
        }
        throw PrivateCloudError.busy
    }

    private func acknowledge(_ record: VersionedRecord, store: StudyStore) throws {
        try store.saveSyncBase(JSONEncoder().encode(SyncBase(payload: record.payload, revision: record.revision)))
    }

    private func finishDeletion(_ intent: PrivateDeletionIntent, store: StudyStore, context: VerifiedContext) throws {
        try check(context)
        guard let resolution = intent.resolution else { throw PrivateCloudError.invalidRecord }
        let scope = context.scope.id
        try store.purgeCloudProfile(scope)
        try credentials.clear()
        try store.clearDeletion(for: scope)
        pendingDeletionScope = nil
        store.forgetVerifiedProfile(scope: scope, appleID: context.identity.userID)
        identity = nil
        signedIn = false
        cloudScope = nil
        accountGeneration = UUID()
        enabled = false
        UserDefaults.standard.set(false, forKey: "privateSyncEnabled")
        appleStatus = "Signed out"
        iCloudStatus = "Sync paused"
        store.syncMessage = "Local guest study available"
        deletionStatus = resolution == .deleted ? .deleted : .superseded
        if resolution == .deleted { observedDeletedScope = scope }
    }

    private func clearRevokedIdentity(_ identity: AppleIdentity, store: StudyStore) throws {
        ready = false
        signedIn = false
        enrollment = nil
        cloudScope = nil
        pending?.cancel()
        deletionStatus = .revocationCleanup
        appleStatus = appleLabel(.revoked)
        store.syncMessage = "Apple access revoked · iCloud account deletion not confirmed"
        if store.scope != "guest" { try store.activate("guest") }
        let targets = store.verifiedProfiles(appleID: identity.userID)
        for target in targets { try store.purgeCloudProfile(target) }
        try credentials.clear()
        for target in targets { store.forgetVerifiedProfile(scope: target, appleID: identity.userID) }
        self.identity = nil
        accountGeneration = UUID()
        deletionStatus = .revoked
    }
    private func appleLabel(_ state: AppleCredentialState) -> String {
        switch state {
        case .signedOut: return "Not signed in"
        case .authorized: return "Apple app sign-in authorized"
        case .revoked: return "Apple app sign-in revoked"
        case .notFound: return "Apple app sign-in not found"
        case .transferred: return "App ownership changed · sign in again"
        }
    }
    private func cloudLabel(_ state: ICloudAccountState) -> String {
        switch state {
        case .available: return "Device iCloud account available"
        case .noAccount: return "No device iCloud account"
        case .restricted: return "Device iCloud account restricted"
        case .temporarilyUnavailable: return "Device iCloud temporarily unavailable"
        case .couldNotDetermine: return "Device iCloud account could not be determined"
        }
    }
}
private struct SyncBase: Codable {
    var payload: Data
    var revision: CloudRevision
}
struct AccountCredentialStorage {
    let load: () throws -> String?
    let save: (String) throws -> Void
    let clear: () throws -> Void

    static let keychain = Self(load: IdentityKeychain.load, save: IdentityKeychain.save, clear: IdentityKeychain.clear)
}
private enum IdentityKeychain {
    private static let service = "AtelierFrancais.AppleIdentity"
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: "current-user"]
    }
    static func load() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data, let user = String(data: data, encoding: .utf8) else {
            throw KeychainError(status: status)
        }
        return user
    }
    static func save(_ user: String) throws {
        var request = query
        request[kSecValueData as String] = Data(user.utf8)
        request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(request as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: Data(user.utf8)] as CFDictionary)
            guard update == errSecSuccess else { throw KeychainError(status: update) }
        } else if status != errSecSuccess { throw KeychainError(status: status) }
    }
    static func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
private struct KeychainError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? { "The local Apple sign-in identifier could not be stored securely (Keychain \(status))." }
}
struct AccountSettingsView: View {
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    @State private var confirmDeletion = false
    @State private var confirmEnrollment = false
    @State private var confirmation: AccountController.Confirmation?

    var body: some View {
        Section(store.t("Apple account and private iCloud", "Apple 账户与私有 iCloud")) {
            Text(account.appleStatus)
            Text(account.iCloudStatus).foregroundStyle(.secondary)
            Text(store.t("App sign-in and iCloud are different. Both devices must use the same app Apple sign-in and the same device iCloud account. No hosted backend is used. Signing in opens a separate profile; guest work is not uploaded automatically.",
                         "应用登录与 iCloud 不同。两台设备必须使用相同的应用 Apple 登录以及相同的设备 iCloud 账户。不使用自建后端。登录后打开独立档案，不会自动上传访客数据。")).font(.footnote)
            Text(store.t("Only language, appearance, playback speed, built-in path/goals, built-in lesson progress and saved built-in word IDs sync. Notes, imports, lookup history, raw answers/drafts and personalized passage bodies stay on this device.",
                         "仅同步语言、外观、朗读速度、内置路径与目标、内置课程进度和内置收藏词的标识。笔记、导入内容、查词历史、原始答案与草稿、个性化文章内容仅在此设备保存。")).font(.footnote)
            if account.configured {
                if account.signedIn {
                    Button(store.t("Sign out of this app", "退出应用登录")) { Task { await account.signOut() } }
                        .disabled(account.changingProfile || deletionPending)
                } else if account.deletionStatus != .revocationCleanup {
                    SignInWithAppleButton(.signIn, onRequest: { request in request.requestedScopes = [] }, onCompletion: { result in
                        Task { await account.signIn(result) }
                    }).frame(height: 44)
                }
                Toggle(store.t("Sync this profile with private iCloud", "使用私有 iCloud 同步此档案"), isOn: Binding(get: { account.enabled }, set: { value in
                    Task { await account.setEnabled(value) }
                })).disabled(!account.signedIn || account.changingProfile || deletionPending)
                Button(store.t("Sync now", "立即同步")) { Task { await account.refresh() } }
                    .disabled(!account.enabled || store.syncing || account.changingProfile || deletionPending)
                if account.enabled, let enrollment = account.enrollment, !deletionPending {
                    Button(enrollment == .join ? store.t("Connect to the iCloud profile", "连接 iCloud 档案") :
                            store.t("Start a new profile", "创建新档案")) {
                        if let request = account.confirmation(for: .enroll(enrollment)) {
                            confirmation = request
                            confirmEnrollment = true
                        }
                    }
                    .disabled(!account.canManagePrivateProfile)
                }
                if deletionPending {
                    Button(store.t("Retry profile deletion", "重试删除档案")) { Task { await account.retryPrivateProfileDeletion() } }
                        .disabled(!account.signedIn || account.changingProfile || store.syncing)
                } else if account.deletionStatus == .revocationCleanup {
                    Button(store.t("Retry local cleanup", "重试本机清理")) { Task { await account.refresh() } }
                        .disabled(account.changingProfile)
                } else if account.signedIn {
                    Button(store.t("Delete account profile", "删除账户档案"), role: .destructive) {
                        if let request = account.confirmation(for: .delete) {
                            confirmation = request
                            confirmDeletion = true
                        }
                    }
                        .disabled(!account.canManagePrivateProfile)
                }
                if let deletionMessage { Text(deletionMessage).font(.footnote) }
                if account.deletionStatus == .deleted, let revoke = URL(string: "https://support.apple.com/102571") {
                    Link(store.t("Manage Sign in with Apple access", "管理通过 Apple 登录的访问权限"), destination: revoke)
                }
                if store.syncing || account.changingProfile { ProgressView() }
            } else {
                Text(store.t("This build is local-only. The owner must configure a signing team, Apple sign-in and CloudKit capabilities before enabling the Cloud build flag. See the project README.",
                             "此构建仅支持本地学习。所有者需要配置签名团队、Apple 登录和 CloudKit 功能，再启用云构建标志。请参阅项目 README。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Text(store.syncMessage).font(.footnote)
        }
        .confirmationDialog(store.t("Delete this account profile?", "删除此账户档案？"), isPresented: $confirmDeletion,
                            titleVisibility: .visible, presenting: confirmation) { request in
            Button(store.t("Delete profile", "删除档案"), role: .destructive) { Task { await account.deletePrivateProfile(request) } }
            Button(store.t("Cancel", "取消"), role: .cancel) {}
        } message: { _ in
            Text(store.t("This removes data and settings from your verified app and iCloud profile. Private iCloud keeps a small account-linked marker with no study data or settings so old devices cannot restore them. Other devices need a compatible app and a connection to clear their local copies. Guest study and exported backups are separate.",
                         "这会删除已验证的应用和 iCloud 档案中的数据与设置。私有 iCloud 会保留一条与账户关联、不含学习数据或设置的标记，防止旧设备恢复数据。其他设备需使用兼容版本并联网，才能清理本机副本。访客档案和已导出的备份不受影响。"))
        }
        .confirmationDialog(store.t("Connect a clean study profile?", "连接全新的学习档案？"),
                            isPresented: $confirmEnrollment, titleVisibility: .visible, presenting: confirmation) { request in
            Button(request.action == .enroll(.join) ? store.t("Connect", "连接") : store.t("Start a new profile", "创建新档案")) {
                Task { await account.enroll(request) }
            }
            Button(store.t("Cancel", "取消"), role: .cancel) {}
        } message: { request in
            Text(request.action == .enroll(.join)
                 ? store.t("Use the current iCloud profile. Old local account work won’t be merged. Guest study stays separate.",
                           "使用当前的 iCloud 档案，不合并旧的本机账户进度。访客档案不受影响。")
                 : store.t("Start with default settings and no saved words or progress. Old work won’t be copied. Guest study stays separate.",
                           "新档案使用默认设置，不含收藏单词或学习进度。不会复制旧数据，访客档案不受影响。"))
        }
    }

    private var deletionPending: Bool {
        account.deletionStatus == .pending || account.deletionStatus == .localCleanup
    }

    private var deletionMessage: String? {
        switch account.deletionStatus {
        case .idle: nil
        case .checking: store.t("Verifying this account profile…", "正在验证此账户档案…")
        case .pending: store.t("Deletion pending. The iCloud step is not confirmed. Retry when this Apple and iCloud account is available.",
                               "正在等待删除，iCloud 删除尚未确认。请在此 Apple 和 iCloud 账户可用时重试。")
        case .localCleanup: store.t("The iCloud check finished. Local cleanup is still pending.", "iCloud 检查已完成，本机清理尚未完成。")
        case .deleted: store.t("This profile was deleted and signed out. You can revoke Apple access in your account settings.",
                               "此档案已删除并退出登录。你可以在账户设置中撤销 Apple 访问权限。")
        case .superseded: store.t("Old local data was removed. A newer iCloud profile was left untouched.",
                                   "旧的本机数据已移除，较新的 iCloud 档案未更改。")
        case .revocationCleanup: store.t("Apple access was revoked. Local cleanup is pending. iCloud deletion was not confirmed.",
                                           "Apple 访问权限已撤销。本机清理尚未完成，iCloud 删除也未确认。")
        case .revoked: store.t("Apple access was revoked. Previously verified local copies were removed. iCloud deletion was not confirmed.",
                               "Apple 访问权限已撤销。之前验证过的本机副本已移除。尚未确认 iCloud 删除。")
        case .notStarted: store.t("Deletion didn’t start. Verify the account and try again.", "删除尚未开始，请验证账户后重试。")
        }
    }
}
