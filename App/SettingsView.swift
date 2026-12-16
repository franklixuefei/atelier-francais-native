import SwiftUI
import AtelierSpeech

struct SettingsView: View {
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    @Environment(FrenchPronunciation.self) private var speech
    @Environment(SpeechPlaybackPreparation.self) private var speechPreparation
    @State private var resetGeneration: UUID?
    @State private var exporting = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var goalFieldWidth = 104.0
    @State private var vocabulary: String?
    @State private var conjugation: String?
    @State private var goalInputErrors: [DailyGoal: DailyGoal.InputError] = [:]
    @State private var savedTiming: StudyStore.GoalTiming?
    @FocusState private var focusedGoal: DailyGoal?

    var body: some View {
        let displayedGeneration = store.generation
        Form {
            Section(store.t("Help", "帮助")) {
                NavigationLink(store.t("How to use Atelier", "如何使用 Atelier")) { QuickStartView() }
                Link(store.t("Privacy policy", "隐私政策"), destination: URL(string: "https://franklixuefei.github.io/atelier-francais/privacy/")!)
                Link(store.t("Support", "支持"), destination: URL(string: "https://franklixuefei.github.io/atelier-francais/support/")!)
            }
            Section(store.t("Preferences", "偏好设置")) {
                Picker(store.t("Interface language", "界面语言"), selection: binding("pref/language", store.languagePreference)) {
                    Text(store.t("System", "跟随设备")).tag("system")
                    Text("English").tag("en"); Text("简体中文").tag("zh")
                }
                Picker(store.t("Appearance", "外观"), selection: binding("pref/theme", store.theme)) {
                    Text(store.t("Device", "设备")).tag("system")
                    Text(store.t("Light", "浅色")).tag("light")
                    Text(store.t("Dark", "深色")).tag("dark")
                }
                Picker(store.t("Next study day's path", "下个学习日的路径"),
                       selection: Binding(get: { store.pathID }, set: store.selectPath)) {
                    ForEach(store.availablePaths) { path in Text(store.pathLabel(path)).tag(path.id) }
                }
                Text(store.t("Path changes take effect on your next study day.", "路径更改从下个学习日生效。")).font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                dailyGoalFields
            } header: {
                Text(store.t("Daily goals", "每日目标"))
            } footer: {
                Text(store.t("New goals apply today if you haven’t started studying, otherwise on your next study day. Each lesson uses only its own words and forms.",
                             "尚未开始学习时，目标今日生效；否则下个学习日生效。每课只分配该课已有的单词和动词变位。"))
            }
            #if os(macOS)
            .controlSize(.large)
            #endif
            Section(store.t("Native French pronunciation", "原生法语发音")) {
                HStack {
                    Text(store.t("Requested playback speed", "请求的朗读速度"))
                    Spacer()
                    SpeechSpeedPicker()
                }

                Text(store.t("Listen and Replay use the new speed if they haven’t been handed off for playback. Recordings can also change speed while playing. Device Voice can’t change speed after it’s queued; timing varies by voice.",
                             "朗读或重播尚未交给播放系统时，会使用新的速度。录音播放中也可以变速。设备语音加入播放队列后无法变速，实际时长因声音而异。"))
                    .font(.footnote).foregroundStyle(.secondary)
                VoiceSelectionControls()
                VStack(alignment: .leading, spacing: 8) {
                    Text(store.t("Device voice preview", "设备语音试听")).font(.headline)
                    SpeechButtons(text: StudyStore.deviceVoicePreview, showsVoiceRecovery: false)
                }
                #if os(macOS)
                .padding(.vertical, 6)
                #endif
                Text(store.t("Recorded words use their original speaker. Other prompts use an installed French voice.",
                             "有录音的单词使用原录音者的声音；其他内容使用已安装的法语语音。"))
                    .font(.footnote).foregroundStyle(.secondary)
                Text(store.t("Your device voice choice stays on this device. Neither playback source needs a microphone or network.", "设备语音选择仅保存在本机。两种发音来源均不需要麦克风或网络。")).font(.footnote).foregroundStyle(.secondary)
            }
            #if os(macOS)
            .controlSize(.large)
            #endif
            Section(store.t("Recording credits", "录音鸣谢")) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(store.t("Nicolas Vion recorded these words for the Shtooka Project’s Base Audio Libre de Mots Français (fra-balm-voc).",
                                 "这些单词由 Nicolas Vion 录制，来自 Shtooka 项目的 Base Audio Libre de Mots Français（fra-balm-voc）。"))
                    Text(store.t("The package notice lists © 2006–2007 Nicolas Vion and identifies CC BY 2.0 FR. These are copyright years, not a recording date range; one included recording is dated April 21, 2008.",
                                 "资源包声明载有 © 2006–2007 Nicolas Vion，并注明 CC BY 2.0 FR 许可。这里的年份是版权声明年份，并非录制日期范围；其中一段录音的日期为 2008 年 4 月 21 日。"))
                    Text(verbatim: store.t("Historical source address: http://shtooka.net/audio-base/fra/",
                                           "原始来源网址：http://shtooka.net/audio-base/fra/"))
                    Text(store.t("We converted the FLAC files to 64 kb/s mono MP3, trimmed silence at the start and end, and normalized the volume. Credit does not imply that Nicolas Vion or the Shtooka Project endorses Atelier.",
                                 "我们将 FLAC 文件转换为 64 kb/s 单声道 MP3，裁去开头和结尾的静音，并对音量进行归一化。署名不代表 Nicolas Vion 或 Shtooka 项目为 Atelier 背书。"))
                }
                .font(.footnote)
                .textSelection(.enabled)
                Link(store.t("Shtooka package notice (archive)", "Shtooka 资源包声明（存档）"),
                     destination: URL(string: "https://web.archive.org/web/20241229021857id_/https://packs.shtooka.net/fra-balm-voc/readme.txt")!)
                Link(store.t("CC BY 2.0 FR license", "CC BY 2.0 FR 许可条款"),
                     destination: URL(string: "https://creativecommons.org/licenses/by/2.0/fr/")!)
            }
            AccountSettingsView()
            Section(store.t("Your data", "你的数据")) {
                Button(account.configured
                       ? store.t("Export this profile's study backup", "导出此档案的学习备份")
                       : store.t("Export study backup", "导出学习备份")) { exporting = true }
                Button(store.t("Reset study progress", "重置学习进度"), role: .destructive) {
                    guard displayedGeneration == store.generation else { return }
                    resetGeneration = displayedGeneration
                }
                Text(resetExplanation)
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section(store.t("Native-port limits", "原生版本限制")) {
                Text(store.t("New text-only JSON packs are supported. ZIP/audio imports, course revision replacement, browser-state migration and erase-all-data are not implemented. Companion JSON uses the native schema, not the web export schema.",
                             "支持新纯文本 JSON 课程包。尚未实现 ZIP/音频导入、课程修订替换、浏览器数据迁移及全部数据删除。伴学 JSON 使用原生格式，并非网页导出格式。"))
                    .font(.footnote)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(store.t("Settings", "设置"))
        #if os(iOS)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if focusedGoal != nil { focusedGoalSaveBar }
        }
        #endif
        .onChange(of: store.scope) { _, _ in clearGoalDrafts() }
        .onChange(of: displayedGeneration) { _, generation in
            if resetGeneration != generation { resetGeneration = nil }
        }
        .onDisappear { speechPreparation.stop(speech) }
        .confirmationDialog(account.configured
                            ? store.t("Reset this profile's progress? Saved words and preferences stay.", "重置此档案的进度？保留收藏词汇和偏好。")
                            : store.t("Reset study progress? Saved words and preferences stay.", "重置学习进度？保留收藏词汇和偏好。"),
                            isPresented: resetPresented, titleVisibility: .visible, presenting: resetGeneration) { generation in
            Button(store.t("Reset progress", "重置进度"), role: .destructive) {
                store.resetProgress(expectedGeneration: generation)
            }
            Button(store.t("Cancel", "取消"), role: .cancel) { resetGeneration = nil }
        }
        .fileExporter(isPresented: $exporting, document: backup, contentType: .json, defaultFilename: "atelier-study-backup") { result in
            if case .failure(let error) = result { store.error = error.localizedDescription }
        }
    }
    var backup: JSONDocument<Replica> { JSONDocument(value: store.replica) }
    func binding<T: Codable>(_ key: String, _ value: T) -> Binding<T> {
        Binding(get: { store.read(key, fallback: value) }, set: { store.set(key, $0) })
    }

