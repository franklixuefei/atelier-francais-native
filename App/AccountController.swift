import AtelierCloud
import Combine
import Network
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

#if os(macOS)
@MainActor
final class MacSettingsReviewLifetime: ObservableObject {
    @Published private(set) var owner = UUID()
    private let notifications: NotificationCenter
    private weak var window: NSObject?
    private var onClose: (@MainActor (UUID) -> Void)?
    private var observation: AnyCancellable?

    init(notifications: NotificationCenter = .default) {
        self.notifications = notifications
    }

    func attach(to window: NSObject, onClose: @escaping @MainActor (UUID) -> Void) {
        self.window = window
        self.onClose = onClose
        guard observation == nil else { return }
        // Filter by the attached window without letting the subscription retain it.
        let token = notifications.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] notice in
            guard let closingWindow = notice.object as? NSObject else { return }
            let identity = ObjectIdentifier(closingWindow)
            MainActor.assumeIsolated {
                guard let self, let window = self.window, ObjectIdentifier(window) == identity else { return }
                let retired = self.owner
                let dismiss = self.onClose
                self.owner = UUID()
                dismiss?(retired)
            }
        }
        observation = AnyCancellable { [notifications] in notifications.removeObserver(token) }
    }
}
#endif

@MainActor
final class AccountController: ObservableObject {
    typealias AccountEventDelivery = @MainActor @Sendable () async -> Void

    @Published private(set) var iCloudStatus = "Not configured · local study available"
    @Published private var approvedScope: CloudScope?
    @Published private(set) var hasPreviousSyncChoice = false
    @Published private(set) var ready = false
    @Published private var pendingSyncOptIn: SyncPreferenceControl?
    @Published private var learnerOffer: LearnerOffer?
    @Published private var previousProgressReview: PreviousProgressReview?
    private var pendingSyncSetup: (id: UUID, action: LearnerActionControl.Action?)?
    private var pendingRemovalReviewOwner: UUID?
    @Published private var resetOffer: ResetOffer?
    @Published private(set) var checkingStudyReset = false
    private var pendingResetReviewOwner: UUID?
    private var client: AtelierCloudClient?
    private var lifecycle: LearnerRecordLifecycle?
    private var cloudScope: CloudScope?
    private var membership: LearnerSyncMembership?
    private var adopting: LearnerSyncMembership?
    private var displayedAccountScopeID: String?
    private var membershipChange: Task<Void, Never>?
    private var lifecycleTask: Task<Void, Never>?
    private var resetTask: Task<Void, Never>?
    private var resetOperationID: UUID?
    private weak var store: StudyStore?
    @Published private var accountChecksInFlight = 0
    private var pending: Task<Void, Never>?
    private var verificationGeneration = UUID()
    private var syncPreferenceGeneration = UUID()
    private var queuedSync: SyncBoundary?
    private var syncOperation: Task<Void, Never>?
    private var networkObservation: Task<Void, Never>?
    private var networkAvailable: Bool?
    private var reconnectGeneration: UInt64 = 0
    private var reconnectRetry: ReconnectRetry?
    private var networkRetryDelay: (scopeID: String, until: ContinuousClock.Instant)?
    private var accountObservation: AnyCancellable?
    #if os(macOS)
    private var applicationActivationObservation: AnyCancellable?
    #elseif os(iOS)
    private var protectedDataObservation: AnyCancellable?
    #endif
    private let configurationOverride: Bool?
    private let relaunchConsentStore: SyncRelaunchConsentStore?
    enum RelaunchStatus: Equatable {
        case none, checking, waiting, guestChanged, saving, sessionOnly, withdrawing, withdrawalFailed

        var blocksSetup: Bool {
            switch self {
            case .checking, .waiting, .guestChanged, .withdrawing, .withdrawalFailed: true
            case .none, .saving, .sessionOnly: false
            }
        }
    }
    @Published private(set) var relaunchStatus: RelaunchStatus = .none
    private var shouldCheckRememberedConsent = true
    private var relaunchAdoptionID: UUID?
    private var relaunchWriteFence: SyncRelaunchConsentStore.WriteFence?
    private var retryRelaunchAfterAccountCheck = false
    private let defaults: UserDefaults
    private let notifications: NotificationCenter
    private let dispatchAccountEvent: @Sendable (@escaping AccountEventDelivery) -> Void
    private let clientFactory: (() throws -> AtelierCloudClient)?
    private let networkUpdates: () -> AsyncStream<Bool>
    private let now: () -> ContinuousClock.Instant
    private let coursePayloadWorker = CoursePayloadWorker()
    let earlierShare = EarlierShareFlow()
    private var earlierShareObservation: AnyCancellable?
    private static let legacySyncPreferenceKey = "privateSyncEnabled"
    private static let consentScopeKey = "privateSyncConsentScopeID"
    private static let learnerKey = "learner"
    static let storeID = "atelier-device-icloud-v1"

    struct SyncPreferenceControl: Equatable {
        fileprivate let decision: UUID
        fileprivate let profile: UUID?
    }

    struct EarlierSharePendingControl: Equatable {
        fileprivate let id: UUID
        fileprivate let boundary: SyncBoundary
    }

    private var hasEarlierShareAuthority: Bool {
        enabled && ready && store?.syncing == false && !checkingStudyReset && resetOffer == nil &&
            pendingSyncOptIn == nil && learnerOffer == nil && !checkingAccounts && !relaunchStatus.blocksSetup &&
            relaunchStatus != .saving
    }

    var earlierShareAvailable: Bool { hasEarlierShareAuthority && !earlierShare.isBusy }

    private var hasEarlierShareReview: Bool {
        if case .idle = earlierShare.stage { return false }
        return true
    }

    private var hasICloudOperation: Bool {
        checkingAccounts || checkingStudyReset || pendingSyncOptIn != nil || earlierShare.isBusy ||
            store?.syncing == true || relaunchStatus == .saving
    }

    var isCheckingOrSyncing: Bool { hasICloudOperation }
    var inlineLearnerCheck: SyncPreferenceControl? {
        pendingSyncSetup == nil ? pendingSyncOptIn : nil
    }

    private var hasICloudReview: Bool {
        learnerOffer != nil || resetOffer != nil || hasEarlierShareReview || previousProgressReview != nil
    }

    private var canStartICloudReview: Bool {
        store != nil && !hasICloudOperation && !hasICloudReview && !relaunchStatus.blocksSetup
    }

    var hasUnresolvedSavedChoice: Bool {
        configured && ((relaunchConsentStore != nil && shouldCheckRememberedConsent) || relaunchStatus.blocksSetup)
    }

    var iCloudActionFeedback: String? {
        guard let store else { return nil }
        switch relaunchStatus {
        case .withdrawing:
            return store.t("Wait for Atelier to remove the saved sync choice.", "请等待 Atelier 移除已保存的同步选择。")
        case .withdrawalFailed:
            return store.t("Retry turning off sync before resetting progress or reviewing another iCloud action.",
                           "请先重试关闭同步，再重置进度或查看其他 iCloud 操作。")
        case .checking:
            return store.t("Checking the saved iCloud study profile. Wait or turn off sync.",
                           "正在检查已保存的 iCloud 学习档案。请稍候，或关闭同步。")
        case .waiting, .guestChanged:
            return store.t("Check iCloud to reopen the saved study profile, or turn off sync first.",
                           "请检查 iCloud 以重新打开已保存的学习档案，或先关闭同步。")
        default: break
        }
        if hasUnresolvedSavedChoice {
            return store.t("Checking for a saved iCloud study profile…", "正在检查是否有已保存的 iCloud 学习档案…")
        }
        if earlierShare.isBusy {
            return store.t("Wait for the current earlier-work check or Share to finish.", "请等待当前较早学习记录的检查或分享完成。")
        }
        if hasICloudOperation {
            return store.t("Wait for the current iCloud operation to finish.", "请等待当前 iCloud 操作完成。")
        }
        if hasICloudReview {
            return store.t("Finish or cancel the open iCloud review first.", "请先完成或取消已打开的 iCloud 确认。")
        }
        return nil
    }

    var earlierSharePendingControl: EarlierSharePendingControl? {
        guard earlierShareAvailable, let store, let evidence = try? store.earlierShareEvidence.load() else { return nil }
        return EarlierSharePendingControl(id: evidence.id, boundary: syncBoundary(for: store))
    }

    @discardableResult
    func recoverEarlierShare(_ control: EarlierSharePendingControl) -> Task<Void, Never>? {
        guard earlierSharePendingControl == control, let live = earlierShareAuthority() else { return nil }
        return earlierShare.recover(control.id, live: live)
    }

    func dismissEarlierShare(_ control: EarlierSharePendingControl) {
        guard earlierSharePendingControl == control, let live = earlierShareAuthority() else { return }
        earlierShare.dismissUnconfirmed(control.id, live: live)
    }

    func earlierShareAuthority() -> EarlierShareFlow.Live? {
        guard earlierShareAvailable, let scope = cloudScope, canSync(scope), let membership, let store, let client else { return nil }
        let boundary = syncBoundary(for: store)
        do {
            let resetState = try store.loadStudyResetState()
            guard resetState.awaitingChoice == nil, resetState.attemptedReset == nil else {
                store.syncMessage = store.t("Resolve the pending progress reset before reviewing earlier work.",
                                            "请先处理待确认的进度重置，再查看较早的学习记录。")
                return nil
            }
            let (curriculum, apple) = try appleCatalog(for: store)
            return EarlierShareFlow.Live(store: store, client: client, scope: scope, member: membership,
                                         worker: coursePayloadWorker, curriculum: curriculum, apple: apple,
                                         context: { [weak self] revision in
                guard let self else { throw EarlierShareError.wrongContext }
                return try EarlierShareContext(verification: boundary.verification, consent: boundary.consent,
                                               profile: boundary.profile, memberProfileID: boundary.scope,
                                               epoch: boundary.epoch, revision: revision,
                                               membership: membership, profileIDFor: self.profileID(for:))
            }, isCurrent: { [weak self] in
                guard let self else { return false }
                return self.hasEarlierShareAuthority && self.canSync(scope) && self.membership == membership &&
                    self.syncBoundary(for: store) == boundary
            })
        } catch {
            store.error = store.t("Earlier work could not be reviewed. Nothing was shared.",
                                  "无法查看较早的学习记录。未分享任何内容。")
            return nil
        }
    }

    struct LearnerActionControl: Equatable {
        enum Action: Equatable {
            case prepare, activate, join, remove, recover, dismissUnconfirmed
        }
        fileprivate let id: UUID
        let action: Action
    }

    private struct LearnerOffer {
        let control: LearnerActionControl
        let scope: CloudScope
        let boundary: SyncBoundary
        let observation: LearnerRecordObservation?
        let journalID: UUID?
        let setupID: UUID?
        let reviewOwner: UUID?
    }

    struct SyncSetupPresentation: Identifiable, Equatable {
        enum Step: Equatable {
            case checking(cancelID: UUID, action: LearnerActionControl.Action?)
            case confirmation(LearnerActionControl)
        }

        let id: UUID
        let step: Step

        var stepID: UUID {
            switch step {
            case .checking(let cancelID, _): cancelID
            case .confirmation(let control): control.id
            }
        }
    }

    enum SyncSettingsPresentation: Equatable {
        case preference(isOn: Bool, isAvailable: Bool, control: SyncPreferenceControl)
        case verifying(cancelID: UUID)
    }

    private enum ReconnectAction {
        case sync
        case verify(CloudScope)
    }

    fileprivate struct SyncBoundary: Equatable {
        let verification: UUID
        let consent: UUID
        let profile: UUID
        let scope: String
        let epoch: String
    }

    private struct ReconnectRetry {
        let boundary: SyncBoundary
        let action: ReconnectAction
    }

    struct EarlierStudyWorkSummary: Equatable {
        let studyActions: Int
        let preferencesAndBookmarks: Int
        let nextDayChoices: Int
    }

