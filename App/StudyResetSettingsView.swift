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
                    Text(store.t("Reset progress for this iCloud study profile? Saved words and preferences remain. This does not remove the iCloud record.",
                                 "要重置此 iCloud 学习档案的进度吗？收藏词汇和偏好将保留，不会删除 iCloud 记录。"))
                        .font(.footnote)
                    Button(store.t("Reset synced progress", "重置同步进度"), role: .destructive) {
                        account.confirmProgressReset(control)
                    }
                    Button(store.t("Cancel", "取消")) { account.dismissProgressReset(control) }
                case .continueLocally:
                    Text(store.t("This profile was reset in iCloud. Continuing starts from iCloud’s new progress. Earlier work stays on this device and will not be uploaded.",
                                 "此档案的 iCloud 进度已重置。继续后将使用 iCloud 中的新进度。较早的学习记录仍保留在此设备，不会上传。"))
                        .font(.footnote)
                    Button(store.t("Continue from reset", "从重置后的进度继续")) {
                        account.confirmProgressReset(control)
                    }
                    Button(store.t("Stay offline", "保持离线")) { account.stayOfflineAfterReset(control) }
                case .returnToCloud:
                    Text(store.t("This device reset locally; iCloud progress did not change. Returning restores the existing iCloud progress and archives this device’s previous study work without uploading it.",
                                 "仅此设备做过本地重置，iCloud 进度未变。返回将恢复现有 iCloud 进度，并将此设备之前的学习记录存档，不会上传。"))
                        .font(.footnote)
                    Button(store.t("Return to iCloud progress", "返回 iCloud 进度")) {
                        account.confirmProgressReset(control)
                    }
                    Button(store.t("Stay offline", "保持离线")) { account.stayOfflineAfterReset(control) }
                case .stopChecking:
                    Text(store.t("iCloud hasn’t confirmed this Reset. Stopping the check keeps your work and won’t resend the request. A request already sent may still take effect; you’ll be asked before switching to that progress.",
                                 "iCloud 尚未确认此次重置。停止检查会保留你的学习记录，不会重新发送请求。已发送的请求仍可能生效，届时会先询问是否切换进度。"))
                        .font(.footnote)
                    Button(store.t("Stop checking this Reset", "停止检查此次重置")) {
                        account.confirmProgressReset(control)
                    }
                    Button(store.t("Stay offline", "保持离线")) { account.stayOfflineAfterReset(control) }
                }
            } else if account.checkingStudyReset {
                ProgressView(store.t("Checking iCloud progress…", "正在检查 iCloud 进度…"))
            } else if account.enabled {
                Button(store.t("Review synced progress reset", "查看同步进度重置")) {
                    account.reviewSharedReset(settingsReviewOwner: reviewOwner)
                }
                .disabled(!account.ready || store.syncing)
            } else {
                Button(store.t("Reset study progress on this device", "仅在此设备重置学习进度"), role: .destructive) {
                    localReset = LocalReset(profile: store.generation, epoch: store.epoch, consent: account.syncPreferenceControl)
                    confirmLocalReset = true
                }
                .disabled(!account.canResetStudyLocally)
                Text(store.t("A local reset does not enable iCloud sync or change progress on another device.",
                             "本地重置不会开启 iCloud 同步，也不会更改其他设备的进度。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .confirmationDialog(store.t("Reset this device’s study progress?", "要重置此设备的学习进度吗？"),
                            isPresented: $confirmLocalReset, titleVisibility: .visible, presenting: localReset) { choice in
            Button(store.t("Reset progress", "重置进度"), role: .destructive) {
                account.resetStudyLocally(generation: choice.profile, epoch: choice.epoch, from: choice.consent)
            }
            Button(store.t("Cancel", "取消"), role: .cancel) {}
        } message: { _ in
            Text(store.t("Saved words, imports, lookups, companion records and preferences will remain.",
                         "收藏词汇、导入课程、查词记录、伴学资料和偏好将保留。"))
        }
    }
}
