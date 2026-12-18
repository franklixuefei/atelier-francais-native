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

struct QuickStartView: View {
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    @Environment(SpeechPlaybackPreparation.self) private var speechPreparation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.usesStudySidebar) private var usesStudySidebar
    @Environment(\.startWordCardsFromGuide) private var startWordCards
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var sample = QuickStartSample.first
    @State private var sampleAudio = UUID()
    var onStart: (() -> Void)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                introduction
                guideStep(1, store.t("Find your next step on Today", "在「今日」找到下一步")) {
                    todaySample
                } explanation: {
                    Text(store.t("Resume opens the next item in your lesson. Work in Today counts toward your plan.",
                                 "「继续」会打开本课的下一项。在「今日」完成的学习才计入计划。"))
                }
                Divider()
                guideStep(2, store.t("Try a word card", "试一张单词卡")) {
                    wordSample
                } explanation: {
                    Text(store.t("Listen when audio is available, then try Reviewed · Next. This sample doesn’t save progress.",
                                 "有音频时可以听发音，再试试「已复习 · 下一个」。示例不会保存进度。"))
                }
                Divider()
                guideStep(3, store.t("Explore beyond Today", "探索「今日」之外的内容")) {
                    navigationSample
                } explanation: {
                    Text(navigationHint)
                }
                if StudyStore.needsQuickStartVoiceSetup(speech.voiceAvailability) {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text(store.t("Add French speech", "添加法语语音"))
                            .font(.headline).accessibilityAddTraits(.isHeader)
                        Text(speech.recordingCredits == nil
                             ? store.t("You can study without audio. Install a French voice to hear words, examples, and full passages.",
                                       "无需音频也可以学习。安装法语语音后，即可收听单词、例句和整篇文章。")
                             : store.t("You can keep studying without a voice. Install a French voice to hear prompts without a recording.",
                                       "没有设备语音也可以继续学习。安装法语语音后，即可收听没有录音的内容。"))
                            .foregroundStyle(.secondary)
                        SettingsView.VoiceRecoveryNotice()
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 620, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { actions }
        .navigationTitle(store.t("Quick guide", "快速指南"))
        .onDisappear(perform: stopSampleAudio)
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 8) {
            if onStart != nil {
                WelcomeCatArtwork()
                    .frame(width: 156, height: 156)
                    .padding(.bottom, 4)
            }
            Text(onStart == nil ? store.t("How to use Atelier", "如何使用 Atelier") :
                    store.t("Welcome to Atelier", "欢迎使用 Atelier"))
                .font(.largeTitle.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if store.scope == "guest" {
                Text(store.t("Study offline as a guest. Your progress stays on this device.",
                             "访客可以离线学习，进度仅保存在此设备。"))
                    .foregroundStyle(.secondary)
            }
        }
    }
    private func guideStep<Sample: View, Explanation: View>(_ number: Int, _ title: String,
        @ViewBuilder sample: () -> Sample, @ViewBuilder explanation: () -> Explanation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(number).").monospacedDigit().foregroundStyle(.secondary)
                Text(title).fontWeight(.semibold)
            }
            .font(.title3)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            sample()
            explanation()
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var todaySample: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(store.t("Today · Sample", "今日 · 示例"), systemImage: "sun.max")
                .font(.footnote).foregroundStyle(.secondary)
            StudyResumeLabel(title: store.t("Resume word 1", "继续第 1 个单词"))
                .padding(.horizontal, 12)
                .foregroundStyle(colorScheme == .dark ? Color.black : .white)
                .background(colorScheme == .dark ? Color.white : .black, in: RoundedRectangle(cornerRadius: 10))
        }
        .accessibilityElement(children: .combine)
    }

    private var wordSample: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(store.t("Word card · Sample", "单词卡 · 示例"))
                .font(.footnote).foregroundStyle(.secondary)
            SpokenText(text: sample.prompt, target: sampleTarget)
                .font(.title.weight(.semibold))
                .id(sample)
                .transition(.opacity)
            Text(store.t("Card \(sample.cardNumber) of 8", "第 \(sample.cardNumber) 张，共 8 张"))
                .font(.subheadline)
            ProgressView(value: Double(sample.reviewed), total: 8)
                .tint(.primary)
                .accessibilityHidden(true)
            Text(sampleProgress)
                .font(.footnote)
                .foregroundStyle(.secondary)
            SpeechButtons(text: sample.prompt, showsVoiceRecovery: false,
                          style: .excerpt(listenTitle: store.t("Listen", "听发音")), target: sampleTarget)
            if sample == .first {
                Button(store.t("Reviewed · Next", "已复习 · 下一个"), action: advanceSample)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityHint(store.t("Changes only this sample.", "仅更改此示例。"))
            } else {
                Label(store.t("Sample complete", "示例已完成"), systemImage: "checkmark")
                    .font(.subheadline)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
    }

    private var sampleProgress: String {
        store.t("\(sample.reviewed) of 8 reviewed · Sample", "已复习 \(sample.reviewed) 个，共 8 个 · 示例")
    }

    private var sampleTarget: PronunciationTarget { PronunciationTarget(scope: sampleAudio) }

    private func stopSampleAudio() {
        speechPreparation.cancel(scope: sampleAudio)
        if speech.lastTarget == sampleTarget { speech.stop() }
    }

    private func advanceSample() {
        var next = sample
        guard let transition = next.review(reduceMotion: reduceMotion) else { return }
        stopSampleAudio()
        var transaction = Transaction(animation: transition == .crossfade ? .easeOut(duration: 0.22) : nil)
        transaction.disablesAnimations = transition == .immediate
        withTransaction(transaction) { sample = next }
        AccessibilityNotification.Announcement(sampleProgress).post()
    }

    private var navigationSample: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(store.t("Navigation · Sample", "导航 · 示例"))
                .font(.footnote).foregroundStyle(.secondary)
            Label(Destination.library.title(store), systemImage: Destination.library.icon)
                .font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Destination.libraryDestinations) { destination in
                    Label(usesStudySidebar ? destination.title(store) : destination.compactTitle(store),
                          systemImage: destination.icon)
                }
            }
            .padding(.leading, 12)
            Divider()
            Label(usesStudySidebar ? store.t("Settings · App section", "设置 · 应用分组")
                                   : store.t("Settings · Toolbar gear", "设置 · 工具栏齿轮"),
                  systemImage: Destination.settings.icon)
        }
        .font(.subheadline)
    }

    private var navigationHint: String {
        #if os(macOS)
        store.t("Find Settings under App in the sidebar or in the app menu (Command-comma). Library stays separate.",
                "在边栏的「应用」分组或应用菜单中打开「设置」（Command 加逗号）。「学习库」是独立分组。")
        #else
        usesStudySidebar
            ? store.t("Look under Library in the sidebar. Find Settings in the separate App section.",
                      "请查看边栏中的「学习库」。「设置」位于独立的「应用」分组。")
            : store.t("Open the Library tab for references. Settings is a separate gear in the toolbar.",
                      "打开「学习库」标签页查看参考资料。点按工具栏中的齿轮打开「设置」。")
        #endif
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { actionButtons }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) { actionButtons }
        }
        .controlSize(.large)
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    @ViewBuilder private var actionButtons: some View {
        if let onStart {
            Button(store.t("Skip", "跳过")) { dismiss() }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("welcome.skip")
            Button(store.t("Start studying", "开始学习"), action: onStart)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("welcome.start")
        } else if let startWordCards, store.plan?.words.isEmpty == false {
            Button(action: startWordCards) {
                Label(store.t("Start word cards", "开始单词卡"), systemImage: "arrow.right")
            }
            .buttonStyle(.borderedProminent)
        } else {
            Text(store.t("Return to Today in the study window to resume your assignment.",
                         "回到学习窗口的「今日」，即可继续学习。"))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