    init(client: AtelierCloudClient? = nil, lifecycle: LearnerRecordLifecycle? = nil, configured: Bool? = nil,
         defaults: UserDefaults = .standard,
         relaunchConsentStore: SyncRelaunchConsentStore? = nil,
         notifications: NotificationCenter = .default,
         dispatchAccountEvent: @escaping @Sendable (@escaping AccountEventDelivery) -> Void = { delivery in
             Task { await delivery() }
         },
         clientFactory: (() throws -> AtelierCloudClient)? = nil,
         networkUpdates: (() -> AsyncStream<Bool>)? = nil,
         now: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now }) {
        self.client = client
        self.lifecycle = lifecycle
        configurationOverride = configured
        self.relaunchConsentStore = relaunchConsentStore
        self.defaults = defaults
        self.notifications = notifications
        self.dispatchAccountEvent = dispatchAccountEvent
        self.clientFactory = clientFactory
        self.networkUpdates = networkUpdates ?? Self.systemNetworkUpdates
        self.now = now
        earlierShareObservation = earlierShare.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    deinit { networkObservation?.cancel() }
    var enabled: Bool { membership != nil }
    var learnerAction: LearnerActionControl? { learnerOffer?.control }
    var canReviewRemoval: Bool {
        configured && ready && cloudScope != nil && lifecycle != nil && canStartICloudReview
    }

    var canRememberSync: Bool { relaunchConsentStore != nil }
    var checkingAccounts: Bool { accountChecksInFlight != 0 }
    var canCheckICloudFromSettings: Bool {
        configured && store != nil && !hasICloudOperation && !hasICloudReview &&
            relaunchStatus != .checking && relaunchStatus != .withdrawing && relaunchStatus != .withdrawalFailed
    }

    var configured: Bool {
        if let configurationOverride { return configurationOverride }
        let value = Bundle.main.object(forInfoDictionaryKey: "AtelierCloudEnabled")
        return (value as? Bool) == true || (value as? NSString)?.boolValue == true
    }
    func attach(_ store: StudyStore, onGuestReady: @MainActor () -> Void = {}) async {
        if self.store != nil {
            if self.store === store, store.scope == "guest" { onGuestReady() }
            return
        }
        self.store = store
        guard configured else {
            onGuestReady()
            return
        }
        #if os(macOS)
        observeApplicationActivation()
        #elseif os(iOS)
        let dispatch = dispatchAccountEvent
        protectedDataObservation = notifications.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { @Sendable [weak self] _ in
                dispatch { [weak self] in await self?.retryRelaunchIfIdle() }
            }
        #endif
        defaults.removeObject(forKey: Self.legacySyncPreferenceKey)
        hasPreviousSyncChoice = hasLegacyPreference
        if store.scope == "guest" { onGuestReady() }
        let launchCheck = Task { [weak self] in await self?.refresh() }
        await launchCheck.value
    }

    private func startClientIfNeeded() throws {
        guard client == nil else { return }
        if let clientFactory {
            client = try clientFactory()
        } else {
            let container = Bundle.main.object(forInfoDictionaryKey: "AtelierCloudContainer") as? String ?? ""
            guard !container.isEmpty else { throw CloudFailure.notProvisioned }
            let store = CloudKitRecordStore(containerIdentifier: container)
            let client = AtelierCloudClient(store: store)
            self.lifecycle = LearnerRecordLifecycle(store: store, scopeVerifier: client)
            self.client = client
        }
        observeNetworkChanges()
    }

    var syncPreferenceControl: SyncPreferenceControl {
        SyncPreferenceControl(decision: syncPreferenceGeneration, profile: store?.generation)
    }

    var canEnableSync: Bool {
        ready && cloudScope != nil && lifecycle != nil && store != nil &&
            !relaunchStatus.blocksSetup
    }

    private var canStartSyncSetup: Bool { !enabled && canEnableSync && canStartICloudReview }

    var syncSettingsPresentation: SyncSettingsPresentation {
        let control = syncPreferenceControl
        if let pendingSyncOptIn {
            return .verifying(cancelID: pendingSyncOptIn.decision)
        }
        return .preference(isOn: enabled, isAvailable: enabled || canStartSyncSetup, control: control)
    }

    var syncSetupPresentation: SyncSetupPresentation? {
        if let pendingSyncSetup, let pendingSyncOptIn {
            return .init(id: pendingSyncSetup.id, step: .checking(cancelID: pendingSyncOptIn.decision, action: pendingSyncSetup.action))
        }
        if let learnerOffer, let setupID = learnerOffer.setupID {
            return .init(id: setupID, step: .confirmation(learnerOffer.control))
        }
        return nil
    }

    @discardableResult
    func setEnabled(_ value: Bool, from control: SyncPreferenceControl) -> Task<Void, Never>? {
        guard configured, let store, control.decision == syncPreferenceGeneration else { return nil }
        if !value {
            // Withdrawal belongs to this decision, even if verification has fallen back to guest.
            guard relaunchStatus != .withdrawing else { return nil }
            return revokeSyncDecision()
        }
        guard control.profile == store.generation, canStartSyncSetup else { return nil }
        return reviewLearnerRecord(forRemoval: false)
    }

    @discardableResult
    func reviewLearnerRecord(forRemoval: Bool, settingsReviewOwner: UUID? = nil) -> Task<Void, Never>? {
        guard forRemoval ? canReviewRemoval : canStartSyncSetup,
              let lifecycle, let scope = cloudScope, let store else { return nil }
        return startLearnerAction(scope: scope, store: store, setupID: forRemoval ? nil : UUID(),
                                  removalReviewOwner: forRemoval ? settingsReviewOwner : nil) { current in
            do {
                if let journal = try self.readJournal(for: scope, store: store) {
                    if current() { self.presentJournal(journal, scope: scope, store: store) }
                    return
                }
                let observation = try await lifecycle.observe(key: Self.learnerKey, scope: scope)
                guard current() else { return }
                self.present(observation, forRemoval: forRemoval, scope: scope, store: store)
            } catch {
                if current() { self.reportLearnerError(error, store: store) }
            }

        }
    }

    func canConfirmLearnerAction(_ control: LearnerActionControl) -> Bool {
        guard lifecycle != nil, let store, let offer = learnerOffer, offer.control == control, ready,
              !hasICloudOperation, !hasEarlierShareReview, resetOffer == nil, !relaunchStatus.blocksSetup,
              cloudScope == offer.scope, syncBoundary(for: store) == offer.boundary else { return false }
        return !enabled || (control.action != .prepare && control.action != .activate && control.action != .join)
    }

    @discardableResult
    func confirmLearnerAction(_ control: LearnerActionControl) -> Task<Void, Never>? {
        guard canConfirmLearnerAction(control), let lifecycle, let store, let offer = learnerOffer else { return nil }
        let withdrawal = control.action == .remove ? revokeSyncDecision() : nil
        let scope = offer.scope
        return startLearnerAction(scope: scope, store: store, setupID: offer.setupID, setupAction: control.action) { current in
            do {
                switch control.action {
                case .prepare:
                    try await self.prepareLearner(lifecycle, scope: scope, store: store, current: current)
                case .activate, .join:
                    guard let observed = offer.observation, !self.enabled else { throw CloudFailure.revisionMismatch }
                    let consent = try await lifecycle.grantConsent(to: observed, scope: scope)
                    guard current() else { return }
                    try await self.enterLearner(observed, consent: consent, lifecycle: lifecycle,
                                                scope: scope, store: store, current: current)
                case .remove:
                    guard let observed = offer.observation else { throw CloudFailure.revisionMismatch }
                    await withdrawal?.value
                    guard current(), self.relaunchStatus != .withdrawalFailed else { return }
                    await self.membershipChange?.value
                    guard current() else { return }
                    try await self.removeLearner(observed, lifecycle: lifecycle, scope: scope, store: store, current: current)
                case .recover, .dismissUnconfirmed:
                    guard let journal = try self.readJournal(for: scope, store: store), journal.id == offer.journalID
                    else { throw CloudFailure.revisionMismatch }
                    if control.action == .dismissUnconfirmed {
                        try self.saveJournal(nil, for: scope, store: store)
                        store.syncMessage = store.t("Result not confirmed. No cloud action was repeated.",
                                                    "未确认结果。未重复执行任何 iCloud 操作。")
                    } else {
                        try await self.resolveJournal(journal, lifecycle: lifecycle, scope: scope, store: store, current: current)
                    }
                }
            } catch {
                if current() { self.reportLearnerError(error, store: store) }
            }
        }
    }

    private func startLearnerAction(scope: CloudScope, store: StudyStore, setupID: UUID? = nil,
                                    setupAction: LearnerActionControl.Action? = nil,
                                    removalReviewOwner: UUID? = nil,
                                    operation: @escaping @MainActor (@MainActor () -> Bool) async -> Void) -> Task<Void, Never> {
        let request = SyncPreferenceControl(decision: UUID(), profile: store.generation)
        let boundary = syncBoundary(for: store)
        pendingSyncSetup = setupID.map { (id: $0, action: setupAction) }
        pendingRemovalReviewOwner = removalReviewOwner
        learnerOffer = nil
        pendingSyncOptIn = request
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.pendingSyncOptIn == request {
                    self.pendingSyncSetup = nil
                    self.pendingRemovalReviewOwner = nil
                    self.pendingSyncOptIn = nil
                    self.lifecycleTask = nil
                }
            }
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.pendingSyncOptIn == request && self.ready &&
                    self.cloudScope == scope && self.syncBoundary(for: store) == boundary
            }
            guard current() else { return }
            await operation(current)
        }
        lifecycleTask = task
        return task
    }

    func cancelSyncOptIn(_ requestID: UUID) {
        guard pendingSyncOptIn?.decision == requestID else { return }
        discardPendingOptIn()
    }

    func cancelLearnerOffer(_ control: LearnerActionControl) {
        guard learnerOffer?.control == control else { return }
        learnerOffer = nil
    }

    func presentsLearnerReview(in owner: UUID?) -> Bool {
        learnerOffer?.reviewOwner.map { $0 == owner } ?? true
    }

    func settingsReviewDidClose(_ owner: UUID) {
        cancelPreviousProgress(in: owner)
        // Only read-only reviews belong to Settings; confirmed actions and recovery retain their own lifetime.
        if pendingRemovalReviewOwner == owner, let request = pendingSyncOptIn {
            cancelSyncOptIn(request.decision)
        } else if let offer = learnerOffer, offer.reviewOwner == owner {
            cancelLearnerOffer(offer.control)
        }
        if pendingResetReviewOwner == owner {
            cancelResetAction()
        } else if let offer = resetOffer, offer.reviewOwner == owner {
            dismissProgressReset(offer.control)
        }
        earlierShare.dismissReview(ownedBy: owner)
    }

    func cancelSyncSetup(_ presentation: SyncSetupPresentation) {
        guard syncSetupPresentation == presentation else { return }
        switch presentation.step {
        case .checking(let cancelID, _): cancelSyncOptIn(cancelID)
        case .confirmation(let control): cancelLearnerOffer(control)
        }
    }

    func forgetUnconfirmedResult(_ control: LearnerActionControl) {
        guard control.action == .recover, canConfirmLearnerAction(control), let offer = learnerOffer, let store else { return }
        do {
            guard try readJournal(for: offer.scope, store: store)?.id == offer.journalID else { throw CloudFailure.revisionMismatch }
            try saveJournal(nil, for: offer.scope, store: store)
            learnerOffer = nil
            store.syncMessage = store.t("Result not confirmed. No cloud action was repeated.",
                                        "未确认结果。未重复执行任何 iCloud 操作。")
        } catch { reportLearnerError(error, store: store) }
    }

    private func discardPendingOptIn() {
        guard pendingSyncOptIn != nil || learnerOffer != nil else { return }
        lifecycleTask?.cancel()
        if adopting != nil { endMembership() }
        lifecycleTask = nil
        pendingSyncSetup = nil
        pendingRemovalReviewOwner = nil
        pendingSyncOptIn = nil
        learnerOffer = nil
    }

    @discardableResult
    private func revokeSyncDecision(message: String? = nil) -> Task<Void, Never>? {
        previousProgressReview = nil
        discardPendingOptIn()
        cancelResetAction()
        earlierShare.invalidate()
        syncPreferenceGeneration = UUID()
        shouldCheckRememberedConsent = false
        relaunchWriteFence?.invalidate()
        relaunchWriteFence = nil
        endMembership()
        approvedScope = nil
        pending?.cancel()
        pending = nil
        syncOperation?.cancel()
        queuedSync = nil
        reconnectRetry = nil
        clearLegacyPreference()
        guard let store else { return nil }
        let off = message ?? (hasPreviousSyncChoice
            ? store.t("Sync is off. The old sync choice could not be removed.",
                      "同步已关闭，但未能移除旧的同步选择。")
            : store.t("Sync is off. Study stays in this local profile.", "同步已关闭，学习记录仍保留在此本地档案中。"))
        guard let relaunchConsentStore else {
            store.syncMessage = off
            return nil
        }
        let decision = syncPreferenceGeneration
        relaunchStatus = .withdrawing
        store.syncMessage = store.t("Sync stopped. Keep Atelier open while it removes the saved choice.",
                                    "同步已停止。请保持 Atelier 打开，等待移除已保存的选择。")
        let operation = relaunchConsentStore.revoke(in: store.syncRelaunchDirectory)
        return Task { [weak self, weak store] in
            let result = await operation.result
            guard let self, let store, self.syncPreferenceGeneration == decision,
                  self.relaunchStatus == .withdrawing else { return }
            switch result {
            case .success:
                self.relaunchStatus = .none
                store.syncMessage = off
            case .failure:
                self.relaunchStatus = .withdrawalFailed
                store.syncMessage = store.t("Sync stopped for this session. Keep Atelier open and retry turning it off to remove the saved choice.",
                                            "本次同步已停止。请保持 Atelier 打开并重试关闭同步，以移除已保存的选择。")
            }
        }
    }

    private func rememberConsent(_ membership: LearnerSyncMembership, store: StudyStore) async {
        guard let relaunchConsentStore else { return }
        let decision = syncPreferenceGeneration
        let epoch = store.epoch
        let fence = SyncRelaunchConsentStore.WriteFence()
        relaunchWriteFence = fence
        relaunchStatus = .saving
        defer { if relaunchWriteFence === fence { relaunchWriteFence = nil } }
        do {
            let profile = try store.markSyncRelaunchProfile()
            try await relaunchConsentStore.save(.init(membership: membership, profile: profile, epoch: epoch),
                                                in: store.syncRelaunchDirectory, fence: fence).value
            guard syncPreferenceGeneration == decision, self.membership == membership else { return }
            relaunchStatus = store.epoch == epoch && store.scope == profileID(for: membership) ? .none : .sessionOnly
        } catch {
            guard syncPreferenceGeneration == decision, self.membership == membership else { return }
            relaunchStatus = .sessionOnly
        }
    }

    private func relaunchWaiting(_ store: StudyStore) {
        relaunchStatus = .waiting
        store.syncMessage = store.t("iCloud sync is paused until this device can verify your saved choice. Guest study stays separate.",
                                    "需验证此设备上保存的选择后才会恢复 iCloud 同步。访客学习保持独立。")
    }

    private func present(_ observed: LearnerRecordObservation, forRemoval: Bool, scope: CloudScope, store: StudyStore) {
        if forRemoval {
            guard observed != .absent else { reportLearnerError(SyncError.recordUnproven, store: store); return }
            offer(.remove, scope: scope, store: store, observation: observed)
            return
        }
        switch observed {
        case .absent: offer(.prepare, scope: scope, store: store, observation: observed)
        case .blank: offer(.activate, scope: scope, store: store, observation: observed)
        case .active(let active) where active.schemaVersion == CloudProjection.appleCourseSchema && active.versionedRecord.revision.identity != nil:
            offer(.join, scope: scope, store: store, observation: observed)
        case .active, .unrecognized: reportLearnerError(SyncError.unrecognizedLearner, store: store)
        }
    }

    private func offer(_ action: LearnerActionControl.Action, scope: CloudScope, store: StudyStore,
                       observation: LearnerRecordObservation? = nil, journalID: UUID? = nil) {
        let setupID: UUID? = switch action {
        case .prepare, .activate, .join: pendingSyncSetup?.id
        case .remove, .recover, .dismissUnconfirmed: nil
        }
        learnerOffer = LearnerOffer(control: .init(id: UUID(), action: action), scope: scope,
                                    boundary: syncBoundary(for: store), observation: observation, journalID: journalID,
                                    setupID: setupID, reviewOwner: action == .remove ? pendingRemovalReviewOwner : nil)
    }

    private func reportLearnerError(_ error: any Error, store: StudyStore) {
        let cloudFailure = error as? CloudFailure
        switch cloudFailure {
        case .accountChanged, .iCloudUnavailable(.noAccount), .iCloudUnavailable(.restricted):
            invalidateLocalAccount()
        default: break
        }
        let message = switch (error as? SyncError, cloudFailure) {
        case (.recordUnproven, _):
            store.t("No compatible record was confirmed. Nothing was merged or confirmed removed.",
                    "未确认兼容的记录。未合并数据，也未确认删除。")
        case (.unrecognizedLearner, _):
            store.t("This iCloud record is incompatible. Nothing was imported. You can review it for removal separately.",
                    "此 iCloud 记录不兼容，未导入任何内容。可单独查看并选择删除。")
        case (.learnerChanged, _):
            store.t("The iCloud record or confirmation changed. Check again before making another choice.",
                    "iCloud 记录或确认已更改。请重新检查后再选择。")
        case (_, .permissionDenied):
            store.t(error.localizedDescription, "Atelier 无权访问 iCloud 私有存储。")
        default: error.localizedDescription
        }
        store.syncMessage = message
        store.error = message
    }

    private func readJournal(for scope: CloudScope, store: StudyStore) throws -> LearnerActionJournal? {
        guard let data = try store.loadLifecycleJournal(accountScope: scope.id) else { return nil }
        let journal = try JSONDecoder().decode(LearnerActionJournal.self, from: data)
        guard journal.scope == scope.id,
              journal.pending.map({ $0.matches(kind: journal.kind, scope: scope.id, key: Self.learnerKey) }) != false
        else { throw ContentError.invalid }
        return journal
    }

    private func saveJournal(_ journal: LearnerActionJournal?, for scope: CloudScope, store: StudyStore) throws {
        try store.saveLifecycleJournal(try journal.map { try JSONEncoder().encode($0) }, accountScope: scope.id)
    }

    private func beginJournal(_ kind: LearnerActionJournal.Kind, scope: CloudScope, store: StudyStore) throws -> LearnerActionJournal {
        guard try readJournal(for: scope, store: store) == nil else { throw SyncError.learnerChanged }
        let journal = LearnerActionJournal(id: UUID(), scope: scope.id, kind: kind, pending: nil)
        try saveJournal(journal, for: scope, store: store)
        return journal
    }

    private func finishJournal(_ journal: LearnerActionJournal, with pending: LearnerActionJournal.Pending? = nil,
                               unresolved: Bool = false, scope: CloudScope, store: StudyStore) throws {
        guard try readJournal(for: scope, store: store)?.id == journal.id else { return }
        var saved = journal
        saved.pending = pending
        try saveJournal(unresolved || pending != nil ? saved : nil, for: scope, store: store)
    }

    private func presentJournal(_ journal: LearnerActionJournal, scope: CloudScope, store: StudyStore) {
        offer(journal.pending == nil ? .dismissUnconfirmed : .recover, scope: scope, store: store, journalID: journal.id)
        store.syncMessage = store.t("The previous cloud action was not confirmed. It will not be repeated automatically.",
                                    "上一次 iCloud 操作未获确认，不会自动重试。")
    }

    private func prepareLearner(_ lifecycle: LearnerRecordLifecycle, scope: CloudScope, store: StudyStore,
                                current: @MainActor () -> Bool) async throws {
        guard !enabled else { throw CloudFailure.revisionMismatch }
        let journal = try beginJournal(.prepare, scope: scope, store: store)
        switch await lifecycle.prepare(key: Self.learnerKey, scope: scope) {
        case .prepared(let blank):
            try finishJournal(journal, scope: scope, store: store)
            if current() { present(.blank(blank), forRemoval: false, scope: scope, store: store) }
        case .alreadyPresent(let observed):
            try finishJournal(journal, scope: scope, store: store)
            if current() { present(observed, forRemoval: false, scope: scope, store: store) }
        case .notSent(let error):
            try finishJournal(journal, scope: scope, store: store)
            if current() { throw error }
        case .outcomeUnknown(let pending):
            try finishJournal(journal, with: .prepare(pending), scope: scope, store: store)
            if current(), let current = try readJournal(for: scope, store: store) { presentJournal(current, scope: scope, store: store) }
        }
    }

    private func enterLearner(_ observed: LearnerRecordObservation, consent: LearnerSyncConsent, lifecycle: LearnerRecordLifecycle,
                              scope: CloudScope, store: StudyStore, current: @MainActor () -> Bool) async throws {
        let active: ActiveLearnerRecord
        let membership: LearnerSyncMembership
        switch observed {
        case .blank(let blank):
            let empty = try CourseRecordPayload.encode(Replica())
            let journal = try beginJournal(.activate, scope: scope, store: store)
            switch await lifecycle.activate(blank, consent: consent, initialPayload: empty,
                                            schemaVersion: CloudProjection.appleCourseSchema, scope: scope) {
            case .activated(let record, let joined):
                try finishJournal(journal, scope: scope, store: store)
                active = record
                membership = joined
            case .outcomeUnknown(let pending):
                try finishJournal(journal, with: .activate(pending), scope: scope, store: store)
                if current(), let current = try readJournal(for: scope, store: store) { presentJournal(current, scope: scope, store: store) }
                return
            case .notConfirmed:
                try finishJournal(journal, unresolved: true, scope: scope, store: store)
                if current() { presentJournal(journal, scope: scope, store: store) }
                return
            case .notSent(let error):
                try finishJournal(journal, scope: scope, store: store)
                throw error
            case .consentRefused, .recordChanged, .recordMissing:
                try finishJournal(journal, scope: scope, store: store)
                throw SyncError.learnerChanged
            }
        case .active:
            switch try await lifecycle.join(consent: consent, scope: scope) {
            case .joined(let record, let joined):
                active = record
                membership = joined
            case .consentRefused, .recordChanged, .recordMissing:
                throw SyncError.learnerChanged
            }
        case .absent, .unrecognized:
            throw SyncError.unrecognizedLearner
        }
        guard current() else { return }
        try await installMembership(membership, record: active.versionedRecord, scope: scope, store: store, current: current)
    }

    private func removeLearner(_ observed: LearnerRecordObservation, lifecycle: LearnerRecordLifecycle,
                               scope: CloudScope, store: StudyStore, current: @MainActor () -> Bool) async throws {
        let journal = try beginJournal(.remove, scope: scope, store: store)
        switch await lifecycle.clear(observed, scope: scope) {
        case .cleared:
            try finishJournal(journal, scope: scope, store: store)
            if current() { reportRemoval(store) }
        case .outcomeUnknown(let pending):
            try finishJournal(journal, with: .remove(pending), scope: scope, store: store)
            if current(), let current = try readJournal(for: scope, store: store) { presentJournal(current, scope: scope, store: store) }
        case .notConfirmed:
            try finishJournal(journal, unresolved: true, scope: scope, store: store)
            if current() { presentJournal(journal, scope: scope, store: store) }
        case .notSent(let error):
            try finishJournal(journal, scope: scope, store: store)
            throw error
        case .recordChanged:
            try finishJournal(journal, scope: scope, store: store)
            throw SyncError.learnerChanged
        case .recordMissing:
            try finishJournal(journal, scope: scope, store: store)
            throw SyncError.recordUnproven
        }
    }

    private func resolveJournal(_ journal: LearnerActionJournal, lifecycle: LearnerRecordLifecycle, scope: CloudScope,
                                store: StudyStore, current: @MainActor () -> Bool) async throws {
        let observation: LearnerRecordObservation?
        var removed: LearnerRecordObservation?
        switch journal.pending {
        case .prepare(let pending):
            if case .prepared(let result) = try await lifecycle.resolve(pending, scope: scope) { observation = result }
            else { observation = nil }
        case .activate(let pending):
            if case .activated(let active, _) = try await lifecycle.resolve(pending, scope: scope) { observation = .active(active) }
            else { observation = nil }
        case .remove(let pending):
            if case .cleared(let current) = try await lifecycle.resolve(pending, scope: scope) { removed = current }
            observation = nil
        case nil: return
        }
        guard current(), try readJournal(for: scope, store: store) == journal else { return }
        if let removed {
            try finishJournal(journal, scope: scope, store: store)
            store.error = nil
            if case .active = removed {
                store.syncMessage = store.t("iCloud confirmed study data was removed earlier. A new sync profile now uses the record. Offline copies remain.",
                                            "iCloud 已确认之前移除了学习数据。该记录现在用于新的同步档案，离线副本仍保留。")
            } else {
                store.syncMessage = store.t("iCloud confirmed study data was removed earlier. Offline copies remain.",
                                            "iCloud 已确认之前移除了学习数据。离线副本仍保留。")
            }
        } else if let observation {
            try finishJournal(journal, scope: scope, store: store)
            // A recovered receipt is evidence, not sync consent.
            present(observation, forRemoval: false, scope: scope, store: store)
        } else {
            presentJournal(journal, scope: scope, store: store)
        }
    }

    private func reportRemoval(_ store: StudyStore) {
        store.error = nil
        store.syncMessage = store.t("Study data was removed from the iCloud record. The version record and offline copies remain.",
                                    "已从 iCloud 记录移除学习数据。版本记录和离线副本仍会保留。")
    }

    nonisolated static func profileID(scopeID: String, key: String, version: String, generation: String) -> String {
        "icloud-member-v1/" + StudyStore.digest([scopeID, key, version, generation].joined(separator: "/"))
    }

    private func profileID(for member: LearnerSyncMembership) -> String {
        Self.profileID(scopeID: member.scopeID, key: member.key, version: member.version, generation: member.generation)
    }

    private func queueMembershipChange(_ change: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let earlier = membershipChange
        let task = Task {
            await earlier?.value
            await change()
        }
        membershipChange = task
        return task
    }

    private func endMembership() {
        let leaving = membership ?? adopting
        membership = nil
        adopting = nil
        relaunchAdoptionID = nil
        if let leaving, let client {
            _ = queueMembershipChange { await client.endMembership(scopeID: leaving.scopeID, key: leaving.key) }
        }
    }

    private func installMembership(_ member: LearnerSyncMembership, record: VersionedRecord, scope: CloudScope,
                                   store: StudyStore, current: @MainActor () -> Bool) async throws {
        guard let client, record.schemaVersion == CloudProjection.appleCourseSchema, member.covers(record), record.revision.identity != nil,
              member.scopeID == scope.id, member.iCloudAccountID == scope.iCloudAccountID
        else { throw SyncError.unrecognizedLearner }
        let (curriculum, apple) = try appleCatalog(for: store)
        let remote = try await coursePayloadWorker.checked(record, membership: member, curriculum: curriculum, apple: apple).replica
        guard current(), let request = pendingSyncOptIn else { return }
        let schema = CloudProjection.appleCourseSchema
        let target = profileID(for: member)
        let bootstrapEpoch: Entry?
        do {
            if store.scope != target {
                bootstrapEpoch = try store.activate(target, initialEpoch: remote.entries[StudyResetPolicy.epochKey])
            } else {
                bootstrapEpoch = nil
            }
        } catch {
            displayedAccountScopeID = scope.id
            reportLearnerError(error, store: store)
            return
        }
        displayedAccountScopeID = scope.id
        let boundary = syncBoundary(for: store)
        @MainActor func currentProfile() -> Bool {
            !Task.isCancelled && pendingSyncOptIn == request && cloudScope == scope && ready &&
                syncBoundary(for: store) == boundary
        }
        do {
            let base = try loadBase(from: store, membership: member)
            let accepted = try await decodeBase(base, membership: member, curriculum: curriculum, apple: apple)
            guard currentProfile() else { return }
            if let accepted {
                let cloudEpoch = try Self.epoch(of: remote)
                let acceptedEpoch = try Self.epoch(of: accepted)
                let state = try store.loadStudyResetState()
                if let attempt = state.attemptedReset, cloudEpoch == acceptedEpoch, cloudEpoch == attempt.previousEpoch {
                    guard state.awaitingChoice == nil else { throw StudyResetFailure.changed }
                    try Self.checkHistory(accepted, remainsIn: remote)
                    presentUnconfirmedReset(attempt, record: record, member: member, scope: scope, store: store, joining: true)
                    return
                }
                if cloudEpoch != boundary.epoch {
                    if acceptedEpoch == cloudEpoch, try store.canReturnFromLocalReset(to: cloudEpoch) {
                        guard state.awaitingChoice == nil, state.attemptedReset == nil else { throw StudyResetFailure.changed }
                        try Self.checkHistory(accepted, remainsIn: remote)
                        resetOffer = ResetOffer(control: .init(id: UUID(), kind: .returnToCloud), boundary: boundary,
                                                membership: member, scope: scope, record: record, joining: true)
                        store.syncMessage = store.t("This device reset locally. Return to the current iCloud progress or stay offline.",
                                                    "此设备已在本地重置。可返回当前 iCloud 进度，或保持离线。")
                        return
                    }
                    guard try StudyResetPolicy.canAdvance(from: accepted, to: remote),
                          let receipt = try StudyResetPolicy.receipt(in: remote)
                    else { throw SyncError.rejoinBoundaryChanged }
                    try presentPeerReset(record, receipt: receipt, member: member, scope: scope, store: store, joining: true)
                    return
                }
                if state.awaitingChoice != nil { throw StudyResetFailure.changed }
                guard acceptedEpoch == boundary.epoch else { throw SyncError.rejoinBoundaryChanged }
                _ = try CloudProjection.receive(accepted, curriculum: curriculum, local: store.replica,
                                                schemaVersion: schema, apple: apple)
                try Self.checkHistory(accepted, remainsIn: remote)
            } else if try Self.epoch(of: remote) != boundary.epoch { throw SyncError.rejoinBoundaryChanged }
            adopting = member
            await queueMembershipChange { await client.adopt(member) }.value
            guard currentProfile(), adopting == member else {
                if pendingSyncOptIn == request, adopting == member { endMembership() }
                return
            }
            // Snapshot after the last suspension: every edit made while the UI was off stays private.
            let snapshot = store.replica
            let projected = try CloudProjection.export(snapshot, curriculum: curriculum, apple: apple)
            // Only a freshly seeded epoch is known to have come from this record without a local base.
            let holdBase = accepted ?? bootstrapEpoch.map { Replica(entries: [$0.key: $0]) }
            try store.holdAppleWorkBeforeRejoining(snapshot, exported: projected, accepted: holdBase)
            try store.saveSyncBase(JSONEncoder().encode(SyncBase(payload: record.payload, revision: record.revision,
                                                                schemaVersion: schema)))
            clearLegacyPreference()
            syncPreferenceGeneration = UUID()
            membership = member
            adopting = nil
            approvedScope = scope
            pendingSyncSetup = nil
            pendingSyncOptIn = nil
            lifecycleTask = nil
            store.error = nil
            let decision = syncPreferenceGeneration
            await rememberConsent(member, store: store)
            guard !Task.isCancelled, syncPreferenceGeneration == decision, membership == member, canSync(scope) else { return }
            await sync()
        } catch {
            if currentProfile() {
                endMembership()
                reportLearnerError(error, store: store)
            }
        }
    }

    private var hasLegacyPreference: Bool {
        defaults.object(forKey: Self.consentScopeKey) != nil || defaults.object(forKey: Self.legacySyncPreferenceKey) != nil
    }

    private func clearLegacyPreference() {
        defaults.removeObject(forKey: Self.consentScopeKey)
        defaults.removeObject(forKey: Self.legacySyncPreferenceKey)
        hasPreviousSyncChoice = hasLegacyPreference
    }

    private func canSync(_ scope: CloudScope) -> Bool {
        guard let member = membership else { return false }
        return approvedScope == scope && cloudScope == scope && member.scopeID == scope.id &&
            member.iCloudAccountID == scope.iCloudAccountID && store?.scope == profileID(for: member)
    }

    private func syncBoundary(for store: StudyStore) -> SyncBoundary {
        SyncBoundary(verification: verificationGeneration, consent: syncPreferenceGeneration,
                     profile: store.generation, scope: store.scope, epoch: store.epoch)
    }

    private func appleCatalog(for store: StudyStore) throws -> (Curriculum, CloudProjection.AppleCatalog) {
        guard let curriculum = store.curriculum, let bundled = store.bundledCourses else { throw ContentError.invalid }
        return (curriculum, try CloudProjection.AppleCatalog(curriculum: curriculum, bundled: bundled))
    }

    private func loadBase(from store: StudyStore, membership: LearnerSyncMembership) throws -> SyncBase? {
        guard let bytes = try store.loadSyncBase() else { return nil }
        return try readBase(bytes, membership: membership)
    }

    private func readBase(_ bytes: Data, membership: LearnerSyncMembership) throws -> SyncBase {
        let base = try JSONDecoder().decode(SyncBase.self, from: bytes)
        guard base.schemaVersion == CloudProjection.appleCourseSchema else { throw SyncError.newerSchema }
        guard membership.covers(.init(payload: base.payload, schemaVersion: CloudProjection.appleCourseSchema,
                                     revision: base.revision)) else {
            throw CloudFailure.revisionMismatch
        }
        return base
    }

    private func decodeBase(_ base: SyncBase?, membership: LearnerSyncMembership,
                            curriculum: Curriculum, apple: CloudProjection.AppleCatalog) async throws -> Replica? {
        guard let base else { return nil }
        return try await coursePayloadWorker.checked(base.record(), membership: membership, curriculum: curriculum, apple: apple).replica
    }

    private func invalidateLocalAccount() {
        revokeSyncDecision()
        verificationGeneration = UUID()
        pending?.cancel()
        syncOperation?.cancel()
        reconnectRetry = nil
        ready = false
        cloudScope = nil
        displayedAccountScopeID = nil
        if let store {
            if store.scope != "guest" {
                do { try store.activate("guest") } catch { store.error = error.localizedDescription }
            }
            if relaunchStatus != .withdrawalFailed && relaunchStatus != .withdrawing {
                store.syncMessage = store.t("Checking iCloud · guest study is available", "正在检查 iCloud · 仍可使用访客模式学习")
            }
        }
    }

    func invalidate() async {
        invalidateLocalAccount()
        if let client { await queueMembershipChange { await client.invalidateAccount() }.value }
    }

    private func observeAccountNotifications() {
        guard accountObservation == nil else { return }
        let dispatch = dispatchAccountEvent
        accountObservation = notifications.publisher(for: CloudKitRecordStore.accountChangedNotification).sink { @Sendable [weak self] _ in
            dispatch { [weak self] in await self?.accountNotification() }
        }
    }

    #if os(macOS)
    private func observeApplicationActivation() {
        let dispatch = dispatchAccountEvent
        applicationActivationObservation = notifications.publisher(for: NSApplication.didBecomeActiveNotification).sink { @Sendable [weak self] _ in
            dispatch { [weak self] in await self?.syncOnApplicationActivation() }
        }
    }

    private func syncOnApplicationActivation() async {
        guard let store, accountChecksInFlight == 0, !store.syncing, pendingSyncOptIn == nil, learnerOffer == nil,
              !checkingStudyReset, resetOffer == nil, previousProgressReview == nil,
              !earlierShare.isBusy, case .idle = earlierShare.stage else { return }
        // Ordinary sync checks the current account without superseding consent or an explicit action.
        if !ready || relaunchStatus == .waiting {
            await checkAccounts()
        } else if enabled {
            await sync()
        }
    }
    #endif

    func accountNotification() async {
        accountChecksInFlight += 1
        defer { finishAccountCheck() }
        invalidateLocalAccount()
        let token = verificationGeneration
        if let client { await queueMembershipChange { await client.invalidateAccount() }.value }
        guard token == verificationGeneration else { return }
        await refresh()
    }
    func refresh(reconnecting expectedScope: CloudScope? = nil) async {
        guard configured, store != nil, !earlierShare.isBusy, relaunchStatus != .checking else { return }
        previousProgressReview = nil
        discardPendingOptIn()
        cancelResetAction()
        earlierShare.invalidate()
        await checkAccounts(reconnecting: expectedScope)
    }

    func checkICloudFromSettings() async {
        guard canCheckICloudFromSettings else { return }
        discardPendingOptIn()
        cancelResetAction()
        await checkAccounts(fromSettings: true)
    }

    private func checkAccounts(reconnecting expectedScope: CloudScope? = nil, fromSettings: Bool = false) async {
        guard let store else { return }
        accountChecksInFlight += 1
        defer { finishAccountCheck() }
        do {
            try startClientIfNeeded()
            observeAccountNotifications()
        } catch {
            if shouldCheckRememberedConsent, relaunchConsentStore != nil { relaunchWaiting(store) }
            store.error = error.localizedDescription
            return
        }
        await verifyAccounts(reconnecting: expectedScope, fromSettings: fromSettings)
    }

    private func verifyAccounts(reconnecting expectedScope: CloudScope? = nil, fromSettings: Bool) async {
        guard let client, let store, relaunchStatus != .checking else { return }
        let previousScope = approvedScope
        if previousScope != nil, waitingForNetworkRetry(store) { return }
        let reconnectAtStart = reconnectGeneration
        let token = UUID()
        verificationGeneration = token
        var boundary = syncBoundary(for: store)
        syncOperation?.cancel()
        reconnectRetry = nil
        ready = false
        let guestEdit = store.editGeneration
        var remembered: SyncRelaunchConsent?
        defer {
            if verificationGeneration == token, relaunchStatus == .checking {
                if remembered != nil, store.editGeneration != guestEdit {
                    relaunchStatus = .guestChanged
                    store.syncMessage = store.t("Guest study is still open. Check iCloud when you’re ready to resume the saved profile.",
                                                "访客学习仍保持打开。准备好返回已保存的档案时，请检查 iCloud。")
                } else {
                    relaunchWaiting(store)
                }
            }
        }
        if shouldCheckRememberedConsent, !enabled, let relaunchConsentStore, relaunchStatus != .guestChanged || fromSettings {
            relaunchStatus = .checking
            store.syncMessage = store.t("Checking the saved iCloud choice… Guest study stays separate.",
                                        "正在检查已保存的 iCloud 选择…访客学习保持独立。")
            do {
                let consent = try await relaunchConsentStore.load(in: store.syncRelaunchDirectory).value
                guard !Task.isCancelled, syncBoundary(for: store) == boundary else { return }
                remembered = consent
                if consent == nil {
                    shouldCheckRememberedConsent = false
                    relaunchStatus = .none
                }
            } catch {
                guard !Task.isCancelled, syncBoundary(for: store) == boundary else { return }
                switch error {
                case SyncRelaunchConsentStore.Failure.invalidGrant, SyncRelaunchConsentStore.Failure.noInstallationIdentity:
                    let withdrawal = requireNewConsent(store)
                    boundary = syncBoundary(for: store)
                    await withdrawal?.value
                    guard !Task.isCancelled, syncBoundary(for: store) == boundary else { return }
                default:
                    iCloudStatus = store.t("Waiting for secure storage on this device", "正在等待本设备的安全存储")
                    return
                }
            }
        }
        do {
            await membershipChange?.value
            guard !Task.isCancelled, token == verificationGeneration,
                  remembered == nil || syncBoundary(for: store) == boundary else { return }
            let state = try await client.refreshAccount(storeID: Self.storeID)
            guard !Task.isCancelled, token == verificationGeneration else { return }
            let current = syncBoundary(for: store) == boundary
            if expectedScope != nil, !current || !enabled { return }
            iCloudStatus = cloudLabel(state.iCloud, store: store)
            if let scope = state.scope {
                if let approvedScope, approvedScope != scope {
                    revokeSyncDecision()
                } else if relaunchStatus == .guestChanged, let cloudScope, cloudScope != scope {
                    await revokeSyncDecision()?.value
                    guard !Task.isCancelled, token == verificationGeneration else { return }
                }
                if let expectedScope, expectedScope != scope {
                    store.error = CloudFailure.accountChanged.localizedDescription
                    await invalidate()
                    return
                }
                cloudScope = scope
                if store.scope != "guest", displayedAccountScopeID != scope.id {
                    try store.activate("guest")
                    displayedAccountScopeID = nil
                }
                ready = true
                if current, let remembered, relaunchStatus == .checking {
                    await resumeRememberedMembership(remembered, scope: scope, store: store, boundary: boundary, guestEdit: guestEdit)
                    return
                }
                if relaunchStatus.blocksSetup { return }
                if !canSync(scope) {
                    store.syncMessage = store.isPreviousProgressCopy
                        ? store.t("Earlier progress is open as a local copy. Sync is off.", "已打开较早进度的本地副本，同步保持关闭。")
                        : store.t("Sync is off. Set up iCloud sync to get started.", "同步已关闭。可在设置中开启 iCloud 同步。")
                }
                if current, canSync(scope) { await sync() }
            } else if let previousScope, current, enabled,
                      isRetryableConnectivityFailure(CloudFailure.iCloudUnavailable(state.iCloud), since: reconnectAtStart) {
                deferUntilReconnect(.verify(previousScope), for: store, since: reconnectAtStart)
            } else {
                let lostAccount = state.iCloud == .noAccount || state.iCloud == .restricted
                let withdrawal = current && (enabled || relaunchStatus == .checking || relaunchStatus == .guestChanged) && lostAccount
                    ? revokeSyncDecision() : nil
                cloudScope = nil
                if lostAccount {
                    if store.scope != "guest" { try store.activate("guest") }
                    displayedAccountScopeID = nil
                }
                if let withdrawal { await withdrawal.value; return }
                if !relaunchStatus.blocksSetup {
                    store.syncMessage = store.t("iCloud sync is unavailable · guest study is available",
                                                "iCloud 同步不可用 · 仍可使用访客模式学习")
                }
            }
        } catch {
            guard token == verificationGeneration else { return }
            let current = syncBoundary(for: store) == boundary
            if expectedScope != nil, !current || !enabled { return }
            ready = false
            iCloudStatus = store.t("Couldn’t check iCloud", "无法检查 iCloud")
            if let previousScope, current, enabled, deferConnectivityFailure(error, action: .verify(previousScope),
                                                                    for: store, since: reconnectAtStart) {
                return
            }
            if relaunchStatus.blocksSetup { return }
            store.syncMessage = "Not synced · account verification failed; existing offline work is preserved"
            store.error = error.localizedDescription
        }
    }

    private func resumeRememberedMembership(_ consent: SyncRelaunchConsent, scope: CloudScope, store: StudyStore,
                                            boundary: SyncBoundary, guestEdit: UUID) async {
        let member = consent.membership
        let profileID = profileID(for: member)
        guard let client, let lifecycle, let relaunchConsentStore, !Task.isCancelled,
              store.scope == "guest", syncBoundary(for: store) == boundary else { return }
        let adoption = UUID()
        func current() -> Bool {
            !Task.isCancelled && relaunchStatus == .checking && ready && cloudScope == scope &&
                syncBoundary(for: store) == boundary && store.editGeneration == guestEdit
        }
        do {
            guard member.scopeID == scope.id, member.iCloudAccountID == scope.iCloudAccountID,
                  member.key == Self.learnerKey else {
                throw SyncRelaunchConsentStore.Failure.invalidGrant
            }
            guard current() else { return }
            let local = try await store.readSyncRelaunchProfile(profileID, consent: consent).value
            guard current() else { return }
            let (curriculum, apple) = try appleCatalog(for: store)
            let base = try readBase(local.base, membership: member)
            guard let accepted = try await decodeBase(base, membership: member, curriculum: curriculum, apple: apple),
                  try Self.epoch(of: accepted) == consent.epoch else {
                throw SyncRelaunchConsentStore.Failure.invalidGrant
            }
            guard current() else { return }
            let observation = try await lifecycle.observe(key: member.key, scope: scope)
            guard current() else { return }
            guard case .active(let active) = observation, member.covers(active.versionedRecord),
                  active.versionedRecord.revision.identity != nil,
                  active.schemaVersion == CloudProjection.appleCourseSchema else {
                throw SyncRelaunchConsentStore.Failure.invalidGrant
            }
            let remote = try await coursePayloadWorker.checked(active.versionedRecord, membership: member,
                                                               curriculum: curriculum, apple: apple).replica
            guard current() else { return }
            guard try Self.epoch(of: remote) == consent.epoch else { throw SyncRelaunchConsentStore.Failure.invalidGrant }
            try Self.checkHistory(accepted, remainsIn: remote)
            _ = try CloudProjection.receive(remote, curriculum: curriculum, local: local.replica,
                                            schemaVersion: CloudProjection.appleCourseSchema, apple: apple)
            let rechecked = try await relaunchConsentStore.load(in: store.syncRelaunchDirectory).value
            guard current() else { return }
            guard rechecked == consent else { throw SyncRelaunchConsentStore.Failure.invalidGrant }
            let latest = try await store.readSyncRelaunchProfile(profileID, consent: consent).value
            guard current() else { return }
            guard latest == local else { throw SyncRelaunchConsentStore.Failure.invalidGrant }
            _ = try await client.verifyCurrent(scope: scope)
            guard current() else { return }
            relaunchAdoptionID = adoption
            adopting = member
            await queueMembershipChange { await client.adopt(member) }.value
            guard current(), relaunchAdoptionID == adoption, adopting == member else {
                if relaunchAdoptionID == adoption { endMembership() }
                return
            }
            do {
                try store.activateSyncRelaunchProfile(profileID, verified: latest)
            } catch {
                if store.scope != "guest" {
                    endMembership()
                    let withdrawal = requireNewConsent(store)
                    do { try store.activate("guest") } catch { store.error = error.localizedDescription }
                    await withdrawal?.value
                    return
                }
                throw error
            }
            displayedAccountScopeID = scope.id
            syncPreferenceGeneration = UUID()
            approvedScope = scope
            membership = member
            adopting = nil
            relaunchAdoptionID = nil
            shouldCheckRememberedConsent = false
            relaunchStatus = .none
            await sync()
        } catch {
            if relaunchAdoptionID == adoption { endMembership() }
            guard current() else { return }
            switch error {
            case is CancellationError: return
            case CloudFailure.accountChanged, CloudFailure.iCloudUnavailable(.noAccount), CloudFailure.iCloudUnavailable(.restricted):
                invalidateLocalAccount()
            case SyncRelaunchConsentStore.Failure.invalidGrant, SyncRelaunchConsentStore.Failure.noInstallationIdentity,
                 is DecodingError, is ContentError, CloudFailure.revisionMismatch, CloudFailure.malformedRecord,
                 SyncError.newerSchema:
                await requireNewConsent(store)?.value
            case let localError as CocoaError where localError.code == .fileNoSuchFile || localError.code == .fileReadNoSuchFile:
                await requireNewConsent(store)?.value
            default:
                relaunchWaiting(store)
            }
        }
    }

    private func requireNewConsent(_ store: StudyStore) -> Task<Void, Never>? {
        revokeSyncDecision(message: store.t("The saved choice no longer matches the verified study profile. Set up iCloud sync to continue.",
                                           "保存的选择已与验证过的学习档案不符。如需继续，请重新设置 iCloud 同步。"))
    }

    private func retryRelaunchIfIdle() async {
        guard relaunchStatus == .waiting || relaunchStatus == .checking else { return }
        guard accountChecksInFlight == 0 else {
            retryRelaunchAfterAccountCheck = true
            return
        }
        await checkAccounts()
    }

    private func finishAccountCheck() {
        accountChecksInFlight -= 1
        guard accountChecksInFlight == 0, retryRelaunchAfterAccountCheck else { return }
        retryRelaunchAfterAccountCheck = false
        Task { [weak self] in await self?.retryRelaunchIfIdle() }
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
        guard let retry = reconnectRetry else {
            guard relaunchStatus == .waiting || relaunchStatus == .checking else { return nil }
            return Task { [weak self] in await self?.retryRelaunchIfIdle() }
        }
        reconnectRetry = nil
        return retryOnReconnect(retry)
    }

    private func retryOnReconnect(_ retry: ReconnectRetry) -> Task<Void, Never> {
        return Task { [weak self] in
            guard let self, let store = self.store, let membership = self.membership,
                  self.approvedScope?.id == membership.scopeID, self.profileID(for: membership) == retry.boundary.scope,
                  self.syncBoundary(for: store) == retry.boundary else { return }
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
        case .recoverable(.accountCheck, nil),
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
        let retry = ReconnectRetry(boundary: syncBoundary(for: store), action: action)
        if networkAvailable == true, reconnectAtStart != reconnectGeneration {
            switch action {
            case .sync: queuedSync = retry.boundary
            case .verify: _ = retryOnReconnect(retry)
            }
        } else {
            reconnectRetry = retry
        }
    }

    func schedule() {
        guard let store, enabled, ready, !store.syncing, !checkingStudyReset, !earlierShare.isBusy else { return }
        let boundary = syncBoundary(for: store)
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            guard !Task.isCancelled, let self, let store = self.store, self.syncBoundary(for: store) == boundary else { return }
            await self.sync()
        }
    }
    func sync() async {
        guard ready, let scope = cloudScope, canSync(scope), let store, !checkingStudyReset, !earlierShare.isBusy else { return }
        guard !waitingForNetworkRetry(store) else { return }
        let boundary = syncBoundary(for: store)
        if store.syncing {
            queuedSync = boundary
            return
        }
        store.syncing = true
        defer {
            syncOperation = nil
            store.syncing = false
        }
        var next = boundary
        while true {
            queuedSync = nil
            let operation = Task { [boundary = next] in await syncVerifiedProfile(boundary: boundary) }
            syncOperation = operation
            await operation.value
            guard let queuedSync, queuedSync == syncBoundary(for: store) else { return }
            next = queuedSync
        }
    }

    private func syncVerifiedProfile(boundary: SyncBoundary) async {
        guard !Task.isCancelled, ready, let client, let scope = cloudScope, canSync(scope), let store,
              let member = membership, syncBoundary(for: store) == boundary else { return }
        guard !waitingForNetworkRetry(store) else { return }
        reconnectRetry = nil
        let reconnectAtStart = reconnectGeneration
        func hasAuthority() -> Bool {
            !Task.isCancelled && canSync(scope) && member == membership && boundary.verification == verificationGeneration &&
                boundary.consent == syncPreferenceGeneration && boundary.profile == store.generation
        }
        func checkContext() throws {
            guard hasAuthority() else { throw CancellationError() }
            guard boundary.epoch == store.epoch else { throw SyncError.progressChanged }
        }
        do {
            guard let base = try loadBase(from: store, membership: member) else { throw CloudFailure.revisionMismatch }
            let hold = try store.appleRejoinHold()
            let (curriculum, apple) = try appleCatalog(for: store)
            let schema = CloudProjection.appleCourseSchema
            var accepted = try await decodeBase(base, membership: member, curriculum: curriculum, apple: apple)
            try checkContext()
            if let accepted {
                guard try Self.epoch(of: accepted) == boundary.epoch else { throw SyncError.rejoinBoundaryChanged }
                _ = try CloudProjection.receive(accepted, curriculum: curriculum, local: store.replica,
                                                schemaVersion: schema, apple: apple)
            }
            let loaded: VersionedRecord?
            do {
                loaded = try await client.load(key: member.key, scope: scope)
            } catch let failure as CloudFailure where failure == .revisionMismatch || failure == .malformedRecord {
                try checkContext()
                try await checkMembershipLoss(member, scope: scope, store: store, checking: checkContext)
                throw failure
            }
            try checkContext()
            guard var remote = loaded else {
                try await checkMembershipLoss(member, scope: scope, store: store, checking: checkContext)
                throw SyncError.recordUnproven
            }
            for _ in 0..<3 {
                try Task.checkCancellation()
                guard member.covers(remote), remote.revision.identity != nil else { throw CloudFailure.revisionMismatch }
                guard remote.schemaVersion == schema else { throw SyncError.newerSchema }
                let observed = try await coursePayloadWorker.checked(remote, membership: member, curriculum: curriculum, apple: apple)
                let minimal = observed.replica
                try checkContext()
                var checked = try CloudProjection.receive(minimal, curriculum: curriculum, local: store.replica,
                                                          schemaVersion: schema, apple: apple)
                if try Self.epoch(of: minimal) != boundary.epoch {
                    guard let accepted, try StudyResetPolicy.canAdvance(from: accepted, to: minimal) else {
                        throw hold == nil ? SyncError.newerSchema : SyncError.rejoinBoundaryChanged
                    }
                    try handlePeerReset(remote, wire: minimal, incoming: checked, accepted: accepted,
                                        member: member, scope: scope, store: store, hold: hold, curriculum: curriculum, apple: apple)
                    return
                }
                let resetState = try store.loadStudyResetState()
                if resetState.awaitingChoice != nil {
                    throw StudyResetFailure.changed
                }
                if let attempt = resetState.attemptedReset {
                    guard attempt.previousEpoch == observed.epoch, let accepted else { throw StudyResetFailure.changed }
                    try Self.checkHistory(accepted, remainsIn: minimal)
                    presentUnconfirmedReset(attempt, record: remote, member: member, scope: scope, store: store, joining: false)
                    return
                }
                if let accepted { try Self.checkHistory(accepted, remainsIn: minimal) }
                let local = try CloudProjection.export(store.replica, curriculum: curriculum, apple: apple)
                guard minimal.entries.allSatisfy({ key, entry in
                    guard let prior = local.entries[key], prior.stamp == entry.stamp else { return true }
                    return prior == entry
                }) else { throw ContentError.invalid }
                if let hold {
                    let pending = try CloudProjection.newChanges(local, against: minimal, holding: hold)
                    checked = hold.keepingLocal(store.replica, outOf: checked, additionally: pending.localOnlyKeys)
                }
                try store.mergeAppleCourses(checked, expectedGeneration: boundary.profile)
                accepted = minimal

                let projected = try CloudProjection.export(store.replica, curriculum: curriculum, apple: apple)
                let outgoing = try hold.map { try CloudProjection.newChanges(projected, against: minimal, holding: $0) }
                let sent = outgoing?.outgoing ?? projected
                try Self.checkHistory(minimal, remainsIn: sent)
                if sent.entries == minimal.entries {
                    try store.saveSyncBase(JSONEncoder().encode(SyncBase(payload: remote.payload, revision: remote.revision,
                                                                        schemaVersion: schema)))
                    try markOrdinaryResetFence(false, store: store)
                    finishSync(store, keepingEarlier: outgoing?.hasLocalOnly == true)
                    return
                }
                if hold != nil {
                    _ = try CloudProjection.receive(sent, curriculum: curriculum, local: store.replica,
                                                    schemaVersion: schema, apple: apple)
                }
                let update = try await coursePayloadWorker.ordinary(sent, against: observed, membership: member,
                                                                   curriculum: curriculum, apple: apple)
                try checkContext()
                try markOrdinaryResetFence(true, store: store)
                let result = try await client.save(payload: update.payload, schemaVersion: schema, key: member.key, scope: scope,
                                                   revision: update.predecessor)
                try checkContext()
                switch result {
                case .saved(let saved):
                    guard member.covers(saved), saved.revision.identity != nil else { throw CloudFailure.revisionMismatch }
                    try store.saveSyncBase(JSONEncoder().encode(SyncBase(payload: saved.payload, revision: saved.revision, schemaVersion: schema)))
                    try markOrdinaryResetFence(false, store: store)
                    accepted = sent
                    let current = try CloudProjection.export(store.replica, curriculum: curriculum, apple: apple)
                    let remaining = try hold.map { try CloudProjection.newChanges(current, against: sent, holding: $0) }
                    if sent.entries == (remaining?.outgoing ?? current).entries {
                        finishSync(store, keepingEarlier: remaining?.hasLocalOnly == true)
                        return
                    }
                    // Edits made while awaiting CloudKit remain local and are sent next.
                    remote = saved
                case .conflict(let server):
                    guard let server else {
                        try await checkMembershipLoss(member, scope: scope, store: store, checking: checkContext)
                        throw SyncError.recordUnproven
                    }
                    remote = server
                }
            }

            throw SyncError.busy
        } catch let failure {
            guard hasAuthority() else { return }
            let error: any Error = boundary.epoch == store.epoch ? failure : SyncError.progressChanged
            if deferConnectivityFailure(error, action: .sync, for: store, since: reconnectAtStart) {
                return
            }
            if case .progressChanged? = error as? SyncError {
                let message = store.t("Not synced · study progress changed during sync; your current progress is saved here.",
                                      "未同步 · 学习进度在同步期间发生变化，当前进度已保存在此设备。")
                store.syncMessage = message
                store.error = message
            } else {
                store.syncMessage = "Not synced · local changes remain pending"
                store.error = error.localizedDescription
            }

            if let failure = error as? CloudFailure {
                switch failure {
                case .accountChanged, .iCloudUnavailable(.noAccount), .iCloudUnavailable(.restricted):
                    await invalidate()
                case .malformedRecord, .revisionMismatch, .payloadTooLarge:
                    // A request queued before this failure must not mask it with another sync.
                    if queuedSync == boundary { queuedSync = nil }
                default: break
                }
            }
        }
    }

    private func checkMembershipLoss(_ member: LearnerSyncMembership, scope: CloudScope, store: StudyStore,
                                     checking checkContext: @MainActor () throws -> Void) async throws {
        guard let lifecycle else { throw CloudFailure.notProvisioned }
        let observation = try await lifecycle.observe(key: member.key, scope: scope)
        try checkContext()
        if case .ended = member.status(in: observation) {
            revokeSyncDecision(message: store.t("This iCloud sync membership has ended. Offline work remains on this device.",
                                                "此 iCloud 同步资格已结束，离线学习记录仍保留在此设备。"))
            store.error = nil
            throw CancellationError()
        }
    }

    private static func epoch(of replica: Replica) throws -> String {
        try replica.get("progress/epoch") ?? "initial"
    }

    private func finishSync(_ store: StudyStore, keepingEarlier: Bool) {
        if store.error == SyncError.rejoinBoundaryChanged.localizedDescription {
            store.error = nil
        }
        store.syncMessage = keepingEarlier
            ? store.t("New changes synced · earlier work is kept on this device", "新更改已同步，较早的学习记录保留在此设备。")
            : "Synced to private iCloud · \(Date().formatted(date: .omitted, time: .shortened))"
    }

    func earlierStudyWorkSummary(for study: StudyStore) throws -> EarlierStudyWorkSummary? {
        guard store === study, study.scope != "guest", let hold = try study.appleRejoinHold() else { return nil }
        let keys = hold.matching(study.replica)
        var actions: Set<String> = []
        var preferences = 0
        var nextDays = 0
        for key in keys {
            if key.hasPrefix("pref/") || key.hasPrefix("saved/") {
                preferences += 1
            } else if key.hasPrefix(study.prefix + "/apple-next/") {
                nextDays += 1
            } else if key.hasPrefix(study.prefix + "/work/"), !key.contains("/reading/") {
                actions.insert(key.hasSuffix("/") ? String(key.dropLast()) : key)
            } else if key.hasPrefix(study.prefix + "/apple-activity/") {
                let parts = key.split(separator: "/")
                guard parts.count == 5, let activity: CloudProjection.AppleActivity = try study.replica.get(key)
                else { throw ContentError.invalid }
                let item = switch activity.item {
                case .lessonText: "text"
                case .verb(let prompt): "verbs/\(prompt)"
                }
                actions.insert("\(study.prefix)/work/\(parts[3])/\(item)")
            }
        }
        guard actions.count + preferences + nextDays > 0 else { return nil }
        return EarlierStudyWorkSummary(studyActions: actions.count, preferencesAndBookmarks: preferences, nextDayChoices: nextDays)
    }

    static func checkHistory(_ predecessor: Replica, remainsIn next: Replica) throws {
        guard predecessor.entries[StudyResetPolicy.receiptKey] == next.entries[StudyResetPolicy.receiptKey],
              predecessor.entries.allSatisfy({ key, prior in
            guard let entry = next.entries[key] else { return false }
            return entry.stamp > prior.stamp || entry == prior
        }) else { throw ContentError.invalid }
    }

    private func cloudLabel(_ state: ICloudAccountState, store: StudyStore) -> String {
        switch state {
        case .available: return store.t("iCloud is available on this device", "本设备可使用 iCloud")
        case .noAccount: return store.t("No iCloud account on this device", "本设备未登录 iCloud")
        case .restricted: return store.t("iCloud is restricted on this device", "本设备的 iCloud 受限")
        case .temporarilyUnavailable: return store.t("iCloud is temporarily unavailable", "iCloud 暂时不可用")
        case .couldNotDetermine: return store.t("Couldn’t determine iCloud availability", "无法确定 iCloud 是否可用")
        }
    }
}

