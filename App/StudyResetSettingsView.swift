import SwiftUI

struct StudyResetSettingsView: View {
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    let reviewOwner: UUID?
    @State private var localReset: LocalReset?
    @State private var confirmLocalReset = false

    private struct LocalReset {
        let profile: UUID
        let epoch: String
        let consent: AccountController.SyncPreferenceControl
    }

    var body: some View {
        Group {
            if let control = account.progressResetControl {
                switch control.kind {
                case .publish where !account.presentsResetReview(in: reviewOwner):
                    EmptyView()
                case .publish:
                    Text(store.t("Resetting starts this shared study profile’s progress over. Saved words and preferences remain.",
                                 "重置会让此共享学习档案的进度重新开始。收藏词汇和偏好将保留。"))
                        .font(.footnote)
                    ReviewedDestructiveButton(action: .reset(control), reviewOwner: reviewOwner)
                    Button(store.t("Cancel", "取消")) { account.dismissProgressReset(control) }
                case .continueLocally:
                    Text(store.t("This profile was reset in iCloud. Continuing starts from iCloud’s new progress. Earlier work stays on this device and will not be uploaded.",
                                 "此档案的 iCloud 进度已重置。继续后将使用 iCloud 中的新进度。较早的学习记录仍保留在此设备，不会上传。"))
                        .font(.footnote)
                    Button(store.t("Continue from reset", "从重置后的进度继续")) {
                        account.confirmProgressReset(control)
                    }
                    .disabled(!account.canConfirmProgressReset(control))
                    stayOffline(control)
                case .returnToCloud:
                    Text(store.t("This device reset locally; iCloud progress did not change. Returning restores the existing iCloud progress and archives this device’s previous study work without uploading it.",
                                 "仅此设备做过本地重置，iCloud 进度未变。返回将恢复现有 iCloud 进度，并将此设备之前的学习记录存档，不会上传。"))
                        .font(.footnote)
                    Button(store.t("Return to iCloud progress", "返回 iCloud 进度")) {
                        account.confirmProgressReset(control)
                    }
                    .disabled(!account.canConfirmProgressReset(control))
                    stayOffline(control)
                case .stopChecking:
                    Text(store.t("iCloud hasn’t confirmed this Reset. Stopping the check keeps your work and won’t resend the request. A request already sent may still take effect; you’ll be asked before switching to that progress.",
                                 "iCloud 尚未确认此次重置。停止检查会保留你的学习记录，不会重新发送请求。已发送的请求仍可能生效，届时会先询问是否切换进度。"))
                        .font(.footnote)
                    Button(store.t("Stop checking this Reset", "停止检查此次重置")) {
                        account.confirmProgressReset(control)
                    }
                    .disabled(!account.canConfirmProgressReset(control))
                    stayOffline(control)
                }
                if account.presentsResetReview(in: reviewOwner), !account.canConfirmProgressReset(control) {
                    status(control.kind == .publish
                           ? store.t("This reset can’t continue right now. Wait for the current check or cancel this review.",
                                     "当前无法继续重置。请等待当前检查完成，或取消此次确认。")
                           : store.t("This reset can’t continue right now. Wait for the current check; you can also turn off sync in Settings.",
                                     "当前无法继续重置。请等待当前检查完成；也可在设置中关闭同步。"))
                }
            } else if account.checkingStudyReset || (account.enabled && !account.hasUnresolvedSavedChoice) {
                let activity = account.checkingStudyReset ? store.t("Checking iCloud progress", "正在检查 iCloud 进度") : nil
                Button {
                    account.reviewSharedReset(settingsReviewOwner: reviewOwner)
                } label: {
                    SettingsActivityLabel(store.t("Review synced progress reset", "查看同步进度重置"), activity: activity)
                }
                .disabled(!account.canReviewSharedReset)
                .accessibilityValue(activity ?? "")
                if !account.canReviewSharedReset, !account.isCheckingOrSyncing, !account.checkingStudyReset {
                    status(account.iCloudActionFeedback ?? store.t("Check iCloud before reviewing a progress reset.",
                                                                    "请先检查 iCloud，再查看进度重置。"))
                }
            } else if account.hasUnresolvedSavedChoice {
                if let reason = account.iCloudActionFeedback { status(reason) }
            } else {
                Button(store.t("Reset study progress on this device", "仅在此设备重置学习进度"), role: .destructive) {
                    guard account.canResetStudyLocally else { return }
                    localReset = LocalReset(profile: store.generation, epoch: store.epoch, consent: account.syncPreferenceControl)
                    confirmLocalReset = true
                }
                .disabled(!account.canResetStudyLocally)
                .confirmationDialog(store.t("Reset this device’s study progress?", "要重置此设备的学习进度吗？"),
                                    isPresented: $confirmLocalReset, titleVisibility: .visible, presenting: localReset) { choice in
                    Button(store.t("Reset progress", "重置进度"), role: .destructive) {
                        account.resetStudyLocally(generation: choice.profile, epoch: choice.epoch, from: choice.consent)
                    }
                    .disabled(!account.canConfirmLocalReset(generation: choice.profile, epoch: choice.epoch, from: choice.consent))
                    Button(store.t("Cancel", "取消"), role: .cancel) {}
                } message: { choice in
                    Text(account.canConfirmLocalReset(generation: choice.profile, epoch: choice.epoch, from: choice.consent)
                         ? store.t("Saved words, imports, lookups, companion records and preferences will remain.",
                                   "收藏词汇、导入课程、查词记录、伴学资料和偏好将保留。")
                         : store.t("This reset no longer applies to the current study profile. Cancel and check the profile before trying again.",
                                   "此次重置不再适用于当前学习档案。请先取消，并在重试前检查档案。"))
                }
                if !account.canResetStudyLocally, !account.isCheckingOrSyncing, let reason = account.iCloudActionFeedback { status(reason) }
                Text(store.t("A local reset does not enable iCloud sync or change progress on another device.",
                             "本地重置不会开启 iCloud 同步，也不会更改其他设备的进度。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func stayOffline(_ control: AccountController.ProgressResetControl) -> some View {
        Button(store.t("Stay offline", "保持离线")) { account.stayOfflineAfterReset(control) }
            .disabled(!account.canStayOfflineAfterReset(control))
    }

    private func status(_ message: String) -> some View {
        Text(message).font(.footnote).foregroundStyle(.secondary)
    }
}

struct SettingsActivityLabel: View {
    let title: String
    let activity: String?

    init(_ title: String, activity: String?) {
        self.title = title
        self.activity = activity
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer(minLength: 8)
            DelayedActivityIndicator(active: activity != nil)
        }
    }
}

struct DelayedActivityIndicator: View {
    let active: Bool
    @State private var showsProgress = false

    var body: some View {
        Color.clear
            .frame(width: 20, height: 20)
            .overlay {
                if active && showsProgress { ProgressView().controlSize(.small) }
            }
            .accessibilityHidden(true)
            .task(id: active) {
                showsProgress = false
                guard active, (try? await Task.sleep(for: .milliseconds(220))) != nil, !Task.isCancelled else { return }
                showsProgress = true
            }
    }
}

struct ReviewedDestructiveButton: View {
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    @State private var confirmation = AccountController.DestructiveConfirmation()
    @State private var showsAlert = false
    let action: AccountController.ReviewedDestructiveAction
    let reviewOwner: UUID?

    var body: some View {
        let current = account.canConfirmDestructive(action, owner: reviewOwner)
        Button(presentation.action, role: .destructive) {
            if confirmation.begin(action, owner: reviewOwner, in: account) { showsAlert = true }
        }
        .disabled(!current)
        .accessibilityIdentifier(presentation.identifier)
        .alert(presentation.title, isPresented: $showsAlert, presenting: confirmation.request) { request in
            Button(store.t("Cancel", "取消"), role: .cancel) { confirmation.cancel() }
            Button(presentation.action, role: .destructive) {
                guard request.action == action else { return }
                confirmation.confirm(request, owner: reviewOwner, in: account)
            }
            .disabled(!current)
        } message: { _ in
            Text(presentation.message)
        }
        .onChange(of: showsAlert) { _, visible in if !visible { confirmation.cancel() } }
        .onChange(of: action) { _, _ in dismiss() }
        .onChange(of: reviewOwner) { _, _ in dismiss() }
        .onChange(of: current) { _, available in if !available { dismiss() } }
        .onDisappear { dismiss() }
    }

    private func dismiss() {
        confirmation.cancel()
        showsAlert = false
    }

    private var presentation: (title: String, action: String, message: String, identifier: String) {
        switch action {
        case .reset:
            (store.t("Reset synced progress?", "重置同步进度？"),
             store.t("Reset synced progress", "重置同步进度"),
             store.t("Learning progress for this shared profile will restart across synced devices. Saved words and preferences remain. The iCloud record is not removed.",
                     "此共享学习档案的进度将在同步设备上重新开始。收藏词汇和偏好将保留，不会移除 iCloud 记录。"),
             "sync.reset.confirm-review")
        case .remove:
            (store.t("Remove learning data from iCloud?", "从 iCloud 移除学习数据？"),
             store.t("Remove learning data from iCloud", "从 iCloud 移除学习数据"),
             store.t("Sync turns off here. iCloud keeps only a new random version, format information and Apple metadata, not learning data, synced settings or bookmarks. Offline copies remain. To pause, use Turn off sync instead.",
                     "本设备将关闭同步。iCloud 仅保留新的随机版本、格式信息和 Apple 元数据，不保留学习数据、同步设置或收藏。离线副本会保留。若只想暂停，请改用「关闭同步」。")
                 + "\n\n" + store.emptySyncStartMessage,
             "sync.remove.confirm-review")
        }
    }
}

extension StudyStore {
    var emptySyncStartMessage: String {
        t("Starting sync with an empty record opens a new, empty study profile. Earlier progress won’t appear in it or upload automatically.",
          "从空白记录开启同步会打开一个全新的空白学习档案。旧进度不会出现在其中，也不会自动上传。")
    }
}
