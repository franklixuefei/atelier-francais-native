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
            .sheet(isPresented: $showing, onDismiss: { account.cancelPreviousProgress(in: owner) }) {
                PreviousProgressReviewSheet(owner: owner, title: title)
            }
        if account.enabled {
            Text(store.t("Turn off sync and wait for it to finish before opening a local copy.",
                         "要打开本地副本，请先关闭同步并等待完成。"))
                .font(.footnote).foregroundStyle(.secondary)
        } else if !account.ready {
            Text(store.t("Verify this device’s iCloud account in Settings to find its earlier copies.",
                         "请先在设置中验证此设备的 iCloud 账户，再查找该账户较早的副本。"))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

private struct PreviousProgressReviewSheet: View {
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    @Environment(\.dismiss) private var dismiss
    let owner: UUID
    let title: String

    private var state: AccountController.PreviousProgressState? { account.previousProgressState(in: owner) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    switch state {
                    case .choices(let reviewID, let rows):
                        if rows.isEmpty {
                            Text(store.t("No verified earlier progress was found on this device.",
                                         "未在此设备上找到已验证的较早进度。"))
                        }
                        ForEach(rows) { row in
                            PreviousProgressChoiceRow(choice: row, context: context(row), localOnly: localOnly) { choice in
                                Task { if await account.openPreviousProgress(choice, from: reviewID, in: owner) { dismiss() } }
                            }
                        }
                    case .checking, .opening:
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

                } header: {
                    Text(localOnly)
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

    private func context(_ choice: StudyStore.PreviousProgress) -> String {
        let reviews = choice.wordReviews == 1
            ? store.t("1 word reviewed", "已复习 1 个词")
            : store.t("\(choice.wordReviews) words reviewed", "已复习 \(choice.wordReviews) 个词")
        let copy = choice.hasOfflineCopy ? store.t("Local copy", "本地副本") : nil
        return [choice.path?.text(store.language), choice.date, reviews, copy].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct PreviousProgressChoiceRow: View {
    @EnvironmentObject private var store: StudyStore
    @State private var confirming = false
    let choice: StudyStore.PreviousProgress
    let context: String
    let localOnly: String
    let open: (StudyStore.PreviousProgress) -> Void

    var body: some View {
        Button {
            confirming = true
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(choice.lesson)
                Text(context).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .alert(store.t("Open this local copy?", "要打开此本地副本吗？"),
               isPresented: $confirming, presenting: choice) { shown in
            Button(store.t("Cancel", "取消"), role: .cancel) {}
            Button(store.t("Open local copy", "打开本地副本")) { open(shown) }
        } message: { shown in
            Text(shown.lesson + "\n" + context + "\n\n" + localOnly)
        }
    }
}