extension AccountController {
    enum PreviousProgressState: Equatable {
        case checking
        case choices(UUID, [StudyStore.PreviousProgress])
        case opening
        case cannotVerify
        case finishRecovery
        case changed
    }

    private struct PreviousProgressReview {
        let id = UUID()
        let owner: UUID
        let scope: CloudScope
        let boundary: SyncBoundary
        var state: PreviousProgressState = .checking
    }

    var canReviewPreviousProgress: Bool {
        configured && ready && cloudScope != nil && client != nil && !enabled &&
            !hasUnresolvedSavedChoice && canStartICloudReview
    }

    func previousProgressState(in owner: UUID) -> PreviousProgressState? {
        guard let review = previousProgressReview, review.owner == owner, let store,
              previousProgressIsCurrent(review, store: store) else { return nil }
        return review.state
    }

    private func previousProgressIsCurrent(_ review: PreviousProgressReview, store: StudyStore) -> Bool {
        !Task.isCancelled && previousProgressReview?.id == review.id && !enabled && ready &&
            !hasUnresolvedSavedChoice && !hasICloudOperation && learnerOffer == nil && resetOffer == nil &&
            !hasEarlierShareReview && cloudScope == review.scope && syncBoundary(for: store) == review.boundary
    }

    func reviewPreviousProgress(in owner: UUID) async {
        guard !Task.isCancelled, canReviewPreviousProgress, let client, let cloudScope, let store else { return }
        let review = PreviousProgressReview(owner: owner, scope: cloudScope, boundary: syncBoundary(for: store))
        previousProgressReview = review
        do {
            await membershipChange?.value
            guard previousProgressIsCurrent(review, store: store) else { return }
            let checked = try await client.verifyCurrent(scope: review.scope)
            guard previousProgressIsCurrent(review, store: store) else { return }
            guard try store.canLeaveForPreviousProgress(accountScope: review.scope.id) else {
                previousProgressReview?.state = .finishRecovery
                return
            }
            let (curriculum, apple) = try appleCatalog(for: store)
            let choices = try await store.reviewPreviousProgress(accountScope: review.scope.id, curriculum: curriculum, apple: apple)
            guard previousProgressIsCurrent(review, store: store) else { return }
            let rechecked = try await client.verifyCurrent(scope: review.scope)
            guard previousProgressIsCurrent(review, store: store), checked == rechecked else { return }
            guard try store.canLeaveForPreviousProgress(accountScope: review.scope.id) else {
                previousProgressReview?.state = .finishRecovery
                return
            }
            previousProgressReview?.state = .choices(review.id, choices)
        } catch {
            guard previousProgressIsCurrent(review, store: store) else { return }
            previousProgressReview?.state = .cannotVerify
        }
    }

