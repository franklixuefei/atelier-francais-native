import AuthenticationServices
import AtelierCloud
import Combine
import Network
import Security
import SwiftUI

@MainActor
final class AccountController: ObservableObject {
    typealias AccountEventDelivery = @MainActor @Sendable () async -> Void

    @Published private(set) var appleStatus = "Not signed in"
    @Published private(set) var iCloudStatus = "Not configured · local study available"
    @Published private(set) var signedIn = false
    @Published private(set) var enabled = false
    @Published private(set) var ready = false
    @Published private var pendingSyncOptIn: SyncPreferenceControl?
    private let provider = AppleIdentityProvider()
    private var identity: AppleIdentity?
    private var client: AtelierCloudClient?
    private var cloudScope: CloudScope?
    private weak var store: StudyStore?
    private var pending: Task<Void, Never>?
    private var verificationGeneration = UUID()
    private var syncPreferenceGeneration = UUID()
    private var queuedSync: UUID?
    private var syncOperation: Task<Void, Never>?
    private var networkObservation: Task<Void, Never>?
    private var networkAvailable: Bool?
    private var reconnectGeneration: UInt64 = 0
    private var reconnectRetry: ReconnectRetry?
    private var networkRetryDelay: (scopeID: String, until: ContinuousClock.Instant)?
    private var accountObservation: (signIn: UUID, subscriptions: [AnyCancellable])?
    private let configurationOverride: Bool?
    private let defaults: UserDefaults
    private let notifications: NotificationCenter
    private let dispatchAccountEvent: @Sendable (@escaping AccountEventDelivery) -> Void
    private let loadSavedIdentity: () throws -> String?
    private let saveIdentity: (String) throws -> Void
    private let clearSavedIdentity: () throws -> Void
    private let clientFactory: () throws -> AtelierCloudClient
    private let networkUpdates: () -> AsyncStream<Bool>
    private let now: () -> ContinuousClock.Instant
    private static let legacySyncPreferenceKey = "privateSyncEnabled"
    private static let consentScopeKey = "privateSyncConsentScopeID"
    private static let reauthorizationKey = "appleSignInRequiresReauthorization"

    struct SyncPreferenceControl: Equatable {
        fileprivate let decision: UUID
        fileprivate let profile: UUID?
    }

    enum SyncSettingsPresentation: Equatable {
        case preference(isOn: Bool, isAvailable: Bool, control: SyncPreferenceControl)
        case verifying(cancelID: UUID)
    }

    private enum ReconnectAction {
        case sync
        case verify(CloudScope)
    }

    private struct ReconnectRetry {
        let verification: UUID
        let profile: UUID
        let action: ReconnectAction
    }

