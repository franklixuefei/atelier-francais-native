import SwiftUI
import AtelierSpeech
import AtelierCloud
import AVFAudio

// Native continuation of Atelier: system navigation, quiet study surfaces,
// one resume action, and bilingual explanations beside original French.
@main
struct AtelierApp: App {
    @StateObject private var store = StudyStore()
    @State private var pronunciation = FrenchPronunciation(preferredLocale: "fr-FR")
    @StateObject private var account = AccountController()
    var body: some SwiftUI.Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environment(pronunciation)
                .environmentObject(account)
                .preferredColorScheme(store.theme == "system" ? nil : store.theme == "dark" ? .dark : .light)
                .tint(Color.accentColor)
                .onChange(of: store.scope) { _, _ in
                    pronunciation.selectVoice(identifier: store.localVoiceID.isEmpty ? nil : store.localVoiceID)
                }
        }
        #if os(macOS)
        .defaultSize(width: 1060, height: 760)
        #endif
    }
}
enum Destination: String, CaseIterable, Identifiable {
    case today, lessons, vocabulary, texts, conjugation, grammar, companion, settings
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .today: return "sun.max"
        case .lessons: return "map"
        case .vocabulary: return "character.book.closed"
        case .texts: return "text.book.closed"
        case .conjugation: return "pencil.line"
        case .grammar: return "textformat.abc"
        case .companion: return "books.vertical"
        case .settings: return "gearshape"
        }
    }
    @MainActor func title(_ store: StudyStore) -> String {
        switch self {
        case .today: return store.t("Today", "今日学习")
        case .lessons: return store.t("Lessons", "课程")
        case .vocabulary: return store.t("Vocabulary", "单词")
        case .texts: return store.t("Texts", "文本")
        case .conjugation: return store.t("Conjugation", "动词变位")
        case .grammar: return store.t("Grammar", "语法")
        case .companion: return "你好法语"
        case .settings: return store.t("Settings", "设置")
        }
    }
}
struct RootView: View {
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    @EnvironmentObject private var account: AccountController
    @Environment(\.scenePhase) private var phase
    @State private var selected: Destination? = .today
    @State private var search = false
    @State private var studyDate = StudyPlanner.dateKey()
    var body: some View {
        Group {
            if store.curriculum == nil {
                ContentUnavailableView("Course could not be opened", systemImage: "exclamationmark.triangle",
                                       description: Text(store.error ?? "Restore course.json from the source project."))
            } else {
                #if os(macOS)
                splitNavigation
                #else
                if UIDevice.current.userInterfaceIdiom == .pad {
                    splitNavigation
                } else { TabView {
                    NavigationStack { screen(.today) }.tabItem { Label(store.t("Today", "今日"), systemImage: "sun.max") }
                    NavigationStack { screen(.vocabulary) }.tabItem { Label(store.t("Words", "单词"), systemImage: "character.book.closed") }
                    NavigationStack { screen(.texts) }.tabItem { Label(store.t("Texts", "文本"), systemImage: "book") }
                    NavigationStack { screen(.conjugation) }.tabItem { Label(store.t("Verbs", "动词"), systemImage: "pencil.line") }
                    NavigationStack { screen(.grammar) }.tabItem { Label(store.t("Grammar", "语法"), systemImage: "textformat.abc") }
                } }
                #endif
            }
        }
        .sheet(isPresented: $search) { NavigationStack { SearchView() }.frame(minWidth: 320, minHeight: 440) }
        .alert(store.t("Something needs attention", "需要处理"), isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("OK") { store.error = nil }
        } message: { Text(store.error ?? "") }
        .onChange(of: phase) { _, new in
            if new == .active {
                speech.refreshVoices()
                do { try store.ensureDay() } catch { store.error = error.localizedDescription }
                Task { await account.refresh() }
            } else { speech.stop() }
        }
        .task {
            let voice = store.localVoiceID
            speech.selectVoice(identifier: voice.isEmpty ? nil : voice)
            await account.attach(store)
        }
        .onChange(of: store.replica.entries) { _, _ in account.schedule() }
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
            let date = StudyPlanner.dateKey()
            if date != studyDate {
                studyDate = date
                do { try store.ensureDay() } catch { store.error = error.localizedDescription }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppleIdentityProvider.credentialRevokedNotification)) { _ in
            Task { await account.accountNotification() }
        }
        .onReceive(NotificationCenter.default.publisher(for: CloudKitRecordStore.accountChangedNotification)) { _ in
            Task { await account.accountNotification() }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in speech.stop() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in speech.stop() }
        #endif
    }
    private var splitNavigation: some View {
        NavigationSplitView {
            List(selection: $selected) {
                Section(store.t("Study", "学习")) {
                    ForEach([Destination.today, .vocabulary, .texts, .conjugation, .grammar]) { destination in
                        Label(destination.title(store), systemImage: destination.icon).tag(destination)
                    }
                }
                Section(store.t("Your library", "你的学习库")) {
                    ForEach([Destination.lessons, .companion, .settings]) { destination in
                        Label(destination.title(store), systemImage: destination.icon).tag(destination)
                    }
                }
            }
            .navigationTitle("Atelier français")
            .navigationSplitViewColumnWidth(min: 190, ideal: 220)
        } detail: {
            NavigationStack { screen(selected ?? .today) }
        }
    }
    @ViewBuilder func screen(_ destination: Destination) -> some View {
        Group {
            switch destination {
            case .today: TodayView()
            case .lessons: LessonsView()
            case .vocabulary: VocabularyView()
            case .texts: TextsView()
            case .conjugation: ConjugationView()
            case .grammar: GrammarView()
            case .companion: CompanionView()
            case .settings: SettingsView()
            }
        }
        .toolbar {
            ToolbarItem { SpeechSpeedPicker() }
            ToolbarItem {
                Button { search = true } label: { Label(store.t("Look up a word", "查词"), systemImage: "magnifyingglass") }
                    .keyboardShortcut("f", modifiers: .command)
            }
            ToolbarItem {
                Menu {
                    NavigationLink(store.t("Lessons", "课程")) { LessonsView() }
                    NavigationLink("你好法语") { CompanionView() }
                    NavigationLink(store.t("Settings", "设置")) { SettingsView() }
                } label: { Label(store.t("Library and settings", "课程与设置"), systemImage: "ellipsis.circle") }
            }
        }
    }
}
struct TodayView: View {
    @EnvironmentObject private var store: StudyStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        GeometryReader { geometry in
          ScrollView {
            VStack(alignment: .leading, spacing: 32) {
            if let plan = store.plan {
                VStack(alignment: .leading, spacing: 10) {
                    Text(plan.lesson.title).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("today.lesson")
                    Text((store.availablePaths.first { $0.id == plan.pathID }?.label.text(store.language) ?? "") + " · " + plan.lesson.level)
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text(plan.lesson.topic.text(store.language)).foregroundStyle(.secondary)
                }
                if geometry.size.width >= 760 && !typeSize.isAccessibilitySize {
                    HStack(alignment: .top, spacing: 40) {
                        resumeCue(plan).frame(maxWidth: .infinity, alignment: .leading)
                        activityPlan(plan).frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    resumeCue(plan)
                    activityPlan(plan)
                }
                if store.todayAlternatives.count > 1 {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(store.t("Plans created offline on other devices", "其他设备离线创建的计划")).font(.headline)
                        Text(store.t("Both plans and their answers are preserved. Choose the one to continue; answers never transfer to a different lesson.",
                                     "两个计划及其答案都已保留。选择继续的计划；答案不会套用到其他课程。")).font(.footnote)
                        ForEach(store.todayAlternatives) { other in
                            Button(other.lesson.title) { store.selectPlan(other) }
                        }
                    }
                }
                if !store.hasWork && store.dayPlans.allSatisfy({ $0.date == plan.date }) {
                    NavigationLink(store.t("Choose a starting path", "选择起始学习路径")) { LessonsView() }
                }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    ContentUnavailableView(store.t("This path is finished", "这条路径已学完"), systemImage: "checkmark.seal",
                                           description: Text(store.t("Choose another path for your next study day.", "选择下个学习日的路径。")))
                    NavigationLink(store.t("Browse learning paths", "浏览学习路径")) { LessonsView() }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 16) {
                Text(store.t("Study library", "学习库")).font(.headline)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 24) { libraryLinks }
                    VStack(alignment: .leading, spacing: 16) { libraryLinks }
                }
            }
            Text(store.t("Goals and path changes start next study day. Missed days advance one lesson, not one lesson per missed date.",
                         "目标和路径更改从下一个学习日生效。跳过多日也只前进一课。"))
                .font(.footnote).foregroundStyle(.secondary)
            Text(store.syncMessage).font(.footnote).foregroundStyle(.secondary)
            }
            .padding(geometry.size.width > 700 ? 36 : 24)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
          }
        }
        .navigationTitle(store.t("Today", "今日学习"))
    }
    private func resumeCue(_ plan: DayPlan) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            Divider().overlay(Color.primary)
            if let activity = store.resume {
                Text(store.t("Resume ", "继续") + activity.title(store.language)).font(.title.weight(.semibold))
                Text(nextDescription(activity, plan)).foregroundStyle(.secondary)
                if activity == .vocab || activity == .verbs {
                    ProgressView(value: Double(activity == .vocab ? plan.words.filter(store.isReviewed).count : plan.prompts.filter { store.verbAnswer($0) != nil }.count),
                                 total: Double(activity == .vocab ? plan.words.count : plan.prompts.count))
                        .tint(.primary)
                    Text(progress(activity, plan: plan)).font(.subheadline).foregroundStyle(.secondary)
                }
                NavigationLink { ActivityView(activity: activity) } label: {
                    HStack {
                        Text(resumeLabel(activity, plan)).font(.headline)
                        Spacer(minLength: 16)
                        Image(systemName: "arrow.right")
                    }.padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(colorScheme == .dark ? .white : .black)
                .foregroundStyle(colorScheme == .dark ? .black : .white)
                .accessibilityIdentifier("today.resume")
            } else {
                Label(store.t("Today is complete", "今日学习已完成"), systemImage: "checkmark.circle")
                    .font(.title2.weight(.semibold))
                Text(store.t("Come back tomorrow, or revisit a word whenever you like.", "明天再来，或随时回顾想复习的单词。")).foregroundStyle(.secondary)
                NavigationLink(store.t("Review mistakes", "复习错误")) { MistakesView() }
            }
        }
    }
    private func activityPlan(_ plan: DayPlan) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(store.t("Today's plan", "今日计划")).font(.title2.weight(.semibold))
                    Spacer()
                    Text("\(Activity.allCases.filter(store.completed).count) / 4 " + store.t("done", "已完成")).font(.subheadline).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading) {
                    Text(store.t("Today's plan", "今日计划")).font(.title2.weight(.semibold))
                    Text("\(Activity.allCases.filter(store.completed).count) / 4 " + store.t("done", "已完成")).foregroundStyle(.secondary)
                }
            }
            ForEach(Array(Activity.allCases.enumerated()), id: \.element.id) { index, activity in
                NavigationLink { ActivityView(activity: activity) } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Text(String(format: "%02d", index + 1)).font(.subheadline.monospacedDigit())
                            .foregroundStyle(store.resume == activity ? Color.primary : Color.secondary)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(activity.title(store.language)).fontWeight(store.resume == activity ? .semibold : .regular)
                            Text(store.completed(activity) ? store.t("Done", "已完成") :
                                store.resume == activity ? store.t("In progress", "进行中") : progress(activity, plan: plan))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: store.completed(activity) ? "checkmark" : "chevron.right")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }.frame(minHeight: 44).padding(.vertical, 4).contentShape(Rectangle())
                }.buttonStyle(.plain)
                Divider()
            }
        }
    }
    @ViewBuilder private var libraryLinks: some View {
        NavigationLink { VocabularyView() } label: { Label(store.t("Vocabulary", "单词"), systemImage: "character.book.closed") }
        NavigationLink { TextsView() } label: { Label(store.t("Texts", "文本"), systemImage: "text.book.closed") }
        NavigationLink { ConjugationView() } label: { Label(store.t("Conjugation", "动词变位"), systemImage: "pencil.line") }
        NavigationLink { GrammarView() } label: { Label(store.t("Grammar", "语法"), systemImage: "textformat.abc") }
    }
    private func resumeLabel(_ activity: Activity, _ plan: DayPlan) -> String {
        switch activity {
        case .vocab:
            let next = (plan.words.firstIndex(where: { !store.isReviewed($0) }) ?? 0) + 1
            return store.t("Resume word \(next)", "继续第 \(next) 个单词")
        case .verbs:
            let next = (plan.prompts.firstIndex(where: { store.verbAnswer($0) == nil }) ?? 0) + 1
            return store.t("Resume form \(next)", "继续第 \(next) 个变位")
        case .text: return store.t("Continue lesson text", "继续课程文本")
        case .reading: return store.t("Continue daily reading", "继续每日阅读")
        }
    }
    private func nextDescription(_ activity: Activity, _ plan: DayPlan) -> String {
        switch activity {
        case .vocab:
            let next = (plan.words.firstIndex(where: { !store.isReviewed($0) }) ?? 0) + 1
            return store.t("Pick up at word \(next) of \(plan.words.count).", "从第 \(next) 个单词继续，共 \(plan.words.count) 个。")
        case .verbs:
            let next = (plan.prompts.firstIndex(where: { store.verbAnswer($0) == nil }) ?? 0) + 1
            return store.t("Pick up at form \(next) of \(plan.prompts.count).", "从第 \(next) 个变位继续，共 \(plan.prompts.count) 个。")
        case .text: return plan.lesson.text.title
        case .reading: return store.reading?.title ?? ""
        }
    }
    func progress(_ activity: Activity, plan: DayPlan) -> String {
        switch activity {
        case .vocab: return "\(plan.words.filter(store.isReviewed).count)/\(plan.words.count) · \(plan.vocabGoal) " + store.t("requested", "目标")
        case .verbs: return "\(plan.prompts.filter { store.verbAnswer($0) != nil }.count)/\(plan.prompts.count)"
        default: return store.completed(activity) ? store.t("Read", "已读") : store.t("To read", "待读")
        }
    }
}
struct ActivityView: View {
    let activity: Activity
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        Group {
            switch activity {
            case .vocab: DailyWordView()
            case .text: ReaderView(daily: false)
            case .reading: ReaderView(daily: true)
            case .verbs: DailyVerbView()
            }
        }.onAppear { store.touch(activity) }
    }
}
struct SpeechButtons: View {
    let text: String
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { listenButtons; controlButtons }
                VStack(alignment: .leading) { HStack { listenButtons }; HStack { controlButtons } }
            }.buttonStyle(.bordered)
            switch speech.playbackState {
            case .idle: EmptyView()
            case .preparing: Text(store.t("Preparing device voice…", "正在准备设备语音…")).font(.caption)
            case .speaking: Text(store.t("Speaking with device voice", "正在使用设备语音")).font(.caption).foregroundStyle(.secondary)
            case .failed(let failure):
                Text(failure.localizedDescription).font(.footnote).foregroundStyle(.red)
                Button(store.t("Replay", "重播")) {
                    if prepareAudio() { speech.replay(speed: requestedSpeed) }
                }
            }
            if speech.availableVoices.isEmpty {
                Text(store.t("No installed French voice. Download a French voice in device Accessibility / Spoken Content settings, then refresh in Settings.",
                             "未安装法语语音。请在设备辅助功能的朗读设置中下载法语语音，再到应用设置中刷新。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
        .onDisappear { speech.stop() }
    }
    @ViewBuilder private var listenButtons: some View {
        Button { play(requestedSpeed) } label: { Label(store.t("Listen", "听发音"), systemImage: "speaker.wave.2") }
        Button { play(.slow) } label: { Label(store.t("Slow (0.75×)", "慢速 (0.75×)"), systemImage: "tortoise") }
    }
    @ViewBuilder private var controlButtons: some View {
        Button {
            if prepareAudio() { speech.replay(speed: requestedSpeed) }
        } label: { Label(store.t("Replay", "重播"), systemImage: "arrow.counterclockwise") }
        Button { speech.stop() } label: { Label(store.t("Stop", "停止"), systemImage: "stop") }
    }
    private func play(_ speed: PronunciationSpeed) {
        if prepareAudio() { speech.pronounce(text, speed: speed) }
    }
    private var requestedSpeed: PronunciationSpeed { PronunciationSpeed(rawValue: store.rate) ?? .normal }
    private func prepareAudio() -> Bool {
        #if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            store.error = store.t("Audio output could not start. ", "音频输出无法启动。") + error.localizedDescription
            return false
        }
        #endif
        return true
    }
}
struct SpeechSpeedPicker: View {
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        Picker(selection: Binding(get: { store.rate }, set: { store.set("pref/rate", $0) })) {
            ForEach(PronunciationSpeed.allCases, id: \.rawValue) { speed in
                Text("\(speed.rawValue.formatted())×").tag(speed.rawValue)
            }
        } label: {
            Label("\(store.rate.formatted())×", systemImage: "speedometer")
        }
        .pickerStyle(.menu)
        .accessibilityLabel(store.t("Requested playback speed", "请求的朗读速度"))
        .accessibilityValue("\(store.rate.formatted())×")
        .help(store.t("Requested speed; timing varies by voice.", "请求的速度；实际时长因声音而异。"))
    }
}
struct WordDetail: View {
    let word: Word
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        List {
            Section {
                Text(word.prompt).font(.largeTitle.weight(.semibold)).textSelection(.enabled)
                Text(word.meaning.text(store.language)).font(.title3)
                Text([word.pos, word.gender].compactMap { $0 }.joined(separator: " · ")).foregroundStyle(.secondary)
                SpeechButtons(text: word.prompt)
                Button { store.save(word) } label: {
                    Label(store.isSaved(word) ? store.t("Unsave", "取消收藏") : store.t("Save word", "收藏单词"),
                          systemImage: store.isSaved(word) ? "bookmark.fill" : "bookmark")
                }
            }
            Section(store.t("Example", "例句")) {
                Text(word.example.plain).font(.title3).textSelection(.enabled)
                Text(word.example.translation(store.language)).foregroundStyle(.secondary)
                SpeechButtons(text: word.example.plain)
            }
        }.navigationTitle(word.fr)
    }
}
struct DailyWordView: View {
    @EnvironmentObject private var store: StudyStore
    @State private var index: Int?
    var body: some View {
        if let plan = store.plan, !plan.words.isEmpty {
            let current = min(index ?? plan.words.firstIndex(where: { !store.isReviewed($0) }) ?? plan.words.count - 1, plan.words.count - 1)
            VStack(spacing: 0) {
                WordDetail(word: plan.words[current])
                HStack {
                    Button(store.t("Previous", "上一个")) { index = max(0, current - 1) }.disabled(current == 0)
                    Spacer()
                    Text("\(current + 1) / \(plan.words.count)").monospacedDigit()
                    Spacer()
                    Button(store.t("Reviewed · Next", "已复习 · 下一个")) {
                        store.review(plan.words[current])
                        index = min(current + 1, plan.words.count - 1)
                    }.buttonStyle(.borderedProminent)
                }.padding()
                if store.completed(.vocab) { Text(store.t("Vocabulary complete", "单词学习已完成")).padding(.bottom) }
            }
            .id(plan.id)
        } else { NoDayView() }
    }
}
struct NoDayView: View {
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        ContentUnavailableView(store.t("No lesson assigned", "暂无课程"), systemImage: "book",
                               description: Text(store.t("Choose a learning path in Lessons.", "请在课程中选择学习路径。")))
    }
}