    func cancelPreviousProgress(in owner: UUID) {
        if previousProgressReview?.owner == owner { previousProgressReview = nil }
    }

    func openPreviousProgress(_ choice: StudyStore.PreviousProgress, from reviewID: UUID, in owner: UUID) async -> Bool {
        guard let review = previousProgressReview, review.id == reviewID, review.owner == owner, let store, let client,
              previousProgressIsCurrent(review, store: store), case .choices(_, let choices) = review.state,
              choices.contains(choice) else { return false }
        previousProgressReview?.state = .opening
        do {
            _ = try await client.verifyCurrent(scope: review.scope)
        } catch {
            if previousProgressIsCurrent(review, store: store) { previousProgressReview?.state = .cannotVerify }
            return false
        }
        guard previousProgressIsCurrent(review, store: store) else { return false }
        do {
            guard try store.canLeaveForPreviousProgress(accountScope: review.scope.id) else {
                previousProgressReview?.state = .finishRecovery
                return false
            }
            let (curriculum, apple) = try appleCatalog(for: store)
            try store.openPreviousProgress(choice, accountScope: review.scope.id, curriculum: curriculum, apple: apple)
            displayedAccountScopeID = review.scope.id
            previousProgressReview = nil
            store.syncMessage = store.t("Earlier progress is open as a local copy. Sync is off.",
                                        "已打开较早进度的本地副本，同步保持关闭。")
            return true
        } catch {
            previousProgressReview?.state = .changed
            return false
        }
    }