    private var resetPresented: Binding<Bool> {
        Binding(get: { resetGeneration == store.generation },
                set: { if !$0 { resetGeneration = nil } })
    }

    private var resetExplanation: String {
        let local = store.t("Reset removes the active study history, drills, mistakes and readings from view; saved words, lookups, imported courses, companion records, grammar references and preferences remain.",
                            "重置会清除当前可见的学习历史、练习、错误和阅读；保留收藏、查词、课程包、伴学记录、语法参考和偏好设置。")
        return account.configured
            ? local + store.t(" An epoch prevents old offline work from returning after sync.", "新的进度纪元会防止旧离线进度在同步后恢复。")
            : local
    }

    private var hasGoalDraft: Bool { vocabulary != nil || conjugation != nil }
    private var saveGoalsTitle: String { store.t("Save goals", "保存目标") }
    private var goalValidationMessage: String? {
        switch focusedGoal.flatMap({ goalInputErrors[$0] }) ?? goalInputErrors[.vocabulary] ?? goalInputErrors[.conjugation] {
        case .notPositiveInteger:
            store.t("Enter a positive whole number.", "请输入正整数。")
        case .tooLarge:
            store.t("Number too large. Try a smaller one.", "数字太大，请输入较小的数字。")
        case nil:
            nil
        }
    }

