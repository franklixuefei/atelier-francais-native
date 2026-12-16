import SwiftUI
import AtelierSpeech

struct AppleNextLessonSection: View {
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController

    var body: some View {
        switch Result(catching: { try account.appleNextChoiceControl(for: store) }) {
        case .success(let control?):
            let conflict = control.choices.options.count > 1
            Section {
                ForEach(control.choices.options) { option in
                    let path = option.path.text(store.language)
                    if conflict {
                        Button {
                            account.resolveAppleNextLesson(option.id, from: control, for: store)
                        } label: {
                            lessonLabel(option.lesson, path: path)
                        }
                        .accessibilityLabel(Text(verbatim: store.t("Choose \(option.lesson), \(path)", "选择 \(path) 的 \(option.lesson)")))
                    } else {
                        lessonLabel(option.lesson, path: path)
                    }
                }
            } header: {
                Text(conflict ? store.t("Choose your next lesson", "选择下节课")
                     : store.t("Shared next lesson", "共享的下节课"))
            } footer: {
                if conflict {
                    Text(store.t("Different lessons were selected. If you don’t choose, your usual path continues. Today’s lesson stays the same.",
                                 "下节课有不同的选择。如果暂不选择，会继续按原路径学习。今天的课程不会改变。"))
                } else if !store.isBundledPath(store.pathID) {
                    Text(store.t("This device will continue on its local path.", "此设备会继续按本地路径学习。"))
                }
            }
        case .failure:
            Text(store.t("The next lesson choices couldn’t be verified.", "无法验证下节课的选项。"))
                .font(.footnote).foregroundStyle(.secondary)
        case .success(nil):
            EmptyView()
        }
    }

    private func lessonLabel(_ lesson: String, path: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: lesson)
            Text(verbatim: path).font(.footnote).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.leading)
    }
}

struct SettingsView: View {
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    @Environment(FrenchPronunciation.self) private var speech
    @Environment(SpeechPlaybackPreparation.self) private var speechPreparation
    @State private var exporting = false
    @State private var archivedBackup: Replica?
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var goalFieldWidth = 104.0
    @State private var vocabulary: String?
    @State private var conjugation: String?
    @State private var goalInputErrors: [DailyGoal: DailyGoal.InputError] = [:]
    @State private var savedTiming: StudyStore.GoalTiming?
    @State private var syncSetupID: UUID?
    #if os(macOS)
    @State private var settingsReviewOwner = UUID()
    #endif
    @FocusState private var focusedGoal: DailyGoal?