    func returnFromPreviousProgressToGuest() {
        guard !enabled, !hasUnresolvedSavedChoice, canStartICloudReview, let store else { return }
        do {
            try store.returnFromPreviousProgressToGuest()
            displayedAccountScopeID = nil
            store.syncMessage = store.t("Guest study is open. Sync is off.", "已打开访客学习，同步保持关闭。")
        } catch {
            store.error = store.t("Guest study couldn’t be opened. Your current progress stays open.",
                                  "无法打开访客学习。当前学习进度保持打开。")
        }
    }

    enum ReviewedDestructiveAction: Equatable {
        case reset(ProgressResetControl)
        case remove(LearnerActionControl)
    }

    struct DestructiveConfirmation {
        struct Request: Equatable {
            fileprivate let id = UUID()
            let action: ReviewedDestructiveAction
            fileprivate let owner: UUID?
        }

        private(set) var request: Request?

        @MainActor mutating func begin(_ action: ReviewedDestructiveAction, owner: UUID?, in account: AccountController) -> Bool {
            guard request == nil, account.canConfirmDestructive(action, owner: owner) else { return false }
            request = Request(action: action, owner: owner)
            return true
        }

        mutating func cancel() { request = nil }

        @MainActor @discardableResult
        mutating func confirm(_ shown: Request, owner: UUID?, in account: AccountController) -> Task<Void, Never>? {
            guard request == shown, shown.owner == owner else { return nil }
            request = nil
            guard account.canConfirmDestructive(shown.action, owner: owner) else { return nil }
            switch shown.action {
            case .reset(let control): return account.confirmProgressReset(control)
            case .remove(let control): return account.confirmLearnerAction(control)
            }
        }
    }

