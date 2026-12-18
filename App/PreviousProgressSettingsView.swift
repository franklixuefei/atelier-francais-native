import SwiftUI

struct PreviousProgressSettingsView: View {
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    @State private var presentationOwner = UUID()
    @State private var showing = false
    let reviewOwner: UUID?

    private var owner: UUID { reviewOwner ?? presentationOwner }
    private var title: String { store.t("Open previous progress on this device", "打开此设备上较早的进度") }

    var body: some View {
        if store.isPreviousProgressCopy {
            Text(store.t("Studying from a local copy. Changes here won’t sync.", "正在使用本地副本学习。这里的更改不会同步。"))
                .font(.footnote).foregroundStyle(.secondary)
            Button(store.t("Return to Guest study", "返回访客学习")) { account.returnFromPreviousProgressToGuest() }
        }
        Button(title) { showing = true }
            .disabled(!account.canReviewPreviousProgress)
            .accessibilityHint(account.enabled ? "" : store.t("If unavailable, check iCloud in Settings first.",
                                                               "若不可用，请先在设置中检查 iCloud。"))
            .sheet(isPresented: $showing, onDismiss: { account.cancelPreviousProgress(in: owner) }) {
                PreviousProgressReviewSheet(owner: owner, title: title)
            }
        if account.enabled {
            Text(store.t("Turn off sync and wait for it to finish before opening a local copy.",
                         "要打开本地副本，请先关闭同步并等待完成。"))
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            Text(store.t("Finding earlier copies requires a verified iCloud account. This doesn’t turn on sync.",
                         "查找较早的副本需要验证 iCloud 账户，但不会开启同步。"))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

private struct PreviousProgressReviewSheet: View {
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Selection?
    let owner: UUID
    let title: String

    private struct Selection {
        let reviewID: UUID
        let choice: StudyStore.PreviousProgress
    }

    private var state: AccountController.PreviousProgressState? { account.previousProgressState(in: owner) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    switch state {
                    case .choices(let reviewID, let rows):
                        if let selection, selection.reviewID == reviewID, rows.contains(selection.choice) {
                            confirmation(selection, opening: false)
                        } else if rows.isEmpty {
                            Text(store.t("No verified earlier progress was found on this device.",
                                         "未在此设备上找到已验证的较早进度。"))
                        } else {
                            Text(localOnly).font(.footnote).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            ForEach(rows) { row in
                                Button {
                                    selection = Selection(reviewID: reviewID, choice: row)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(row.lesson)
                                        Text(context(row)).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    case .opening:
                        if let selection { confirmation(selection, opening: true) }
                    case .checking:
                        ProgressView(store.t("Verifying this device and its local progress…", "正在验证此设备及其本地进度…"))
                    case nil:
                        Text(store.t("Close and reopen this review if the account or profile changed.",
                                     "若账户或档案发生变化，请关闭后重新查看。"))
                    case .cannotVerify:
                        Text(store.t("The account or local files couldn’t be verified. No profile was opened.",
                                     "无法验证账户或本地文件。未打开任何档案。"))
                    case .finishRecovery:
                        Text(store.t("Finish checking the pending iCloud result in Settings first. No profile was opened.",
                                     "请先在设置中完成待确认的 iCloud 结果检查。未打开任何档案。"))
                    case .changed:
                        Text(store.t("This copy changed or couldn’t be read. Close and review the copies again.",
                                     "此副本已更改或无法读取。请关闭后重新查看副本。"))
                    }

                }
            }
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("Close", "关闭")) { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 450, minHeight: 360)
        #endif
        .task { await account.reviewPreviousProgress(in: owner) }
        .onDisappear { account.cancelPreviousProgress(in: owner) }
    }

    private var localOnly: String {
        store.t("Study from a separate local copy. Sync stays off, and your other profiles are kept. Nothing from this copy is uploaded when you rejoin iCloud.",
                "使用独立的本地副本学习。同步保持关闭，其他档案仍会保留。重新加入 iCloud 时不会上传此副本中的内容。")
    }

    @ViewBuilder private func confirmation(_ selection: Selection, opening: Bool) -> some View {
        let activity = opening ? store.t("Verifying and opening local progress", "正在验证并打开本地进度") : nil
        VStack(alignment: .leading, spacing: 6) {
            Text(store.t("Open this local copy?", "要打开此本地副本吗？"))
                .font(.headline).accessibilityAddTraits(.isHeader)
            Text(selection.choice.lesson)
            Text(context(selection.choice)).font(.subheadline).foregroundStyle(.secondary)
            Text(localOnly).font(.footnote).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        Button {
            Task {
                if await account.openPreviousProgress(selection.choice, from: selection.reviewID, in: owner) { dismiss() }
            }
        } label: {
            SettingsActivityLabel(store.t("Open local copy", "打开本地副本"), activity: activity)
        }
        .disabled(opening)
        .accessibilityValue(activity ?? "")
        Button(store.t("Cancel", "取消"), role: .cancel) { self.selection = nil }
            .disabled(opening)
    }

    private func context(_ choice: StudyStore.PreviousProgress) -> String {
        let reviews = choice.wordReviews == 1
            ? store.t("1 word reviewed", "已复习 1 个词")
            : store.t("\(choice.wordReviews) words reviewed", "已复习 \(choice.wordReviews) 个词")
        let copy = choice.hasOfflineCopy ? store.t("Local copy", "本地副本") : nil
        return [choice.path?.text(store.language), choice.date, reviews, copy].compactMap { $0 }.joined(separator: " · ")
    }
}
