import SwiftUI

struct EarlierShareRow: Identifiable {
    let id = UUID()
    let title: String
    let detail: String?

    @MainActor static func describe(_ changes: [EarlierShareChange], in local: Replica, store: StudyStore,
                                    apple: CloudProjection.AppleCatalog) throws -> [Self] {
        try changes.map { change in
            let entry = change.after
            let parts = entry.key.split(separator: "/", omittingEmptySubsequences: false)
            let planID = parts.count > 3 && parts.first == "study" ? String(parts[3]) : nil
            let plan = try planID.flatMap { try local.get("\(store.prefix)/plan/\($0)", as: DayPlan.self) }
            let assignment = plan.map { "\($0.lesson.title) · \($0.date)" }
            switch change.kind {
            case .preference:
                let label: String
                let value: String
                switch entry.key {
                case "pref/theme":
                    label = store.t("Appearance", "外观")
                    let theme = try valueOf(entry, as: String.self)
                    value = theme == "dark" ? store.t("Dark", "深色")
                        : theme == "light" ? store.t("Light", "浅色") : store.t("System", "跟随系统")
                case "pref/language":
                    label = store.t("Language", "语言")
                    let language = try valueOf(entry, as: String.self)
                    value = language == "zh" ? "简体中文" : language == "en" ? "English" : store.t("System", "跟随系统")
                case "pref/rate":
                    label = store.t("Playback speed", "朗读速度")
                    value = "\(try valueOf(entry, as: Double.self).formatted())×"
                case CloudProjection.applePathPreference:
                    label = store.t("Course path", "课程路径")
                    let path = try valueOf(entry, as: String.self)
                    value = apple.paths[path]?.label.text(store.language) ?? store.t("Built-in course", "内置课程")
                default:
                    label = entry.key == DailyGoal.vocabulary.rawValue
                        ? store.t("Daily word goal", "每日单词目标") : store.t("Daily verb goal", "每日变位目标")
                    value = try valueOf(entry, as: Int.self).formatted()
                }
                return Self(title: label, detail: value)
            case .bookmark:
                let mark = try valueOf(entry, as: CloudProjection.AppleBookmark.self)
                let word = apple.words[String(entry.key.dropFirst("saved/".count))]
                return Self(title: mark.saved ? store.t("Save word", "收藏单词") : store.t("Remove saved word", "取消收藏"),
                            detail: word?.prompt)
            case .assignment:
                return Self(title: store.t("Study assignment", "学习任务"), detail: assignment)
            case .assignmentChange:
                return Self(title: store.t("Study assignment change", "学习任务变更"), detail: assignment)
            case .review:
                let word = apple.words[parts.dropFirst(5).joined(separator: "/")]
                let reviewed = entry.value == nil ? false : try valueOf(entry, as: Bool.self)
                return Self(title: reviewed ? store.t("Word reviewed", "单词已复习") : store.t("Undo word review", "撤销单词复习"),
                            detail: [word?.prompt, assignment].compactMap { $0 }.joined(separator: " · "))
            case .activity:
                let activity = try valueOf(entry, as: CloudProjection.AppleActivity.self)
                return Self(title: activityTitle(activity.item, positive: activity.positive, store: store), detail: assignment)
            case .outcome:
                if entry.value == nil { return Self(title: store.t("Clear a recorded outcome", "清除已保存的结果"), detail: assignment) }
                let item: CloudProjection.AppleActivity.Item
                let positive: Bool
                if parts.count > 4, parts[4] == "text" {
                    item = .lessonText
                    positive = try valueOf(entry, as: Bool.self)
                } else {
                    item = .verb("")
                    positive = try valueOf(entry, as: CheckedOutcome.self).correct
                }
                return Self(title: activityTitle(item, positive: positive, store: store), detail: assignment)
            case .todayActivity:
                let hint = try valueOf(entry, as: CloudProjection.AppleTodayActivity.self)
                let activity = switch hint.activity {
                case .vocab: store.t("Word cards", "单词卡")
                case .text: store.t("Lesson text", "课程文本")
                case .verbs: store.t("Verb practice", "动词变位")
                case .reading: store.t("Reading", "阅读")
                }
                return Self(title: store.t("Resume activity", "继续学习"), detail: [activity, assignment].compactMap { $0 }.joined(separator: " · "))
            case .nextLesson:
                let next: CloudProjection.AppleNextLesson
                if parts.count == 6 { next = try valueOf(entry, as: CloudProjection.AppleNextDecision.self).destination }
                else { next = try valueOf(entry, as: CloudProjection.AppleNextLesson.self) }
                let title = apple.lessons[next.lessonID]?.title
                let path = apple.paths[next.pathID]?.label.text(store.language)
                return Self(title: store.t("Next study lesson", "下一节学习课程"),
                            detail: [title, path, parts.count > 3 ? String(parts[3]) : nil].compactMap { $0 }.joined(separator: " · "))
            }
        }
    }