    func canConfirmDestructive(_ action: ReviewedDestructiveAction, owner: UUID?) -> Bool {
        switch action {
        case .reset(let control):
            return control.kind == .publish && resetOffer?.reviewOwner == owner && canConfirmProgressReset(control)
        case .remove(let control):
            return control.action == .remove && learnerOffer?.reviewOwner == owner && canConfirmLearnerAction(control)
        }
    }

    struct ProgressResetControl: Equatable {
        enum Kind: Equatable { case publish, continueLocally, returnToCloud, stopChecking }
        fileprivate let id: UUID
        let kind: Kind
    }

    private struct ResetOffer {
        let control: ProgressResetControl
        let boundary: SyncBoundary
        let membership: LearnerSyncMembership
        let scope: CloudScope
        let record: VersionedRecord
        let joining: Bool
        var unconfirmedAttempt: StudyResetReceipt? = nil
        var reviewOwner: UUID? = nil
    }

    var progressResetControl: ProgressResetControl? { resetOffer?.control }
    func presentsResetReview(in owner: UUID?) -> Bool {
        resetOffer?.reviewOwner.map { $0 == owner } ?? true
    }

    var canResetStudyLocally: Bool {
        !enabled && !hasUnresolvedSavedChoice && canStartICloudReview
    }

    func canConfirmLocalReset(generation: UUID, epoch: String, from control: SyncPreferenceControl) -> Bool {
        canResetStudyLocally && control == syncPreferenceControl && store?.generation == generation && store?.epoch == epoch
    }

    func resetStudyLocally(generation: UUID, epoch: String, from control: SyncPreferenceControl) {
        guard canConfirmLocalReset(generation: generation, epoch: epoch, from: control), let store else { return }
        store.resetProgress(expectedGeneration: generation)
    }

    private func cancelResetAction() {
        resetTask?.cancel()
        resetTask = nil
        resetOperationID = nil
        pendingResetReviewOwner = nil
        resetOffer = nil
        checkingStudyReset = false
    }

    private func resetStillCurrent(_ offer: ResetOffer, store: StudyStore) -> Bool {
        !Task.isCancelled && ready && cloudScope == offer.scope && store.scope == profileID(for: offer.membership) &&
            syncBoundary(for: store) == offer.boundary &&
            (offer.joining ? !enabled : membership == offer.membership && canSync(offer.scope))
    }