    #if os(iOS)
    private var focusedGoalSaveBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { focusedGoalValidation; focusedGoalSaveButton }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .trailing, spacing: 4) { focusedGoalValidation; focusedGoalSaveButton }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
    }

    @ViewBuilder private var focusedGoalValidation: some View {
        if let goalValidationMessage {
            Text(goalValidationMessage)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var focusedGoalSaveButton: some View {
        Button(saveGoalsTitle, action: saveGoals)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!hasGoalDraft)
            .accessibilityIdentifier("goals.focused-save")
    }
    #endif

    @ViewBuilder private var dailyGoalFields: some View {
        goalField(.vocabulary, draft: $vocabulary, title: store.t("Daily vocabulary", "每日单词"))
        goalField(.conjugation, draft: $conjugation, title: store.t("Daily conjugation", "每日动词变位"))
        Button(saveGoalsTitle, action: saveGoals).disabled(!hasGoalDraft)
        if let savedTiming, !hasGoalDraft {
            Label(confirmation(for: savedTiming), systemImage: "checkmark.circle")
                .font(.footnote).foregroundStyle(.secondary)
        } else if let goalValidationMessage {
            Text(goalValidationMessage).font(.footnote).foregroundStyle(.red)
        }
    }

    private func confirmation(for timing: StudyStore.GoalTiming) -> String {
        switch timing {
        case .today:
            store.t("Saved and applied to today’s plan", "已保存，今日计划已更新")
        case .nextStudyDay:
            store.t("Saved for the next study day", "已保存，下个学习日生效")
        case .todayWithExtraVocabulary:
            store.t("Goals saved. Today still includes the extra words you added.",
                    "目标已保存。今日计划仍保留你额外添加的单词。")
        }
    }

    private func goalField(_ goal: DailyGoal, draft: Binding<String?>, title: String) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            TextField("", text: Binding(
                get: { draft.wrappedValue ?? String(store.goal(goal)) },
                set: {
                    draft.wrappedValue = $0
                    savedTiming = nil
                    if goalInputErrors[goal] != nil { _ = validateGoalDraft($0, for: goal) }
                }
            ))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
            .monospacedDigit()
            .frame(maxWidth: goalFieldWidth)
            .accessibilityLabel(Text(verbatim: title))
            .focused($focusedGoal, equals: goal)
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif
            .onSubmit(saveGoals)
        }
    }

    private func saveGoals() {
        guard hasGoalDraft else { return }
        let wordGoal = vocabulary.flatMap { validateGoalDraft($0, for: .vocabulary) }
        let verbGoal = conjugation.flatMap { validateGoalDraft($0, for: .conjugation) }
        if !goalInputErrors.isEmpty {
            #if os(iOS)
            if let goalValidationMessage { AccessibilityNotification.Announcement(goalValidationMessage).post() }
            #endif
            return
        }
        do {
            let timing = try store.saveGoals(vocabulary: wordGoal, conjugation: verbGoal)
            clearGoalDrafts()
            savedTiming = timing
        } catch {
            store.error = error.localizedDescription
        }
    }

    private func validateGoalDraft(_ draft: String, for goal: DailyGoal) -> Int? {
        switch DailyGoal.parse(draft) {
        case .success(let value):
            goalInputErrors[goal] = nil
            return value
        case .failure(let error):
            goalInputErrors[goal] = error
            return nil
        }
    }

    private func clearGoalDrafts() {
        vocabulary = nil
        conjugation = nil
        goalInputErrors = [:]
        savedTiming = nil
        focusedGoal = nil
    }

    private struct VoiceSelectionControls: View {
        @EnvironmentObject private var store: StudyStore
        @Environment(FrenchPronunciation.self) private var speech

        var body: some View {
            Picker(store.t("Installed voice", "已安装语音"), selection: Binding(get: {
                store.localVoiceID
            }, set: { identifier in
                store.setVoicePreference(identifier)
            })) {
                Text(store.t("Automatic (France)", "自动（法国）")).tag("")
                if !store.localVoiceID.isEmpty && !speech.availableVoices.contains(where: { $0.id == store.localVoiceID }) {
                    Text(store.t("Selected voice unavailable", "所选语音不可用")).tag(store.localVoiceID)
                }
                ForEach(speech.availableVoices) { voice in
                    Text("\(voice.name) · \(voice.language) · \(qualityName(voice.quality))").tag(voice.id)
                }
            }
            if store.localVoiceID.isEmpty, let voice = speech.automaticVoice {
                Text(store.t("Automatic uses \(voice.name) · \(voice.language) · \(qualityName(voice.quality)).",
                             "自动模式使用 \(voice.name) · \(voice.language) · \(qualityName(voice.quality))。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            VoiceAvailabilityMessage()
            switch speech.voiceAvailability {
            case .invalidPreferredLocale:
                EmptyView()
            case .noFrenchVoices, .noAutomaticFranceVoice:
                downloadInstructions
            case .ready, .selectedVoiceUnavailable, .automaticVoicePolicyUnavailable:
                DisclosureGroup(store.t("Download a French voice", "下载法语语音")) {
                    downloadInstructions
                }
            }
            Button(store.t("Refresh installed voices", "刷新已安装语音")) { speech.refreshVoices() }
        }

        @ViewBuilder private var downloadInstructions: some View {
            #if os(macOS)
            Text(macVoiceDownloadPath)
            Text(store.t("You don't need to change your system voice or turn on Speak Selection.",
                         "无需更改系统声音，也无需开启朗读所选项。"))
            #else
            Text(store.t("Open Settings → Accessibility → Read & Speak (called Spoken Content on older versions) → Voices. Select French and download a voice.",
                         "打开设置 → 辅助功能 → 阅读与朗读（旧版称为朗读内容）→ 语音，选择法语并下载一个语音。"))
            #endif
            Text(store.t("For Automatic, look for a French (France) voice. You can choose any installed French voice manually, even if Automatic can't use it.",
                         "如需使用自动模式，请查找法语（法国）语音。任何已安装的法语语音都可手动选择，即使自动模式无法使用。"))
            Text(store.t("Wait for the download to finish, then return here and refresh the voice list.", "等待下载完成，然后返回此处刷新语音列表。"))
            if let url = URL(string: voiceGuideURL) {
                Link(store.t("Apple’s voice setup guide", "Apple 语音设置指南"), destination: url)
            }
        }

        private var voiceGuideURL: String {
            #if os(macOS)
            "https://support.apple.com/guide/mac-help/change-the-voice-your-mac-uses-to-speak-text-mchlp2290/mac"
            #else
            "https://support.apple.com/en-us/111798"
            #endif
        }

        #if os(macOS)
        private var macVoiceDownloadPath: String {
            if #available(macOS 26, *) {
                return store.t(
                    "Open System Settings and scroll to Accessibility in the sidebar. Open Read & Speak, then scroll to System voice. Click the info button next to it, choose French in the voice browser's sidebar, and select a voice to download.",
                    "打开系统设置，向下滚动边栏并选择“辅助功能”。打开“阅读与朗读”，向下滚动到“系统声音”。点击旁边的信息按钮，在声音列表的边栏中选择“法语”，然后选择要下载的声音。"
                )
            } else if #available(macOS 15, *) {
                return store.t(
                    "Open System Settings and scroll to Accessibility in the sidebar. Open Spoken Content and click the button next to System voice. Choose French in the voice browser's sidebar, then select a voice to download.",
                    "打开系统设置，向下滚动边栏并选择“辅助功能”。打开“朗读内容”，点击“系统声音”旁边的按钮。在声音列表的边栏中选择“法语”，然后选择要下载的声音。"
                )
            } else {
                return store.t(
                    "Open System Settings and scroll to Accessibility in the sidebar. Open Spoken Content, then choose Manage Voices from the System voice menu. Select French in the voice browser's sidebar and click Download next to a voice.",
                    "打开系统设置，向下滚动边栏并选择“辅助功能”。打开“朗读内容”，从“系统声音”菜单中选择“管理声音”。在声音列表的边栏中选择“法语”，然后点击声音旁边的下载按钮。"
                )
            }
        }
        #endif

        private func qualityName(_ quality: FrenchVoice.Quality) -> String {
            switch quality {
            case .standard: store.t("Standard", "标准")
            case .enhanced: store.t("Enhanced", "增强")
            case .premium: store.t("Premium", "优质")
            }
        }
    }

    private struct VoiceAvailabilityMessage: View {
        @EnvironmentObject private var store: StudyStore
        @Environment(FrenchPronunciation.self) private var speech

        var body: some View {
            if let message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }

        private var message: String? {
            switch speech.voiceAvailability {
            case .ready: nil
            case .noFrenchVoices:
                store.t("No French device voices are installed. Download a voice, then refresh the list.",
                        "尚未安装法语设备语音。请下载一个语音，然后刷新列表。")
            case .noAutomaticFranceVoice:
                store.t("Automatic has no eligible French (France) voice. Download a French (France) voice and refresh, or choose any installed French voice manually.",
                        "没有可供自动模式使用的法语（法国）语音。请下载法语（法国）语音后刷新列表，或手动选择任一已安装的法语语音。")
            case .automaticVoicePolicyUnavailable:
                store.t("Automatic voice setup is unavailable. Choose an installed French voice manually or update Atelier.",
                        "自动语音设置不可用。请手动选择已安装的法语语音，或更新 Atelier。")
            case .selectedVoiceUnavailable:
                speech.automaticVoice != nil
                    ? store.t("Your selected French voice is unavailable. Choose Automatic or another French voice, or reinstall the selected voice.",
                              "所选法语语音不可用。请选择自动或其他法语语音，或重新安装所选语音。")
                    : store.t("Your selected French voice is unavailable. Select an installed French voice or reinstall your choice.",
                              "所选法语语音不可用。请选择已安装的法语语音，或重新安装原语音。")
            case .invalidPreferredLocale:
                store.t("The app is not configured with a French speech locale.", "应用未配置法语朗读区域。")
            }
        }
    }

    struct VoiceRecoveryNotice: View {
        var showsAvailability = true
        var showsRetry = false
        @EnvironmentObject private var store: StudyStore
        @Environment(FrenchPronunciation.self) private var speech
        @State private var showingSettings = false

        var body: some View {
            Group {
                if showsAvailability {
                    VoiceAvailabilityMessage()
                }
                if showsRetry || (showsAvailability && needsSettings) {
                    Button(store.t("French Voice Settings", "法语语音设置")) { showingSettings = true }
                        .buttonStyle(.bordered)
                }
            }
            .sheet(isPresented: $showingSettings) { VoiceSettingsSheet() }
        }

        private var needsSettings: Bool {
            switch speech.voiceAvailability {
            case .noFrenchVoices, .noAutomaticFranceVoice, .automaticVoicePolicyUnavailable, .selectedVoiceUnavailable: true
            case .ready, .invalidPreferredLocale: false
            }
        }
    }

    private struct VoiceSettingsSheet: View {
        @EnvironmentObject private var store: StudyStore
        @Environment(\.dismiss) private var dismiss
        @Environment(FrenchPronunciation.self) private var speech

        var body: some View {
            NavigationStack {
                Form {
                    Section { VoiceSelectionControls() }
                }
                .formStyle(.grouped)
                .navigationTitle(store.t("French Voice Settings", "法语语音设置"))
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(store.t("Done", "完成")) { dismiss() }
                    }
                }
            }
            .task { speech.refreshVoices() }
            #if os(macOS)
            .frame(minWidth: 380, minHeight: 300)
            #endif
        }
    }
}