    private static func valueOf<T: Decodable>(_ entry: Entry, as type: T.Type) throws -> T {
        guard let value = entry.value else { throw ContentError.invalid }
        return try JSONDecoder().decode(type, from: value)
    }

    @MainActor private static func activityTitle(_ item: CloudProjection.AppleActivity.Item, positive: Bool, store: StudyStore) -> String {
        switch item {
        case .lessonText:
            positive ? store.t("Lesson text marked read", "课程文本已标为已读") : store.t("Undo lesson text mark", "撤销课程文本的已读标记")
        case .verb:
            positive ? store.t("Correct verb form", "正确的动词变位") : store.t("Incorrect verb form", "不正确的动词变位")
        }
    }
}

struct EarlierShareSettingsView: View {
    @ObservedObject var flow: EarlierShareFlow
    let reviewOwner: UUID?
    @EnvironmentObject private var account: AccountController
    @EnvironmentObject private var store: StudyStore
    @State private var choices: Set<UUID> = []
    @State private var dismissing: AccountController.EarlierSharePendingControl?
    @State private var showDismissal = false

    var body: some View {
        Group {
            if flow.reviewOwner == nil || flow.reviewOwner == reviewOwner {
                switch flow.stage {
                case .idle: start
                case .select(let selection): picker(selection)
                case .review(let review): confirmation(review)
                }
            }
            if case .idle = flow.stage {
                let noWork = store.t("There is no earlier shared-course work to review.", "没有可查看的较早共享课程记录。")
                ZStack(alignment: .leading) {
                    Text(noWork).hidden().accessibilityHidden(true)
                    Text(flow.message ?? store.t("Review earlier changes before sharing.", "分享前请查看较早的更改。"))
                }
                .font(.footnote).foregroundStyle(.secondary)
            } else if (flow.reviewOwner == nil || flow.reviewOwner == reviewOwner), let message = flow.message, !flow.isBusy {
                Text(message).font(.footnote)
            }
        }
        .confirmationDialog(store.t("Stop checking this unconfirmed Share?", "停止检查此次未确认的分享？"),
                            isPresented: $showDismissal, titleVisibility: .visible, presenting: dismissing) { control in
            Button(store.t("Stop checking", "停止检查"), role: .destructive) {
                account.dismissEarlierShare(control)
            }
            .disabled(account.earlierSharePendingControl != control)
            Button(store.t("Cancel", "取消"), role: .cancel) {}
        } message: { _ in
            Text(store.t("This does not confirm or repeat the Share. Unconfirmed earlier work stays on this device.",
                         "这样做不会确认或重复此次分享。未确认的较早记录仍保留在此设备。"))
        }
    }