    private func startResetAction(reviewOwner: UUID? = nil, _ action: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        resetOperationID = id
        pendingResetReviewOwner = reviewOwner
        checkingStudyReset = true
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.resetOperationID == id { self.cancelResetActionIfFinished() }
            }
            guard !Task.isCancelled, self.resetOperationID == id else { return }
            await action()
        }
        resetTask = task
        return task
    }

    private func cancelResetActionIfFinished() {
        resetTask = nil
        resetOperationID = nil
        pendingResetReviewOwner = nil
        checkingStudyReset = false
    }

    var canReviewSharedReset: Bool {
        ready && canStartICloudReview && client != nil && cloudScope.map(canSync) == true
    }

    @discardableResult
    func reviewSharedReset(settingsReviewOwner: UUID? = nil) -> Task<Void, Never>? {
        guard canReviewSharedReset, let store, let scope = cloudScope, let member = membership, let client else { return nil }
        earlierShare.invalidate()
        let boundary = syncBoundary(for: store)
        resetOffer = nil
        return startResetAction(reviewOwner: settingsReviewOwner) {
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.syncBoundary(for: store) == boundary && self.membership == member && self.canSync(scope)
            }
            do {
                let resetState = try store.loadStudyResetState()
                guard resetState.awaitingChoice == nil else { throw StudyResetFailure.changed }
                if resetState.attemptedReset != nil { self.pendingResetReviewOwner = nil }
                let (curriculum, apple) = try self.appleCatalog(for: store)
                guard let base = try self.loadBase(from: store, membership: member),
                      let accepted = try await self.decodeBase(base, membership: member, curriculum: curriculum, apple: apple),
                      current() else { return }
                guard let record = try await client.load(key: member.key, scope: scope), member.covers(record), record.revision.identity != nil,
                      record.schemaVersion == CloudProjection.appleCourseSchema else { throw StudyResetFailure.changed }
                let wire = try await self.coursePayloadWorker.checked(record, membership: member, curriculum: curriculum, apple: apple).replica
                guard current() else { return }
                guard try Self.epoch(of: wire) == boundary.epoch, try Self.epoch(of: accepted) == boundary.epoch
                else { throw StudyResetFailure.changed }
                _ = try CloudProjection.receive(wire, curriculum: curriculum, local: store.replica,
                                                schemaVersion: record.schemaVersion, apple: apple)
                try Self.checkHistory(accepted, remainsIn: wire)
                if let attempt = resetState.attemptedReset {
                    guard attempt.previousEpoch == boundary.epoch else { throw StudyResetFailure.changed }
                    self.presentUnconfirmedReset(attempt, record: record, member: member, scope: scope, store: store, joining: false)
                    return
                }
                self.resetOffer = ResetOffer(control: .init(id: UUID(), kind: .publish), boundary: boundary,
                                             membership: member, scope: scope, record: record, joining: false,
                                             reviewOwner: settingsReviewOwner)
            } catch {
                if current() { self.reportResetFailure(error, store: store) }
            }
        }
    }

    func canConfirmProgressReset(_ control: ProgressResetControl) -> Bool {
        guard let store, let offer = resetOffer, offer.control == control else { return false }
        return resetStillCurrent(offer, store: store) && !hasICloudOperation && learnerOffer == nil &&
            !hasEarlierShareReview && !relaunchStatus.blocksSetup
    }

    @discardableResult
    func confirmProgressReset(_ control: ProgressResetControl) -> Task<Void, Never>? {
        guard canConfirmProgressReset(control), let store, let offer = resetOffer else { return nil }
        earlierShare.invalidate()
        resetOffer = nil
        if control.kind == .stopChecking {
            return startResetAction {
                do { try await self.stopCheckingReset(offer, store: store) }
                catch { if self.resetStillCurrent(offer, store: store) { self.reportResetFailure(error, store: store) } }
            }
        }
        if offer.joining {
            return startLearnerAction(scope: offer.scope, store: store) { current in
                do {
                    try await self.acceptPeerReset(offer, store: store)
                    let boundary = self.syncBoundary(for: store)
                    let request = self.pendingSyncOptIn
                    try await self.installMembership(offer.membership, record: offer.record, scope: offer.scope, store: store) {
                        !Task.isCancelled && self.pendingSyncOptIn == request && self.cloudScope == offer.scope &&
                            self.syncBoundary(for: store) == boundary
                    }
                } catch {
                    if current() { self.reportResetFailure(error, store: store) }
                }
            }
        }
        return startResetAction {
            do {
                if control.kind == .publish { try await self.publishStudyReset(offer, store: store) }
                else { try await self.acceptPeerReset(offer, store: store) }
            } catch {
                if self.resetStillCurrent(offer, store: store) { self.reportResetFailure(error, store: store) }
            }
        }
    }

    func dismissProgressReset(_ control: ProgressResetControl) {
        guard resetOffer?.control == control else { return }
        resetOffer = nil
    }

    func canStayOfflineAfterReset(_ control: ProgressResetControl) -> Bool {
        guard let store, let offer = resetOffer, offer.control == control, control.kind != .publish else { return false }
        return resetStillCurrent(offer, store: store)
    }

    func stayOfflineAfterReset(_ control: ProgressResetControl) {
        guard canStayOfflineAfterReset(control), let store else { return }
        revokeSyncDecision(message: store.t("Sync is off. Your earlier work stays on this device.",
                                            "同步已关闭，较早的学习记录仍保留在此设备。"))
    }

    private func publishStudyReset(_ offer: ResetOffer, store: StudyStore) async throws {
        let (curriculum, apple) = try appleCatalog(for: store)
        guard let client, let base = try loadBase(from: store, membership: offer.membership),
              let accepted = try await decodeBase(base, membership: offer.membership, curriculum: curriculum, apple: apple)
        else { throw StudyResetFailure.changed }
        let observed = try await coursePayloadWorker.checked(offer.record, membership: offer.membership,
                                                            curriculum: curriculum, apple: apple).replica
        guard resetStillCurrent(offer, store: store) else { return }
        guard try Self.epoch(of: observed) == store.epoch else { throw StudyResetFailure.changed }
        try Self.checkHistory(accepted, remainsIn: observed)
        let reset = try StudyResetPolicy.makeReset(of: observed, device: store.device)
        let incoming = try CloudProjection.receive(reset.wire, curriculum: curriculum, local: store.replica,
                                                   schemaVersion: offer.record.schemaVersion, apple: apple)
        let payload = try await coursePayloadWorker.encode(reset.wire)
        guard resetStillCurrent(offer, store: store) else { return }
        var state = try store.loadStudyResetState()
        guard state.awaitingChoice == nil else { throw StudyResetFailure.changed }
        guard state.attemptedReset == nil else { throw StudyResetFailure.unconfirmed }
        state.attemptedReset = reset.receipt
        let resetFile = store.studyResetStateFile
        try resetFile.save(state)
        let outcome: CloudSaveResult
        do {
            outcome = try await client.saveReportingDispatch(payload: payload, schemaVersion: offer.record.schemaVersion,
                                                             key: offer.membership.key, scope: offer.scope,
                                                             revision: offer.record.revision)
        } catch is CloudSaveNotDispatched {
            try resetFile.clearAttempt(reset.receipt)
            throw StudyResetFailure.notSent
        } catch {
            throw StudyResetFailure.unconfirmed
        }
        if case .conflict = outcome {
            try resetFile.clearAttempt(reset.receipt)
            throw StudyResetFailure.changed
        }
        guard resetStillCurrent(offer, store: store) else { return }
        guard case .saved(let saved) = outcome, offer.membership.covers(saved),
              let before = offer.record.revision.identity, let after = saved.revision.identity, before != after
        else { throw StudyResetFailure.unconfirmed }
        guard try store.loadStudyResetState().attemptedReset == reset.receipt else { return }
        try applyReset(saved, incoming: incoming, accepted: accepted, store: store, curriculum: curriculum, apple: apple)
    }

    private func recheckResetRecord(_ offer: ResetOffer, store: StudyStore) async throws -> VersionedRecord {
        guard resetStillCurrent(offer, store: store) else { throw StudyResetFailure.changed }
        let latest: VersionedRecord?
        if offer.joining {
            guard let lifecycle else { throw CloudFailure.notProvisioned }
            if case .active(let active) = try await lifecycle.observe(key: offer.membership.key, scope: offer.scope) {
                latest = active.versionedRecord
            } else { latest = nil }
        } else {
            guard let client else { throw CloudFailure.notProvisioned }
            latest = try await client.load(key: offer.membership.key, scope: offer.scope)
        }
        guard resetStillCurrent(offer, store: store), let latest, latest.isSameRecord(as: offer.record),
              offer.membership.covers(latest) else { throw StudyResetFailure.changed }
        return latest
    }

    private func stopCheckingReset(_ offer: ResetOffer, store: StudyStore) async throws {
        let (curriculum, apple) = try appleCatalog(for: store)
        guard let attempt = offer.unconfirmedAttempt, let base = try loadBase(from: store, membership: offer.membership),
              let accepted = try await decodeBase(base, membership: offer.membership, curriculum: curriculum, apple: apple)
        else { throw StudyResetFailure.changed }
        let latest = try await recheckResetRecord(offer, store: store)
        let observed = try await coursePayloadWorker.checked(latest, membership: offer.membership, curriculum: curriculum, apple: apple)
        guard resetStillCurrent(offer, store: store), observed.epoch == attempt.previousEpoch,
              try Self.epoch(of: accepted) == observed.epoch else { throw StudyResetFailure.changed }
        try Self.checkHistory(accepted, remainsIn: observed.replica)
        var state = try store.loadStudyResetState()
        guard state.attemptedReset == attempt, state.awaitingChoice == nil else { throw StudyResetFailure.changed }
        state.attemptedReset = nil
        state.dismissedReset = attempt
        try store.saveStudyResetState(state)
        store.error = nil
        store.syncMessage = offer.joining
            ? store.t("Stopped checking without confirming the Reset. Turn on sync again when you’re ready.",
                      "已停止检查，重置仍未确认。准备好后可再次开启同步。")
            : store.t("Stopped checking without confirming the Reset. No Reset was sent again.",
                      "已停止检查，重置仍未确认。未再次发送重置。")
    }

    private func acceptPeerReset(_ offer: ResetOffer, store: StudyStore) async throws {
        let (curriculum, apple) = try appleCatalog(for: store)
        guard let base = try loadBase(from: store, membership: offer.membership),
              let accepted = try await decodeBase(base, membership: offer.membership, curriculum: curriculum, apple: apple)
        else { throw StudyResetFailure.changed }
        let latest = try await recheckResetRecord(offer, store: store)
        let wire = try await coursePayloadWorker.checked(latest, membership: offer.membership, curriculum: curriculum, apple: apple).replica
        guard resetStillCurrent(offer, store: store) else { throw StudyResetFailure.changed }
        let returning = offer.control.kind == .returnToCloud
        if returning {
            let cloudEpoch = try StudyResetPolicy.epoch(in: wire)
            let state = try store.loadStudyResetState()
            guard try store.canReturnFromLocalReset(to: cloudEpoch), try StudyResetPolicy.epoch(in: accepted) == cloudEpoch,
                  state.awaitingChoice == nil, state.attemptedReset == nil
            else { throw StudyResetFailure.changed }
            try Self.checkHistory(accepted, remainsIn: wire)
        } else {
            guard try StudyResetPolicy.canAdvance(from: accepted, to: wire),
                  try store.loadStudyResetState().awaitingChoice == StudyResetPolicy.receipt(in: wire)
            else { throw StudyResetFailure.changed }
        }
        let incoming = try CloudProjection.receive(wire, curriculum: curriculum, local: returning ? Replica() : store.replica,
                                                   schemaVersion: latest.schemaVersion, apple: apple)
        try applyReset(latest, incoming: incoming, accepted: accepted, store: store, curriculum: curriculum, apple: apple,
                       returningToCloud: returning)
    }

    private func handlePeerReset(_ record: VersionedRecord, wire: Replica, incoming: Replica, accepted: Replica,
                                 member: LearnerSyncMembership, scope: CloudScope, store: StudyStore, hold: AppleRejoinHold?,
                                 curriculum: Curriculum, apple: CloudProjection.AppleCatalog) throws {
        let state = try store.loadStudyResetState()
        guard let receipt = try StudyResetPolicy.receipt(in: wire) else { throw StudyResetFailure.changed }
        try checkObservedReset(receipt, against: state)
        let isOwnConfirmed = state.attemptedReset != nil && state.attemptedReset == receipt
        let local = try CloudProjection.export(store.replica, curriculum: curriculum, apple: apple)
        let localOnly = try StudyResetPolicy.containsLocalOnlyWork(store.replica, study: store.prefix)
        let clean = state.awaitingChoice == nil && !state.pendingOrdinaryWrite && state.attemptedReset == nil && state.dismissedReset == nil &&
            !store.earlierShareEvidence.exists && hold?.matching(store.replica).isEmpty != false &&
            local.entries == accepted.entries && !localOnly
        if clean || isOwnConfirmed {
            try applyReset(record, incoming: incoming, accepted: accepted, store: store, curriculum: curriculum, apple: apple)
        } else {
            try presentPeerReset(record, receipt: receipt, member: member, scope: scope, store: store, joining: false)
        }
    }

    private func applyReset(_ record: VersionedRecord, incoming: Replica, accepted: Replica,
                            store: StudyStore, curriculum: Curriculum, apple: CloudProjection.AppleCatalog,
                            returningToCloud: Bool = false) throws {
        earlierShare.invalidate()
        let local = try CloudProjection.export(store.replica, curriculum: curriculum, apple: apple)
        let base = try JSONEncoder().encode(SyncBase(payload: record.payload, revision: record.revision,
                                                     schemaVersion: record.schemaVersion))
        try store.applyVerifiedStudyReset(incoming, accepted: accepted, localProjection: local,
                                          acknowledgedBase: base, expectedGeneration: store.generation, returningToCloud: returningToCloud)
        resetOffer = nil
        store.error = nil
        store.syncMessage = returningToCloud
            ? store.t("Returned to iCloud progress. The previous local study copy was archived on this device.",
                      "已返回 iCloud 进度，之前的本地学习记录已在此设备存档。")
            : store.t("Continued from the iCloud reset. Earlier local work was kept on this device.",
                                    "已从 iCloud 重置后的进度继续。较早的本地学习记录仍保留在此设备。")
    }

    private func presentPeerReset(_ record: VersionedRecord, receipt: StudyResetReceipt, member: LearnerSyncMembership, scope: CloudScope,
                                  store: StudyStore, joining: Bool) throws {
        var state = try store.loadStudyResetState()
        try checkObservedReset(receipt, against: state)
        state.awaitingChoice = receipt
        try store.saveStudyResetState(state)
        resetOffer = ResetOffer(control: .init(id: UUID(), kind: .continueLocally), boundary: syncBoundary(for: store),
                                membership: member, scope: scope, record: record, joining: joining)
        store.syncMessage = store.t("iCloud study was reset. Keep working offline or continue from the reset.",
                                    "iCloud 学习进度已重置。可继续离线学习，或从重置后的进度继续。")
    }

    private func presentUnconfirmedReset(_ attempt: StudyResetReceipt, record: VersionedRecord, member: LearnerSyncMembership,
                                         scope: CloudScope, store: StudyStore, joining: Bool) {
        resetOffer = ResetOffer(control: .init(id: UUID(), kind: .stopChecking), boundary: syncBoundary(for: store),
                                membership: member, scope: scope, record: record, joining: joining, unconfirmedAttempt: attempt)
        store.syncMessage = store.t("iCloud does not confirm the requested Reset. A request already sent may still take effect.",
                                    "iCloud 尚未确认此次重置。已发送的请求仍可能生效。")
    }

    private func checkObservedReset(_ receipt: StudyResetReceipt, against state: StudyResetState) throws {
        if let latest = state.awaitingChoice, receipt != latest, receipt.sequence <= latest.sequence {
            throw StudyResetFailure.changed
        }
    }

    private func markOrdinaryResetFence(_ pending: Bool, store: StudyStore) throws {
        var state = try store.loadStudyResetState()
        guard state.pendingOrdinaryWrite != pending else { return }
        state.pendingOrdinaryWrite = pending
        try store.saveStudyResetState(state)
    }

    private func reportResetFailure(_ error: any Error, store: StudyStore) {
        let message = switch error as? StudyResetFailure {
        case .changed:
            store.t("Study progress changed. The reset was not applied here; check iCloud again.",
                    "学习进度已更改。本设备未应用重置，请重新检查 iCloud。")
        case .unconfirmed:
            store.t("Reset not confirmed. Check iCloud again; the reset will not be sent again.",
                    "尚未确认重置。可再次检查 iCloud，不会重复发送重置。")
        case .notSent:
            store.t("Reset was not sent. Local work was not changed. Check iCloud before trying again.",
                    "重置未发送，本地记录未更改。请检查 iCloud 后再试。")
        case nil: error.localizedDescription
        }
        store.error = message
        store.syncMessage = message
    }
}

private enum StudyResetFailure: Error {
    case changed, unconfirmed, notSent
}

extension AccountController {
    struct AppleNextChoiceControl {
        fileprivate let consent: SyncPreferenceControl
        let choices: StudyStore.AppleNextChoices
    }

    struct NextLessonStartControl {
        fileprivate let consent: SyncPreferenceControl
        fileprivate let context: StudyStore.NextLessonContext
        fileprivate let path: LearningPath
        fileprivate let lesson: Lesson
        fileprivate let choices: StudyStore.AppleNextChoices?
        let isScheduled: Bool

        var needsResolution: Bool { (choices?.options.count ?? 0) > 1 }
    }

    func appleNextChoiceControl(for store: StudyStore) throws -> AppleNextChoiceControl? {
        guard self.store === store, enabled, canEnableSync, let choices = try store.appleNextChoices() else { return nil }
        return AppleNextChoiceControl(consent: syncPreferenceControl, choices: choices)
    }

    func nextLessonStartControl(path: LearningPath, lesson: Lesson, for store: StudyStore) throws -> NextLessonStartControl {
        let shared = store.isBundledPath(path.id) && store.usesAppleCourseRecord
        if shared && enabled && !canEnableSync { throw StudyStore.AppleNextChoiceError.stale }
        let choices = shared && enabled ? try appleNextChoiceControl(for: store)?.choices : nil
        return NextLessonStartControl(consent: syncPreferenceControl, context: store.nextLessonContext,
                                      path: path, lesson: lesson, choices: choices,
                                      isScheduled: try store.isNextLessonScheduled(path: path, lesson: lesson))
    }

    func startNextLesson(from control: NextLessonStartControl, for store: StudyStore) {
        guard self.store === store else { return }
        do {
            guard control.consent == syncPreferenceControl, control.context == store.nextLessonContext,
                  let path = store.availablePaths.first(where: { $0.id == control.path.id }),
                  path.lessons.contains(control.lesson.id),
                  store.availableLessons.contains(control.lesson) else { throw StudyStore.AppleNextChoiceError.stale }
            let current = try nextLessonStartControl(path: path, lesson: control.lesson, for: store)
            guard current.choices?.observed == control.choices?.observed else { throw StudyStore.AppleNextChoiceError.stale }
            guard !current.needsResolution else { throw StudyStore.AppleNextChoiceError.resolveFirst }
            guard !current.isScheduled, store.start(path: path, at: control.lesson.id, today: false) else { return }
            if enabled && canEnableSync && store.usesAppleCourseRecord && store.isBundledPath(path.id) { schedule() }
        } catch { store.reportAppleNextChoice(error) }
    }