    init(client: AtelierCloudClient? = nil, identity: AppleIdentity? = nil, configured: Bool? = nil,
         loadSavedIdentity: @escaping () throws -> String? = IdentityKeychain.load,
         saveIdentity: @escaping (String) throws -> Void = IdentityKeychain.save,
         clearSavedIdentity: @escaping () throws -> Void = IdentityKeychain.clear,
         defaults: UserDefaults = .standard,
         notifications: NotificationCenter = .default,
         dispatchAccountEvent: @escaping @Sendable (@escaping AccountEventDelivery) -> Void = { delivery in
             Task { await delivery() }
         },
         clientFactory: (() throws -> AtelierCloudClient)? = nil,
         networkUpdates: (() -> AsyncStream<Bool>)? = nil,
         now: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now }) {
        self.client = client
        self.identity = identity
        configurationOverride = configured
        self.loadSavedIdentity = loadSavedIdentity
        self.saveIdentity = saveIdentity
        self.clearSavedIdentity = clearSavedIdentity
        self.defaults = defaults
        self.notifications = notifications
        self.dispatchAccountEvent = dispatchAccountEvent
        self.clientFactory = clientFactory ?? Self.makeConfiguredClient
        self.networkUpdates = networkUpdates ?? Self.systemNetworkUpdates
        self.now = now
    }
    deinit { networkObservation?.cancel() }
    var configured: Bool {
        if let configurationOverride { return configurationOverride }
        let value = Bundle.main.object(forInfoDictionaryKey: "AtelierCloudEnabled")
        return (value as? Bool) == true || (value as? NSString)?.boolValue == true
    }
    func attach(_ store: StudyStore, onGuestReady: @MainActor () -> Void = {}) async {
        if self.store != nil {
            if self.store === store, !signedIn, store.scope == "guest" { onGuestReady() }
            return
        }
        self.store = store
        guard configured else {
            onGuestReady()
            return
        }
        do {
            // A legacy Boolean cannot establish which account pair the learner approved.
            defaults.removeObject(forKey: Self.legacySyncPreferenceKey)
            let requiresReauthorization = defaults.bool(forKey: Self.reauthorizationKey)
            // Withdrawal must remain available even if loading the saved sign-in fails.
            enabled = !requiresReauthorization && savedConsentScopeID != nil
            if requiresReauthorization {
                revokeSavedSyncDecision()
                resetLocalIdentity(status: appleLabel(.revoked))
            } else if identity == nil, let user = try loadSavedIdentity() {
                identity = try AppleIdentity(userID: user)
            }
            signedIn = identity != nil
            if signedIn, accountObservation == nil { observeAccountNotifications() }
            // A fresh guest can see the guide before CloudKit verification completes.
            if !signedIn { onGuestReady() }
            try startClientIfNeeded()
            await refresh()
        } catch { store.error = error.localizedDescription }
    }

    private func startClientIfNeeded() throws {
        guard client == nil else { return }
        client = try clientFactory()
        observeNetworkChanges()
    }

    private static func makeConfiguredClient() throws -> AtelierCloudClient {
        let container = Bundle.main.object(forInfoDictionaryKey: "AtelierCloudContainer") as? String ?? ""
        guard !container.isEmpty else { throw CloudFailure.notProvisioned }
        return AtelierCloudClient(identityProvider: AppleIdentityProvider(), store: CloudKitRecordStore(containerIdentifier: container))
    }

    func signIn(_ result: Result<ASAuthorization, Error>) async {
        guard configured else { return }
        do {
            try await completeSignIn(with: provider.identity(from: result.get()))
        } catch { store?.error = error.localizedDescription }
    }

    func completeSignIn(with newIdentity: AppleIdentity) async throws {
        guard configured else { return }
        // Explicit authorization starts a new sign-in, even for the same Apple user.
        revokeSavedSyncDecision()
        try startClientIfNeeded()
        try saveIdentity(newIdentity.userID)
        defaults.removeObject(forKey: Self.reauthorizationKey)
        identity = newIdentity
        signedIn = true
        observeAccountNotifications()
        await invalidate()
        await refresh()
    }

    var syncPreferenceControl: SyncPreferenceControl {
        SyncPreferenceControl(decision: syncPreferenceGeneration, profile: store?.generation)
    }

    var canEnableSync: Bool {
        guard ready, signedIn, let scope = cloudScope else { return false }
        return store?.scope == scope.id
    }

    var syncSettingsPresentation: SyncSettingsPresentation {
        let control = syncPreferenceControl
        if pendingSyncOptIn == control {
            return .verifying(cancelID: control.decision)
        }
        return .preference(isOn: enabled, isAvailable: enabled || canEnableSync, control: control)
    }

    @discardableResult
    func setEnabled(_ value: Bool, from control: SyncPreferenceControl) -> Task<Void, Never>? {
        guard configured, let store, control.decision == syncPreferenceGeneration else { return nil }
        if !value {
            // Withdrawal belongs to the saved decision, even if verification has fallen back to guest.
            revokeSavedSyncDecision()
            return nil
        }
        guard control.profile == store.generation, pendingSyncOptIn != control,
              !enabled, canEnableSync, let scope = cloudScope else { return nil }
        syncPreferenceGeneration = UUID()
        let request = syncPreferenceControl
        pendingSyncOptIn = request
        return Task { [weak self] in
            guard let self else { return }
            defer {
                if self.pendingSyncOptIn == request { self.discardPendingOptIn() }
            }
            guard self.canApplyOptIn(request, scope: scope) else { return }
            await self.verifyAccounts()
            guard self.canApplyOptIn(request, scope: scope) else { return }
            self.defaults.set(scope.id, forKey: Self.consentScopeKey)
            self.enabled = true
            self.pendingSyncOptIn = nil
            await self.sync()
        }
    }

    func cancelSyncOptIn(_ requestID: UUID) {
        guard let request = pendingSyncOptIn, request.decision == requestID, request == syncPreferenceControl else { return }
        discardPendingOptIn()
    }

    private func discardPendingOptIn() {
        guard pendingSyncOptIn != nil else { return }
        syncPreferenceGeneration = UUID()
        pendingSyncOptIn = nil
    }

    private func canApplyOptIn(_ request: SyncPreferenceControl, scope: CloudScope) -> Bool {
        !Task.isCancelled && !enabled && pendingSyncOptIn == request && request == syncPreferenceControl
            && canEnableSync && cloudScope == scope
    }

    private func revokeSavedSyncDecision() {
        syncPreferenceGeneration = UUID()
        pendingSyncOptIn = nil
        defaults.removeObject(forKey: Self.consentScopeKey)
        defaults.removeObject(forKey: Self.legacySyncPreferenceKey)
        enabled = false
        pending?.cancel()
        pending = nil
        syncOperation?.cancel()
        queuedSync = nil
        reconnectRetry = nil
        store?.syncMessage = "Sync paused · work is saved in this local profile"
    }

    private var savedConsentScopeID: String? {
        defaults.object(forKey: Self.consentScopeKey) as? String
    }

    private func canSync(_ scope: CloudScope) -> Bool {
        enabled && signedIn && cloudScope == scope && store?.scope == scope.id && savedConsentScopeID == scope.id
    }

    func signOut() async {
        verificationGeneration = UUID()
        revokeSavedSyncDecision()
        do {
            try clearSavedIdentity()
            resetLocalIdentity(status: "Signed out")
            await invalidate()
        } catch { store?.error = error.localizedDescription }
    }

    private func resetLocalIdentity(status: String) {
        accountObservation = nil
        identity = nil
        signedIn = false
        appleStatus = status
        iCloudStatus = "Sync paused"
    }

    private func invalidateLocalAccount() {
        discardPendingOptIn()
        verificationGeneration = UUID()
        pending?.cancel()
        syncOperation?.cancel()
        reconnectRetry = nil
        ready = false
        cloudScope = nil
        do { try store?.activate("guest") } catch { store?.error = error.localizedDescription }
        store?.syncMessage = "Accounts changed · previous profile isolated; local guest study available"
    }

    func invalidate() async {
        invalidateLocalAccount()
        await client?.invalidateAccount()
    }

    private func observeAccountNotifications() {
        accountObservation = nil
        let signIn = UUID()
        let dispatch = dispatchAccountEvent
        func observe(_ name: Notification.Name, _ handle: @escaping @MainActor @Sendable (AccountController) async -> Void)
            -> AnyCancellable {
            notifications.publisher(for: name).sink { @Sendable [weak self] _ in
                dispatch { [weak self] in
                    guard let self, self.accountObservation?.signIn == signIn else { return }
                    await handle(self)
                }
            }
        }
        accountObservation = (signIn, [
            observe(AppleIdentityProvider.credentialRevokedNotification) { await $0.appleCredentialRevoked() },
            observe(CloudKitRecordStore.accountChangedNotification) { await $0.accountNotification() }
        ])
    }

    private func appleCredentialRevoked() async {
        guard identity != nil else { return }
        // Do not reload the revoked credential on launch if deleting the local copy fails.
        defaults.set(true, forKey: Self.reauthorizationKey)
        revokeSavedSyncDecision()
        invalidateLocalAccount()
        resetLocalIdentity(status: appleLabel(.revoked))
        if let store {
            store.syncMessage = store.t("Apple sign-in revoked · local work is preserved; sign in to enable sync again",
                                        "Apple 登录已撤销 · 本地学习记录已保留；重新登录后可再次开启同步")
        }
        do { try clearSavedIdentity() } catch { store?.error = error.localizedDescription }
        await client?.invalidateAccount()
    }

    func accountNotification() async {
        invalidateLocalAccount()
        let token = verificationGeneration
        await client?.invalidateAccount()
        guard token == verificationGeneration else { return }
        await refresh()
    }
    func refresh(reconnecting expectedScope: CloudScope? = nil) async {
        discardPendingOptIn()
        await verifyAccounts(reconnecting: expectedScope)
    }

    private func verifyAccounts(reconnecting expectedScope: CloudScope? = nil) async {
        guard let client, let store else { return }
        let checkedIdentity = identity
        guard checkedIdentity != nil || !defaults.bool(forKey: Self.reauthorizationKey) else { return }
        let previousScope = cloudScope.flatMap { $0.id == store.scope ? $0 : nil }
        if previousScope != nil, waitingForNetworkRetry(store) { return }
        let reconnectAtStart = reconnectGeneration
        let token = UUID()
        verificationGeneration = token
        syncOperation?.cancel()
        reconnectRetry = nil
        ready = false
        do {
            let state = try await client.refreshAccount(identity: checkedIdentity, storeID: "atelier-learner-v1")
            guard token == verificationGeneration, identity == checkedIdentity else { return }
            if state.apple == .revoked {
                await appleCredentialRevoked()
                return
            }
            if expectedScope != nil, !enabled { return }
            appleStatus = appleLabel(state.apple)
            iCloudStatus = cloudLabel(state.iCloud)
            signedIn = state.apple == .authorized
            if let scope = state.scope {
                if let approvedScope = savedConsentScopeID, approvedScope != scope.id {
                    revokeSavedSyncDecision()
                }
                if let expectedScope, expectedScope != scope {
                    store.error = CloudFailure.accountChanged.localizedDescription
                    await invalidate()
                    return
                }
                cloudScope = scope
                if store.scope != scope.id { try store.activate(scope.id) }
                ready = true
                store.syncMessage = canSync(scope) ? "Accounts verified · syncing…" : "Private profile · sync paused"
                if canSync(scope) { await sync() }
            } else if let previousScope, enabled, state.apple == .authorized,
                      isRetryableConnectivityFailure(CloudFailure.iCloudUnavailable(state.iCloud), since: reconnectAtStart) {
                deferUntilReconnect(.verify(previousScope), for: store, since: reconnectAtStart)
            } else {
                cloudScope = nil
                if store.scope != "guest" { try store.activate("guest") }
                store.syncMessage = "Sync unavailable · previous profile isolated; guest study available"
            }
        } catch {
            guard token == verificationGeneration, identity == checkedIdentity else { return }
            if expectedScope != nil, !enabled { return }
            ready = false
            iCloudStatus = "Account check unavailable"
            if let previousScope, enabled, deferConnectivityFailure(error, action: .verify(previousScope),
                                                                    for: store, since: reconnectAtStart) {
                return
            }
            store.syncMessage = "Not synced · account verification failed; existing offline work is preserved"
            store.error = error.localizedDescription
        }
    }
    private static func systemNetworkUpdates() -> AsyncStream<Bool> {
        AsyncStream(Bool.self) { updates in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in updates.yield(path.status == .satisfied) }
            updates.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "Atelier.PrivateSync.NetworkPath"))
        }
    }

    private func observeNetworkChanges() {
        let availability = networkUpdates()
        networkObservation = Task { [weak self] in
            for await available in availability { self?.networkAvailabilityChanged(available) }
        }
    }

    @discardableResult
    func networkAvailabilityChanged(_ available: Bool) -> Task<Void, Never>? {
        let reconnected = networkAvailable != true && available
        networkAvailable = available
        guard reconnected else { return nil }
        reconnectGeneration &+= 1
        guard let retry = reconnectRetry else { return nil }
        reconnectRetry = nil
        return retryOnReconnect(retry)
    }

    private func retryOnReconnect(_ retry: ReconnectRetry) -> Task<Void, Never> {
        return Task { [weak self] in
            guard let self, self.enabled, self.verificationGeneration == retry.verification,
                  self.store?.generation == retry.profile else { return }
            switch retry.action {
            case .sync: await self.sync()
            case .verify(let scope): await self.refresh(reconnecting: scope)
            }
        }
    }

    private func isRetryableConnectivityFailure(_ error: any Error, since reconnectAtStart: UInt64) -> Bool {
        guard let failure = error as? CloudFailure else { return false }
        switch failure {
        case .recoverable(.network, let retryAfter):
            return (retryAfter ?? 0) <= 0
        case .recoverable(.identityCheck, nil), .recoverable(.accountCheck, nil),
             .iCloudUnavailable(.couldNotDetermine), .iCloudUnavailable(.temporarilyUnavailable):
            return networkAvailable == false || reconnectAtStart != reconnectGeneration
        default:
            return false
        }
    }

    private func deferConnectivityFailure(_ error: any Error, action: ReconnectAction, for store: StudyStore,
                                          since reconnectAtStart: UInt64) -> Bool {
        if isRetryableConnectivityFailure(error, since: reconnectAtStart) {
            deferUntilReconnect(action, for: store, since: reconnectAtStart)
            return true
        }
        if case let .recoverable(.network, retryAfter)? = error as? CloudFailure,
           let retryAfter, let seconds = Int64(exactly: retryAfter.rounded(.up)), seconds > 0 {
            networkRetryDelay = (store.scope, now().advanced(by: .seconds(seconds)))
            return waitingForNetworkRetry(store)
        }
        return false
    }

    private func waitingForNetworkRetry(_ store: StudyStore) -> Bool {
        guard enabled, let delay = networkRetryDelay, delay.scopeID == store.scope, now() < delay.until else { return false }
        store.syncMessage = store.t("Not synced · changes saved here; try Sync now later",
                                    "未同步 · 更改已保存在此设备，请稍后点按「立即同步」")
        return true
    }

    private func deferUntilReconnect(_ action: ReconnectAction, for store: StudyStore, since reconnectAtStart: UInt64) {
        store.syncMessage = store.t("Not synced · changes saved here; will retry on reconnect, or tap Sync now",
                                    "未同步 · 更改已保存在此设备，连接恢复后将重试，也可点按「立即同步」")
        let retry = ReconnectRetry(verification: verificationGeneration, profile: store.generation, action: action)
        if networkAvailable == true, reconnectAtStart != reconnectGeneration {
            switch action {
            case .sync: queuedSync = retry.verification
            case .verify: _ = retryOnReconnect(retry)
            }
        } else {
            reconnectRetry = retry
        }
    }

    func schedule() {
        guard enabled, ready, store?.syncing == false else { return }
        let decision = syncPreferenceGeneration
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            guard !Task.isCancelled, let self, self.syncPreferenceGeneration == decision else { return }
            await self.sync()
        }
    }
    func sync() async {
        guard ready, let scope = cloudScope, canSync(scope), let store else { return }
        guard !waitingForNetworkRetry(store) else { return }
        let token = verificationGeneration
        if store.syncing {
            queuedSync = token
            return
        }
        store.syncing = true
        defer {
            syncOperation = nil
            store.syncing = false
        }
        var next = token
        while true {
            queuedSync = nil
            let operation = Task { [token = next] in await syncVerifiedProfile(token: token) }
            syncOperation = operation
            await operation.value
            guard let queuedSync, queuedSync == verificationGeneration else { return }
            next = queuedSync
        }
    }

    private func syncVerifiedProfile(token: UUID) async {
        guard !Task.isCancelled, token == verificationGeneration, ready,
              let client, let scope = cloudScope, canSync(scope), let store, let curriculum = store.curriculum else { return }
        guard !waitingForNetworkRetry(store) else { return }
        reconnectRetry = nil
        let checkedIdentity = identity
        let generation = store.generation
        let reconnectAtStart = reconnectGeneration
        do {
            let base = try store.loadSyncBase().map { try JSONDecoder().decode(SyncBase.self, from: $0) }
            var remote = try await client.load(key: "learner", scope: scope)
            guard !Task.isCancelled, canSync(scope), token == verificationGeneration, generation == store.generation else { return }
            if remote == nil && base != nil { throw SyncError.remoteDeleted }
            for _ in 0..<3 {
                try Task.checkCancellation()
                if let remote {
                    guard CloudProjection.readableSchemas.contains(remote.schemaVersion) else { throw SyncError.newerSchema }
                    let minimal = try JSONDecoder().decode(Replica.self, from: remote.payload)
                    try store.merge(CloudProjection.receive(minimal, curriculum: curriculum, local: store.replica,
                                                            schemaVersion: remote.schemaVersion), expectedGeneration: generation)
                }
                let sent = try CloudProjection.export(store.replica, curriculum: curriculum)
                let payload = try JSONEncoder().encode(sent)
                let result = try await client.save(payload: payload, schemaVersion: CloudProjection.schema, key: "learner", scope: scope, revision: remote?.revision)
                guard !Task.isCancelled, canSync(scope), token == verificationGeneration, generation == store.generation else { return }
                switch result {
                case .saved(let saved):
                    try store.saveSyncBase(JSONEncoder().encode(SyncBase(payload: payload, revision: saved.revision)))
                    if sent.entries == (try CloudProjection.export(store.replica, curriculum: curriculum)).entries {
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
            guard !Task.isCancelled, canSync(scope), token == verificationGeneration, generation == store.generation,
                  identity == checkedIdentity else { return }
            if case .appleCredential(.revoked)? = error as? CloudFailure {
                await appleCredentialRevoked()
                return
            }
            if deferConnectivityFailure(error, action: .sync, for: store, since: reconnectAtStart) {
                return
            }
            store.syncMessage = "Not synced · local changes remain pending"
            store.error = error.localizedDescription
            if let failure = error as? CloudFailure {
                switch failure {
                case .accountChanged, .appleCredential:
                    await invalidate()
                case .malformedRecord, .revisionMismatch:
                    // A request queued before this failure must not mask it with another sync.
                    if queuedSync == token { queuedSync = nil }
                default: break
                }
            }
        }
    }
    private func appleLabel(_ state: AppleCredentialState) -> String {
        switch state {
        case .signedOut: return "Not signed in"
        case .authorized: return "Apple app sign-in authorized"
        case .revoked: return store?.t("Apple app sign-in revoked", "Apple 应用登录已撤销") ?? "Apple app sign-in revoked"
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
        if account.configured {
            Section(store.t("Apple account and private iCloud", "Apple 账户与私有 iCloud")) {
                Text(account.appleStatus)
                Text(account.iCloudStatus).foregroundStyle(.secondary)
                Text(store.t("App sign-in and iCloud are different. Both devices must use the same app Apple sign-in and the same device iCloud account. No hosted backend is used. Signing in opens a separate profile; guest work is not uploaded automatically.",
                             "应用登录与 iCloud 不同。两台设备必须使用相同的应用 Apple 登录以及相同的设备 iCloud 账户。不使用自建后端。登录后打开独立档案，不会自动上传访客数据。")).font(.footnote)
                Text(store.t("Only language, appearance, playback speed, built-in path/goals, built-in lesson progress and saved built-in word IDs sync. Notes, imports, lookup history, raw answers/drafts and personalized passage bodies stay on this device.",
                             "仅同步语言、外观、朗读速度、内置路径与目标、内置课程进度和内置收藏词的标识。笔记、导入内容、查词历史、原始答案与草稿、个性化文章内容仅在此设备保存。")).font(.footnote)
                if account.signedIn {
                    Button(store.t("Sign out of this app", "退出应用登录")) { Task { await account.signOut() } }
                } else {
                    SignInWithAppleButton(.signIn, onRequest: { request in request.requestedScopes = [] }, onCompletion: { result in
                        Task { await account.signIn(result) }
                    }).frame(height: 44)
                }
                switch account.syncSettingsPresentation {
                case .verifying(let cancelID):
                    ProgressView(store.t("Checking accounts. Sync is still off.", "正在验证账户。同步尚未开启。"))
                        .accessibilityIdentifier("sync.opt-in.verifying")
                    Button(store.t("Cancel enabling sync", "取消开启同步")) {
                        account.cancelSyncOptIn(cancelID)
                    }
                    .accessibilityIdentifier("sync.opt-in.cancel")
                case .preference(let isOn, let isAvailable, let control):
                    Toggle(store.t("Sync this profile with private iCloud", "使用私有 iCloud 同步此档案"), isOn: Binding(get: { isOn }, set: { value in
                        account.setEnabled(value, from: control)
                    }))
                    .accessibilityIdentifier("sync.preference")
                    .disabled(!isAvailable)
                    Button(store.t("Sync now", "立即同步")) { Task { await account.refresh() } }
                        .disabled(!isOn || store.syncing)
                    if store.syncing { ProgressView() }
                    Text(store.syncMessage).font(.footnote)
                }
            }
        }
    }
}