    @ViewBuilder private var start: some View {
        if store.earlierShareEvidence.exists {
            let pending = account.earlierSharePendingControl
            Button {
                if let pending { account.recoverEarlierShare(pending) }
            } label: {
                SettingsActivityLabel(store.t("Check previous Share", "检查上一次分享"), activity: activity)
            }
            .disabled(pending == nil)
            .accessibilityValue(activity ?? "")
            Button(store.t("Stop checking this Share", "停止检查此次分享")) {
                if let pending {
                    dismissing = pending
                    showDismissal = true
                }
            }
            .disabled(pending == nil)
        } else {
            Button {
                choices = []
                if let live = account.earlierShareAuthority() { flow.review(live, settingsReviewOwner: reviewOwner) }
            } label: {
                SettingsActivityLabel(store.t("Review earlier work to share", "查看可分享的较早记录"), activity: activity)
            }
            .disabled(!account.earlierShareAvailable)
            .accessibilityValue(activity ?? "")
        }
    }

    private var activity: String? {
        if flow.isPublishing { return store.t("Sharing selected changes", "正在分享已选更改") }
        return flow.isBusy ? store.t("Checking earlier study work", "正在检查较早的学习记录") : nil
    }

    @ViewBuilder private func picker(_ selection: EarlierShareFlow.Selection) -> some View {
        Text(store.t("Choose which earlier changes to share. Some changes also need their original assignment or earlier decision selected.",
                     "请选择要分享的较早更改。有些更改还需要选择原始学习任务或较早的决定。")).font(.footnote)
        ForEach(selection.rows) { row in
            Toggle(isOn: Binding(get: { choices.contains(row.id) }, set: { selected in
                if selected { choices.insert(row.id) } else { choices.remove(row.id) }
            })) { rowLabel(row) }
                .disabled(flow.isBusy)
        }
        if selection.unavailable > 0 {
            Text(store.t("\(selection.unavailable) other earlier changes cannot be shared as part of this review.",
                         "另有 \(selection.unavailable) 项较早更改无法在此次查看中分享。")).font(.footnote)
        }
        Button {
            if let live = account.earlierShareAuthority() {
                flow.reviewSelection(choices, draftID: selection.id, live: live)
            }
        } label: {
            SettingsActivityLabel(store.t("Review selected changes", "查看已选更改"), activity: activity)
        }
        .disabled(choices.isEmpty || !account.earlierShareAvailable)
        .accessibilityValue(activity ?? "")
        Button(store.t("Cancel", "取消")) { flow.cancel(selection.id) }
            .disabled(flow.isBusy)
    }

    @ViewBuilder private func confirmation(_ review: EarlierShareFlow.Review) -> some View {
        Text(store.t("Only the changes shown below will be shared. iCloud keeps one receipt for the latest Share, not a history of past Shares.",
                     "仅分享下方显示的更改。iCloud 只保留最新一次分享的回执，不保留以往的分享记录。")).font(.footnote)
        ForEach(review.rows) { rowLabel($0) }
        if review.unavailable > 0 {
            Text(store.t("Not included: \(review.unavailable) selected changes need related work or can no longer be shared.",
                         "未包含：\(review.unavailable) 项已选更改需要关联记录，或已无法分享。")).font(.footnote)
            ForEach(Array(review.unavailableTitles.enumerated()), id: \.offset) { _, title in
                Text(title).font(.footnote).foregroundStyle(.secondary)
            }
        }
        Button {
            if let live = account.earlierShareAuthority() { flow.confirm(review.id, live: live) }
        } label: {
            SettingsActivityLabel(store.t("Share these changes", "分享这些更改"), activity: activity)
        }
        .disabled(review.rows.isEmpty || !account.earlierShareAvailable)
        .accessibilityValue(activity ?? "")
        Button(store.t("Back to selection", "返回选择")) { flow.back(review.id) }
            .disabled(flow.isBusy)
        Button(store.t("Cancel", "取消")) { flow.cancel(review.id) }
            .disabled(flow.isBusy)
    }

    private func rowLabel(_ row: EarlierShareRow) -> some View {
        VStack(alignment: .leading) {
            Text(row.title)
            if let detail = row.detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
        }
    }
}