    func resolveAppleNextLesson(_ choice: CloudProjection.AppleNextLesson, from control: AppleNextChoiceControl,
                                for store: StudyStore) {
        guard self.store === store else { return }
        do {
            guard enabled, canEnableSync, control.consent == syncPreferenceControl else { throw StudyStore.AppleNextChoiceError.stale }
            try store.resolveAppleNextLesson(choice, from: control.choices)
            schedule()
        } catch { store.reportAppleNextChoice(error) }
    }
}

actor CoursePayloadWorker {
    func encode(_ replica: Replica) throws -> Data {
        try Task.checkCancellation()
        return try CourseRecordPayload.encode(replica)
    }

    func checked(_ record: VersionedRecord, membership: LearnerSyncMembership, curriculum: Curriculum,
                 apple: CloudProjection.AppleCatalog) throws -> CourseRecordPayload.Checked {
        try Task.checkCancellation()
        return try CourseRecordPayload.checked(record, membership: membership, curriculum: curriculum, apple: apple)
    }

    func ordinary(_ replica: Replica, against record: CourseRecordPayload.Checked, membership: LearnerSyncMembership,
                  curriculum: Curriculum, apple: CloudProjection.AppleCatalog) throws -> CourseRecordPayload.Update {
        try Task.checkCancellation()
        return try CourseRecordPayload.encodeOrdinaryUpdate(replica, against: record, membership: membership,
                                                            curriculum: curriculum, apple: apple)
    }
}

struct SyncBase: Codable {
    var payload: Data
    var revision: CloudRevision
    var schemaVersion: Int?

    func record() throws -> VersionedRecord {
        guard let schemaVersion else { throw CloudFailure.malformedRecord }
        return VersionedRecord(payload: payload, schemaVersion: schemaVersion, revision: revision)
    }
}
private struct LearnerActionJournal: Codable, Equatable {
    enum Kind: String, Codable { case prepare, activate, remove }
    enum Pending: Codable, Equatable {
        case prepare(PendingPreparation), activate(PendingActivation), remove(PendingClear)

        func matches(kind: Kind, scope: String, key: String) -> Bool {
            switch (kind, self) {
            case (.prepare, .prepare(let pending)): pending.scopeID == scope && pending.key == key
            case (.activate, .activate(let pending)): pending.scopeID == scope && pending.key == key
            case (.remove, .remove(let pending)): pending.scopeID == scope && pending.key == key
            default: false
            }
        }
    }

    let id: UUID
    let scope: String
    let kind: Kind
    var pending: Pending?
}

private enum SyncError: LocalizedError {
    case recordUnproven, unrecognizedLearner, learnerChanged, newerSchema, progressChanged, busy, rejoinBoundaryChanged
    var errorDescription: String? {
        switch self {
        case .recordUnproven: return "No compatible iCloud record was confirmed. Nothing was merged or confirmed removed."
        case .unrecognizedLearner: return "This iCloud record is incompatible. Nothing was imported."
        case .learnerChanged: return "The iCloud record or confirmation changed. Check again before making another choice."
        case .newerSchema: return "This cloud profile uses an unsupported schema. The record was not overwritten."
        case .progressChanged: return "Study progress changed during sync. Your current progress is saved here."
        case .busy: return "Other devices are still changing this profile. Local work is safe; tap Sync now again."
        case .rejoinBoundaryChanged: return "The prior iCloud profile or study Reset no longer matches. Earlier work is still kept on this device."
        }
    }
}
struct AccountSettingsView: View {
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    let reviewOwner: UUID?
    let onStartSyncSetup: (UUID) -> Void

    var body: some View {
        if account.configured {
            Section(store.t("iCloud sync", "iCloud 同步")) {
                Text(account.iCloudStatus).foregroundStyle(.secondary)
                Text(store.t("Use the same iCloud account on each device. Turning on sync opens a separate iCloud study profile. Guest study and older profiles are not moved.",
                             "请在各台设备上使用同一个 iCloud 账户。开启同步会打开独立的 iCloud 学习档案，不会迁移访客学习记录或旧档案。")).font(.footnote)
                Text(store.t("Only language, appearance, playback speed, built-in path/goals, built-in lesson progress and saved built-in word IDs sync. Notes, imports, lookup history, raw answers/drafts and personalized passage bodies stay on this device.",
                             "仅同步语言、外观、朗读速度、内置路径与目标、内置课程进度和内置收藏词的标识。笔记、导入内容、查词历史、原始答案与草稿、个性化文章内容仅在此设备保存。")).font(.footnote)
                Text(account.canRememberSync
                     ? store.t("Atelier remembers your choice on this installation when secure storage is available. If you turn sync off, turning it back on won't automatically upload earlier changes. A write already sent to iCloud can still finish.",
                               "安全存储可用时，Atelier 会在本次安装中记住你的选择。关闭同步后再开启，不会自动上传较早的更改。已发往 iCloud 的写入仍可能完成。")
                     : store.t("Sync starts off each time you reopen Atelier. Turning it back on does not upload earlier changes this device has not confirmed as synced. A write already sent to iCloud can still finish.",
                               "每次重新打开 Atelier 时，同步默认关闭。重新开启同步不会上传本设备尚未确认已同步的旧更改。已发送到 iCloud 的写入仍可能完成。")).font(.footnote)
                if account.canRememberSync {
                    #if os(macOS)
                    Text(store.t("Restoring both Atelier’s data and its saved Keychain item from an older backup on this Mac may also restore your old sync choice. Recheck this setting after that kind of restore.",
                                 "如果在同一台 Mac 上从较早的备份同时恢复 Atelier 数据及其钥匙串项目，旧的同步选择也可能恢复。此类恢复后请检查此设置。")).font(.footnote)
                    #else
                    Text(store.t("A device passcode is required to remember sync. If the choice can’t be saved securely, sync stays on only until you quit.",
                                 "记住同步选择需要设备密码。如果无法安全保存选择，同步仅在本次使用期间开启。")).font(.footnote)
                    #endif
                }
                Text(store.t("Checking for sync or removal may read the existing iCloud study record. Checking alone does not enable sync or merge progress.",
                             "检查同步或删除选项时，可能会读取现有的 iCloud 学习记录。仅检查不会开启同步或合并进度。")).font(.footnote)
                let isOn = account.enabled
                let control = account.syncPreferenceControl
                let isAvailable = if case .preference(_, let available, _) = account.syncSettingsPresentation { available } else { false }
                    if isOn {
                        Toggle(store.t("Sync with iCloud", "与 iCloud 同步"), isOn: Binding(get: { isOn }, set: { value in
                            account.setEnabled(value, from: control)
                        }))
                        .accessibilityIdentifier("sync.preference")
                    } else if account.relaunchStatus == .checking {
                        ProgressView(store.t("Checking saved sync choice…", "正在检查已保存的同步选择…"))
                            .accessibilityIdentifier("sync.relaunch.checking")
                        Button(store.t("Turn off sync", "关闭同步")) { account.setEnabled(false, from: control) }
                    } else if account.relaunchStatus == .waiting || account.relaunchStatus == .guestChanged {
                        LabeledContent(store.t("Sync with iCloud", "与 iCloud 同步"), value: store.t("Paused", "已暂停"))
                        Button(store.t("Turn off sync", "关闭同步")) { account.setEnabled(false, from: control) }
                    } else if account.relaunchStatus == .withdrawing {
                        ProgressView(store.t("Removing saved sync choice…", "正在移除已保存的同步选择…"))
                    } else if account.relaunchStatus == .withdrawalFailed {
                        LabeledContent(store.t("Sync with iCloud", "与 iCloud 同步"), value: store.t("Stopped for this session", "本次同步已停止"))
                        Button(store.t("Retry turning off sync", "重试关闭同步")) { account.setEnabled(false, from: control) }
                    } else {
                        LabeledContent(store.t("Sync with iCloud", "与 iCloud 同步"), value: store.t("Off", "已关闭"))
                        Button(store.t("Set Up iCloud Sync", "设置 iCloud 同步")) {
                            guard account.setEnabled(true, from: control) != nil, let setup = account.syncSetupPresentation else { return }
                            onStartSyncSetup(setup.id)
                        }
                        .accessibilityIdentifier("sync.opt-in.start")
                        .disabled(!isAvailable)
                    }
                    if !isOn, account.hasPreviousSyncChoice {
                        Button(store.t("Remove previous sync choice", "移除旧的同步选择")) {
                            account.setEnabled(false, from: control)
                        }
                        .accessibilityIdentifier("sync.remove-previous-choice")
                    }
                    if account.relaunchStatus != .checking && account.relaunchStatus != .withdrawing &&
                        account.relaunchStatus != .withdrawalFailed {
                        let activity = if store.syncing {
                            store.t("Syncing with iCloud", "正在与 iCloud 同步")
                        } else if account.checkingAccounts {
                            store.t("Checking iCloud", "正在检查 iCloud")
                        } else { nil as String? }
                        Button {
                            Task { await account.checkICloudFromSettings() }
                        } label: {
                            SettingsActivityLabel(isOn ? store.t("Sync now", "立即同步") : store.t("Check iCloud", "检查 iCloud"),
                                                  activity: activity)
                        }
                        .disabled(!account.canCheckICloudFromSettings)
                        .accessibilityValue(activity ?? "")
                    }
                    Text(store.syncMessage).font(.footnote)
                    if account.relaunchStatus == .saving {
                        ProgressView(store.t("Saving this device’s sync choice…", "正在保存本设备的同步选择…"))
                    } else if account.relaunchStatus == .sessionOnly {
                        Text(store.t("Sync is on for this session only. Atelier could not save the choice securely.",
                                     "同步仅在本次使用期间开启。Atelier 未能安全保存该选择。")).font(.footnote)
                    }
                    earlierWork
                    if isOn { EarlierShareSettingsView(flow: account.earlierShare, reviewOwner: reviewOwner) }
                    if let control = account.learnerAction {
                        if account.syncSetupPresentation == nil, account.presentsLearnerReview(in: reviewOwner) {
                            learnerConfirmation(control)
                        }
                    } else {
                        removalReview
                        if !account.canReviewRemoval, !account.isCheckingOrSyncing,
                           let reason = account.iCloudActionFeedback, !account.hasUnresolvedSavedChoice {
                            Text(reason).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
            }
        }
    }

    private var removalReview: some View {
        let pending = account.inlineLearnerCheck
        let activity = pending == nil ? nil : store.t("Checking iCloud record", "正在检查 iCloud 记录")
        return HStack {
            Button {
                account.reviewLearnerRecord(forRemoval: true, settingsReviewOwner: reviewOwner)
            } label: {
                SettingsActivityLabel(store.t("Review iCloud record removal", "查看 iCloud 记录删除选项"), activity: activity)
            }
            .disabled(!account.canReviewRemoval)
            .accessibilityValue(activity ?? "")
            Button(store.t("Cancel", "取消")) {
                if let pending { account.cancelSyncOptIn(pending.decision) }
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("sync.opt-in.cancel")
            .opacity(pending == nil ? 0 : 1)
            .accessibilityHidden(pending == nil)
            .disabled(pending == nil)
        }
    }

    @ViewBuilder private func learnerConfirmation(_ control: AccountController.LearnerActionControl) -> some View {
        let content: (title: String, detail: String) = switch control.action {
        case .prepare:
            (store.t("Prepare an empty iCloud record", "准备空白 iCloud 记录"),
             store.t("iCloud reported no record. Preparing one writes format information and a random version, not study data.",
                     "iCloud 未返回记录。准备空白记录只会写入格式信息和随机版本，不会上传学习数据。"))
        case .activate:
            (store.t("Start sync with an empty record", "从空白记录开始同步"),
             store.emptySyncStartMessage)
        case .join:
            (store.t("Join this iCloud study profile", "加入此 iCloud 学习档案"),
             store.t("Use the checked iCloud study profile on this device. Earlier changes on this device are not uploaded automatically.",
                     "在此设备上使用已检查的 iCloud 学习档案。本设备的旧更改不会自动上传。"))
        case .remove:
            (store.t("Remove learning data from iCloud", "从 iCloud 移除学习数据"),
             store.t("This removes learning data, synced settings and bookmarks from iCloud. Offline copies remain. To pause sync, use Turn off sync instead.",
                     "此操作会从 iCloud 移除学习数据、同步设置和收藏。离线副本会保留。如果只是暂停同步，请改用「关闭同步」。"))
        case .recover:
            (store.t("Check the previous action", "检查上一次操作"),
             store.t("Check whether the exact previous action completed. This does not repeat it or turn on sync.",
                     "检查上一次操作是否完成。不会重复执行该操作或开启同步。"))
        case .dismissUnconfirmed:
            (store.t("Dismiss unconfirmed result", "关闭未确认的结果"),
             store.t("There is no exact receipt to check. Dismissing does not confirm the result or repeat the action.",
                     "没有可用于核对的确切回执。关闭提示不会确认结果或重复执行操作。"))
        }
        Text(content.detail).font(.footnote)
        if control.action == .remove {
            ReviewedDestructiveButton(action: .remove(control), reviewOwner: reviewOwner)
        } else {
            Button(content.title) { account.confirmLearnerAction(control) }
                .disabled(!account.canConfirmLearnerAction(control))
        }
        if control.action == .recover {
            Button(store.t("Dismiss unconfirmed result", "关闭未确认的结果")) {
                account.forgetUnconfirmedResult(control)
            }
            .disabled(!account.canConfirmLearnerAction(control))
        }
        if !account.canConfirmLearnerAction(control) {
            Text(store.t("This iCloud action can’t continue right now. Wait for the current check or cancel the review.",
                         "当前无法继续此 iCloud 操作。请等待当前检查完成，或取消此次确认。"))
                .font(.footnote).foregroundStyle(.secondary)
        }
        Button(store.t("Cancel", "取消")) { account.cancelLearnerOffer(control) }
    }

    @ViewBuilder private var earlierWork: some View {
        switch Result(catching: { try account.earlierStudyWorkSummary(for: store) }) {
        case .success(let summary?):
            Text(store.t(
                "Earlier work kept on this device: \(summary.studyActions) study items · \(summary.preferencesAndBookmarks) preferences or bookmarks · \(summary.nextDayChoices) next-lesson decisions",
                "保留在此设备的较早记录：\(summary.studyActions) 项学习记录 · \(summary.preferencesAndBookmarks) 项偏好或收藏 · \(summary.nextDayChoices) 项下节课决定"
            ))
            .font(.footnote)
        case .success(nil):
            EmptyView()
        case .failure(let error):
            Text(error.localizedDescription).font(.footnote)
        }
    }
}
