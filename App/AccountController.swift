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
    private let provider = AppleIdentityProvider()
    private var identity: AppleIdentity?
    private var client: AtelierCloudClient?
    private var cloudScope: CloudScope?
    private weak var store: StudyStore?
    private var pending: Task<Void, Never>?
    private var verificationGeneration = UUID()
    private var queuedSync: UUID?
    private let configurationOverride: Bool?
    private let loadSavedIdentity: () throws -> String?
    init(client: AtelierCloudClient? = nil, identity: AppleIdentity? = nil, configured: Bool? = nil,
         loadSavedIdentity: @escaping () throws -> String? = IdentityKeychain.load) {
        self.client = client
        self.identity = identity
        configurationOverride = configured
        self.loadSavedIdentity = loadSavedIdentity
    }
    var configured: Bool {
        if let configurationOverride { return configurationOverride }
        let value = Bundle.main.object(forInfoDictionaryKey: "AtelierCloudEnabled")
        return (value as? Bool) == true || (value as? NSString)?.boolValue == true
    }
    func attach(_ store: StudyStore, onGuestReady: @MainActor () -> Void = {}) async {
        guard self.store == nil else { return }
        self.store = store
        guard configured else {
            onGuestReady()
            return
        }
        do {
            if identity == nil, let user = try loadSavedIdentity() { identity = try AppleIdentity(userID: user) }
            signedIn = identity != nil
            enabled = UserDefaults.standard.bool(forKey: "privateSyncEnabled")
            // A fresh guest can see the guide before CloudKit verification completes.
            if !signedIn { onGuestReady() }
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
        guard configured else { return }
        do {
            let authorization = try result.get()
            let newIdentity = try provider.identity(from: authorization)
            try IdentityKeychain.save(newIdentity.userID)
            identity = newIdentity
            signedIn = true
            await invalidate()
            await refresh()
        } catch { store?.error = error.localizedDescription }
    }
    func setEnabled(_ value: Bool) async {
        enabled = value
        UserDefaults.standard.set(value, forKey: "privateSyncEnabled")
        if value { await refresh() }
        else {
            pending?.cancel()
            store?.syncMessage = "Sync paused · work is saved in this local profile"
        }
    }
    func signOut() async {
        do {
            try IdentityKeychain.clear()
            identity = nil
            signedIn = false
            appleStatus = "Signed out"
            iCloudStatus = "Sync paused"
            await invalidate()
        } catch { store?.error = error.localizedDescription }
    }
    func invalidate() async {
        verificationGeneration = UUID()
        pending?.cancel()
        ready = false
        cloudScope = nil
        do { try store?.activate("guest") } catch { store?.error = error.localizedDescription }
        store?.syncMessage = "Accounts changed · previous profile isolated; local guest study available"
        await client?.invalidateAccount()
    }
    func accountNotification() async {
        await invalidate()
        await refresh()
    }
    func refresh() async {
        guard let client, let store else { return }
        let token = UUID()
        verificationGeneration = token
        ready = false
        do {
            let state = try await client.refreshAccount(identity: identity, storeID: "atelier-learner-v1")
            guard token == verificationGeneration else { return }
            appleStatus = appleLabel(state.apple)
            iCloudStatus = cloudLabel(state.iCloud)
            signedIn = state.apple == .authorized
            if let scope = state.scope {
                cloudScope = scope
                if store.scope != scope.id { try store.activate(scope.id) }
                ready = true
                store.syncMessage = enabled ? "Accounts verified · syncing…" : "Private profile · sync paused"
                if enabled { await sync() }
            } else {
                cloudScope = nil
                if store.scope != "guest" { try store.activate("guest") }
                store.syncMessage = "Sync unavailable · previous profile isolated; guest study available"
            }
        } catch {
            guard token == verificationGeneration else { return }
            ready = false
            iCloudStatus = "Account check unavailable"
            store.syncMessage = "Not synced · account verification failed; existing offline work is preserved"
            store.error = error.localizedDescription
        }
    }
    func schedule() {
        guard enabled, ready, store?.syncing == false else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            await self?.sync()
        }
    }
    func sync() async {
        guard enabled, ready, let store else { return }
        let token = verificationGeneration
        if store.syncing {
            queuedSync = token
            return
        }
        queuedSync = nil
        store.syncing = true
        defer { store.syncing = false }
        await syncVerifiedProfile(token: token)
        while let next = queuedSync, next == verificationGeneration {
            queuedSync = nil
            // A notification can cancel the delayed task that owned the previous sync.
            await Task { await syncVerifiedProfile(token: next) }.value
        }
    }

    private func syncVerifiedProfile(token: UUID) async {
        guard token == verificationGeneration, enabled, ready,
              let client, let scope = cloudScope, let store, let curriculum = store.curriculum else { return }
        let generation = store.generation
        do {
            let base = try store.loadSyncBase().map { try JSONDecoder().decode(SyncBase.self, from: $0) }
            var remote = try await client.load(key: "learner", scope: scope)
            guard token == verificationGeneration, generation == store.generation else { return }
            if remote == nil && base != nil { throw SyncError.remoteDeleted }
            for _ in 0..<3 {
                try Task.checkCancellation()
                if let remote {
                    guard CloudProjection.readableSchemas.contains(remote.schemaVersion) else { throw SyncError.newerSchema }
                    let minimal = try JSONDecoder().decode(Replica.self, from: remote.payload)
                    try store.merge(CloudProjection.receive(minimal, curriculum: curriculum, local: store.replica,
                                                            schemaVersion: remote.schemaVersion), expectedGeneration: generation)
                }
                let payload = try JSONEncoder().encode(CloudProjection.export(store.replica, curriculum: curriculum))
                let result = try await client.save(payload: payload, schemaVersion: CloudProjection.schema, key: "learner", scope: scope, revision: remote?.revision)
                guard token == verificationGeneration, generation == store.generation else { return }
                switch result {
                case .saved(let saved):
                    let acknowledged = try JSONDecoder().decode(Replica.self, from: saved.payload)
                    try store.saveSyncBase(JSONEncoder().encode(SyncBase(payload: saved.payload, revision: saved.revision)))
                    if acknowledged.entries == (try CloudProjection.export(store.replica, curriculum: curriculum)).entries {
                        store.syncMessage = "Synced to private iCloud · \(Date().formatted(date: .omitted, time: .shortened))"
                        return
                    }
                    // Edits made while awaiting CloudKit remain local and are sent next.
                    remote = saved
                case .conflict(let server):
                    guard let server else { throw SyncError.remoteDeleted }
                    remote = server
                }
            }
            throw SyncError.busy
        } catch {
            guard token == verificationGeneration, generation == store.generation else { return }
            store.syncMessage = "Not synced · local changes remain pending"
            store.error = error.localizedDescription
            if let failure = error as? CloudFailure {
                switch failure {
                case .accountChanged, .appleCredential:
                    await invalidate()
                default: break
                }
            }
        }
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
private enum SyncError: LocalizedError {
    case remoteDeleted, newerSchema, busy
    var errorDescription: String? {
        switch self {
        case .remoteDeleted: return "The cloud record was removed. Your local work is preserved; automatic recreation is blocked to avoid restoring deleted progress."
        case .newerSchema: return "This cloud profile uses an unsupported schema. The record was not overwritten."
        case .busy: return "Other devices are still changing this profile. Local work is safe; tap Sync now again."
        }
    }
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
                } else {
                    SignInWithAppleButton(.signIn, onRequest: { request in request.requestedScopes = [] }, onCompletion: { result in
                        Task { await account.signIn(result) }
                    }).frame(height: 44)
                }
                Toggle(store.t("Sync this profile with private iCloud", "使用私有 iCloud 同步此档案"), isOn: Binding(get: { account.enabled }, set: { value in
                    Task { await account.setEnabled(value) }
                })).disabled(!account.signedIn)
                Button(store.t("Sync now", "立即同步")) { Task { await account.refresh() } }
                    .disabled(!account.enabled || store.syncing)
                if store.syncing { ProgressView() }
            } else {
                Text(store.t("This build is local-only. The owner must configure a signing team, Apple sign-in and CloudKit capabilities before enabling the Cloud build flag. See the project README.",
                             "此构建仅支持本地学习。所有者需要配置签名团队、Apple 登录和 CloudKit 功能，再启用云构建标志。请参阅项目 README。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Text(store.syncMessage).font(.footnote)
        }
    }
}