    var body: some View {
        #if os(macOS)
        let reviewOwner: UUID? = settingsReviewOwner
        #else
        let reviewOwner: UUID? = nil
        #endif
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
                Picker(store.usesAppleCourseRecord ? store.t("Usual study path", "常用学习路径")
                       : store.t("Next study day's path", "下个学习日的路径"),
                       selection: Binding(get: { store.pathID }, set: store.selectPath)) {
                    ForEach(store.availablePaths) { path in Text(store.pathLabel(path)).tag(path.id) }
                }
                Text(store.usesAppleCourseRecord
                     ? store.t("This sets your usual path. It does not choose between shared next lessons. Imported paths stay on this device.",
                               "此设置用于选择常用路径，不会替你选择共享的下节课。导入的路径仅保存在本机。")
                     : store.t("Path changes take effect on your next study day.", "路径更改从下个学习日生效。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            AppleNextLessonSection()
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

                Text(store.t("Change speed before Device Voice is queued or after it stops. This also applies to the preview.",
                             "可在设备语音加入播放队列前或停止后更改速度，试听也一样。"))
                    .font(.footnote).foregroundStyle(.secondary)
                VoiceSelectionControls()
                VStack(alignment: .leading, spacing: 8) {
                    Text(store.t("Device voice preview", "设备语音试听")).font(.headline)
                    SpeechButtons(text: StudyStore.deviceVoicePreview, showsVoiceRecovery: false)
                }
                #if os(macOS)
                .padding(.vertical, 6)
                #endif
                Text(speech.recordingCredits == nil
                     ? store.t("All pronunciation uses an installed French voice. Once installed, it works offline without a microphone. Your voice choice stays on this device.",
                               "所有发音均由已安装的法语语音朗读。安装后可离线使用，无需麦克风。语音选择仅保存在本机。")
                     : store.t("Available recordings play offline and can change speed while playing. Other prompts use an installed French voice. Your voice choice stays on this device.",
                               "有录音的内容可离线播放，并可在播放中变速。其他内容由已安装的法语语音朗读。语音选择仅保存在本机。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #if os(macOS)
            .controlSize(.large)
            #endif
            if let credits = speech.recordingCredits {
                Section(store.t("Recording credits", "录音鸣谢")) {
                    Text(verbatim: store.t(credits.english, credits.simplifiedChinese))
                        .font(.footnote)
                        .textSelection(.enabled)
                }
            }
            AccountSettingsView(reviewOwner: reviewOwner) { syncSetupID = $0 }
            Section(store.t("Your data", "你的数据")) {
                Button(account.configured
                       ? store.t("Export this profile's study backup", "导出此档案的学习备份")
                       : store.t("Export study backup", "导出学习备份")) {
                    archivedBackup = nil
                    exporting = true
                }
                if store.hasLocalResetArchive {
                    Button(store.t("Export latest archived local study", "导出最近存档的本地学习记录")) {
                        do {
                            guard let archived = try store.latestLocalResetArchive() else { throw ContentError.invalid }
                            archivedBackup = archived
                            exporting = true
                        } catch { store.error = error.localizedDescription }
                    }
                }
                StudyResetSettingsView(reviewOwner: reviewOwner)
            }
            Section(store.t("Native-port limits", "原生版本限制")) {
                Text(store.t("New text-only JSON packs are supported. ZIP/audio imports, course revision replacement, browser-state migration and erase-all-data are not implemented. Companion JSON uses the native schema, not the web export schema.",
                             "支持新纯文本 JSON 课程包。尚未实现 ZIP/音频导入、课程修订替换、浏览器数据迁移及全部数据删除。伴学 JSON 使用原生格式，并非网页导出格式。"))
                    .font(.footnote)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(store.t("Settings", "设置"))
        .sheet(item: Binding(get: {
            account.syncSetupPresentation.flatMap { $0.id == syncSetupID ? $0 : nil }
        }, set: { _ in
            // Only the rendered step's Cancel or disappearance may cancel the operation.
        })) { setup in
            SyncSetupSheet(id: setup.id)
                .dynamicTypeSize(typeSize)
        }
        #if os(iOS)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if focusedGoal != nil { focusedGoalSaveBar }
        }
        #endif
        .onChange(of: store.scope) { _, _ in clearGoalDrafts() }
        .onDisappear {
            speechPreparation.stop(speech)
            #if os(macOS)
            if let reviewOwner {
                account.settingsReviewDidClose(reviewOwner)
                if settingsReviewOwner == reviewOwner { settingsReviewOwner = UUID() }
            }
            #endif
        }
        .fileExporter(isPresented: $exporting, document: backup, contentType: .json,
                      defaultFilename: archivedBackup == nil ? "atelier-study-backup" : "atelier-archived-local-study") { result in
            if case .failure(let error) = result { store.error = error.localizedDescription }
        }
    }

    private struct SyncSetupSheet: View {
        @EnvironmentObject private var store: StudyStore
        @EnvironmentObject private var account: AccountController
        @Environment(\.dynamicTypeSize) private var typeSize
        @AccessibilityFocusState private var headingFocused: Bool
        let id: UUID

        var body: some View {
            if let setup = account.syncSetupPresentation, setup.id == id {
                let copy = wording(for: setup.step)
                VStack(spacing: 0) {
                    ViewThatFits(in: .vertical) {
                        explanation(setup, title: copy.title, detail: copy.detail)
                        ScrollView {
                            explanation(setup, title: copy.title, detail: copy.detail)
                        }
                    }
                    Divider()
                    ViewThatFits(in: .horizontal) {
                        HStack { Spacer(); actions(setup, primary: copy.primary) }
                        VStack(alignment: .trailing) { actions(setup, primary: copy.primary) }
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .id(setup.stepID)
                    .padding(20)
                    .layoutPriority(1)
                }
                #if os(macOS)
                .frame(minWidth: 360, idealWidth: 420, maxWidth: 480, minHeight: 240, idealHeight: 270)
                #else
                .frame(maxWidth: 508)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
                #endif
                .interactiveDismissDisabled()
                .onChange(of: setup.stepID, initial: true) { _, _ in headingFocused = true }
                .onDisappear { account.cancelSyncSetup(setup) }
                .accessibilityIdentifier("sync.opt-in.sheet")
            }
        }

        private func explanation(_ setup: AccountController.SyncSetupPresentation, title: String, detail: String) -> some View {
            VStack(alignment: .leading, spacing: 12) {
                Text(title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($headingFocused)
                    .id(setup.stepID)
                if case .checking = setup.step {
                    ProgressView()
                        .accessibilityHidden(true)
                }
                Text(detail)
                Text(store.t("Sync is off. Guest study stays on this device.",
                             "同步仍未开启。访客学习记录保留在此设备。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }

        @ViewBuilder private func actions(_ setup: AccountController.SyncSetupPresentation, primary: String?) -> some View {
            Button(store.t("Cancel", "取消"), role: .cancel) { account.cancelSyncSetup(setup) }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("sync.opt-in.sheet.cancel")
            if let primary, case .confirmation(let control) = setup.step {
                Button(primary) { account.confirmLearnerAction(control) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("sync.opt-in.sheet.confirm")
            }
        }

        private func wording(for step: AccountController.SyncSetupPresentation.Step) -> (title: String, detail: String, primary: String?) {
            switch step {
            case .checking(_, .prepare):
                (store.t("Preparing an empty record…", "正在准备空白记录…"),
                 store.t("No study data is sent.", "不会上传任何学习数据。"), nil)
            case .checking(_, .activate):
                (store.t("Starting iCloud sync…", "正在开启 iCloud 同步…"),
                 store.t("Waiting for iCloud to confirm the new study profile.", "正在等待 iCloud 确认新的学习档案。"), nil)
            case .checking(_, .join):
                (store.t("Joining the iCloud study profile…", "正在加入 iCloud 学习档案…"),
                 store.t("Checking the profile again before joining.", "加入前会再次检查此档案。"), nil)
            case .checking:
                (store.t("Checking iCloud…", "正在检查 iCloud…"),
                 store.t("Looking for an iCloud study record.", "正在查找 iCloud 学习记录。"), nil)
            case .confirmation(let control):
                switch control.action {
                case .prepare:
                    (store.t("Prepare an empty iCloud record?", "准备空白 iCloud 记录？"),
                     store.t("No record was found. Preparing writes only the record format and a random version to iCloud, not study data. You’ll confirm separately to start sync.",
                             "未找到记录。准备空白记录只向 iCloud 写入记录格式和随机版本，不会上传学习数据。开启同步需要另行确认。"),
                     store.t("Prepare Record", "准备记录"))
                case .activate:
                    (store.t("Start sync with an empty record?", "从空白记录开始同步？"),
                     store.t("Start Sync opens a separate iCloud study profile. Cancel leaves the prepared empty record in iCloud.",
                             "开始同步会打开独立的 iCloud 学习档案。取消不会删除 iCloud 中已准备好的空白记录。"),
                     store.t("Start Sync", "开始同步"))
                case .join:
                    (store.t("Join this iCloud study profile?", "加入此 iCloud 学习档案？"),
                     store.t("Use the existing profile on this device. Earlier changes won’t upload automatically.",
                             "在此设备上使用现有档案。之前的更改不会自动上传。"),
                     store.t("Join", "加入"))
                case .remove, .recover, .dismissUnconfirmed:
                    (store.t("Sync setup changed", "同步设置已更改"),
                     store.t("Close this window and review the current action in Settings.", "关闭此窗口，在设置中查看当前操作。"), nil)
                }
            }
        }
    }

    var backup: JSONDocument<Replica> { JSONDocument(value: archivedBackup ?? store.replica) }
    func binding<T: Codable>(_ key: String, _ value: T) -> Binding<T> {
        Binding(get: { store.read(key, fallback: value) }, set: { store.set(key, $0) })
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
