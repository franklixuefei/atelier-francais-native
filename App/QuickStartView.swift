import AtelierSpeech
import SwiftUI

private struct StartWordCardsFromGuideKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var startWordCardsFromGuide: (() -> Void)? {
        get { self[StartWordCardsFromGuideKey.self] }
        set { self[StartWordCardsFromGuideKey.self] = newValue }
    }
}

struct QuickStartInvitation: View {
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    let openGuide: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(store.t("New to Atelier?", "第一次使用 Atelier？"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(StudyStore.needsQuickStartVoiceSetup(speech.voiceAvailability)
                 ? store.t("Learn how Today works and how to add a French device voice.",
                           "了解如何使用「今日」，以及如何添加法语设备语音。")
                 : store.t("Learn what’s in Today and where to find extra practice.",
                           "了解「今日」的内容，以及在哪里进行额外练习。"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { buttons }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) { buttons }
            }
        }
    }

    private var buttons: some View {
        Group {
            Button(store.t("Quick guide", "快速指南"), action: openGuide)
                .buttonStyle(.bordered)
            Button(store.t("Not now", "暂不"), action: store.dismissQuickStart)
                .buttonStyle(.plain)
        }
        .controlSize(.large)
    }
}

struct QuickStartView: View {
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    @Environment(\.dismiss) private var dismiss
    @Environment(\.usesStudySidebar) private var usesStudySidebar
    @Environment(\.startWordCardsFromGuide) private var startWordCards
    let fromToday: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                guideItem(store.t("Follow Today", "跟随「今日」"),
                          store.t("Today tracks the work assigned for this lesson and resumes where you left off.",
                                  "「今日」记录本课的指定任务，并从上次停下的地方继续。"))
                if let startWordCards, store.plan?.words.isEmpty == false {
                    Button(action: startWordCards) {
                        Label(store.t("Start word cards", "开始单词卡"), systemImage: "arrow.right")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else if fromToday, store.plan?.words.isEmpty == false {
                    NavigationLink {
                        ActivityView(activity: .vocab, showsWordCardHint: true)
                            .onAppear { store.dismissQuickStart() }
                    } label: {
                        Label(store.t("Start word cards", "开始单词卡"), systemImage: "arrow.right")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else if !fromToday {
                    Text(store.t("Return to Today in the study window to resume your assignment.",
                                 "回到学习窗口的「今日」，即可继续学习。"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                guideItem(store.t("Explore on your own", "自由探索"),
                          store.t("Browse words or texts, practise verbs, or look up grammar. Only work in a Today assignment counts toward the plan.",
                                  "可以浏览单词和文本、练习动词或查阅语法。只有在「今日」指定任务中完成的学习才计入计划。"))
                guideItem(store.t("Find your courses and settings", "查找课程与设置"), navigationHint)
                if store.scope == "guest" {
                    Text(store.t("You can study offline as a guest. Your progress stays on this device.",
                                 "访客可以离线学习，进度仅保存在此设备。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if StudyStore.needsQuickStartVoiceSetup(speech.voiceAvailability) {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text(store.t("Add French speech", "添加法语语音"))
                            .font(.headline).accessibilityAddTraits(.isHeader)
                        Text(store.t("You can study now. An installed French voice can read words without recordings and full passages.",
                                     "你现在就可以开始学习。安装法语语音后，设备可朗读没有录音的单词和整篇文章。"))
                        SettingsView.VoiceRecoveryNotice()
                    }
                }
                if fromToday {
                    Button(store.t("Not now", "暂不")) {
                        store.dismissQuickStart()
                        dismiss()
                    }
                    .controlSize(.large)
                }
            }
            .padding(24)
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(store.t("Quick guide", "快速指南"))
    }

    private func guideItem(_ title: String, _ copy: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(copy).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var navigationHint: String {
        #if os(macOS)
        store.t("Find courses, grammar and textbook notes under Library in the sidebar. Choose Settings in the app menu, or press ⌘,.",
                "在边栏的「学习库」中查找课程、语法和教材笔记。要打开设置，请使用应用菜单中的「设置」，或按 ⌘,。")
        #else
        usesStudySidebar
            ? store.t("Find courses, grammar and textbook notes under Library in the sidebar. Settings has its own row.",
                      "在边栏的「学习库」中查找课程、语法和教材笔记。「设置」是边栏中的独立项目。")
            : store.t("Find courses, grammar and textbook notes in the Library tab. Use the gear in the toolbar for Settings.",
                      "在「学习库」标签页中查找课程、语法和教材笔记。点按工具栏中的齿轮打开「设置」。")
        #endif
    }
}
