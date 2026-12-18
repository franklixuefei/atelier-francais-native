import SwiftUI
import AtelierSpeech
#if os(iOS)
import UIKit
#endif

struct VocabularyView: View {
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        List {
            Text(store.t("Review words at your own pace. Only today's word cards count toward the daily plan.",
                         "按自己的节奏复习单词。只有今日单词卡计入每日计划。"))
                .foregroundStyle(.secondary)
            if let plan = store.plan, !plan.words.isEmpty {
                Section(store.t("Today's assignment", "今日任务")) {
                    studyLink { ActivityView(activity: .vocab) } label: {
                        StudyLinkLabel(
                            title: store.completed(.vocab) ? store.t("Revisit today's word cards", "回顾今日单词卡") :
                                store.t("Continue today's word cards", "继续今日单词卡"),
                            detail: Activity.vocab.progressLabel(in: plan, store: store)
                        )
                    }
                }
            }
            let earlierDrills = previousDrills
            if store.plan?.words.isEmpty == false || !earlierDrills.isEmpty {
                Section(store.t("Optional practice", "选做练习")) {
                    if store.plan?.words.isEmpty == false {
                        studyLink(store.t("Dictation", "听写")) { DrillView(mode: "dictation") }
                        studyLink(store.t("Text recall", "文字回忆")) { DrillView(mode: "recall") }
                        studyLink(store.t("Word sprint · untimed", "单词冲刺 · 不限时")) { DrillView(mode: "sprint") }
                    }
                    ForEach(earlierDrills, id: \.self) { key in
                        studyLink(store.t("Resume previous drill", "继续上次练习")) {
                            DrillView(mode: store.read(key + "/mode", fallback: "recall"), sessionKey: key)
                        }
                    }
                }
            }
            Section(store.t("Browse and review", "浏览与复习")) {
                if store.plan?.words.isEmpty == false {
                    studyLink(store.t("Browse today's assigned words", "浏览今日指定单词")) { WordListView(saved: false) }
                }
                studyLink(store.t("Saved words", "收藏单词")) { WordListView(saved: true) }
                studyLink(store.t("Review mistakes", "复习错误")) { MistakesView() }
                studyLink(store.t("Look up a word", "查词"), offersSearch: false) { SearchView() }
            }
        }
        .studyLandingListMeasure()
        #if os(macOS)
        .environment(\.defaultMinListRowHeight, 36)
        #endif
        .navigationTitle(Destination.vocabulary.title(store))
    }
    private var previousDrills: [String] {
        let prefix = "\(store.prefix)/drill/"
        return store.replica.entries.keys.filter { $0.hasPrefix(prefix) && $0.hasSuffix("/deck") }
            .map { String($0.dropLast(5)) }
            .filter { key in
                let deck: [Word] = store.read(key + "/deck", fallback: [])
                let index: Int = store.read(key + "/index", fallback: 0)
                return !key.contains(store.plan?.id ?? "none") && index < deck.count
            }.sorted().suffix(1).map { $0 }
    }
}

private struct WordListView: View {
    let saved: Bool
    @EnvironmentObject private var store: StudyStore

    var body: some View {
        let words = saved ? store.savedWords : store.plan?.words ?? []
        List {
            if saved && words.isEmpty {
                Text(store.t("Save a word from any card or passage.", "从单词卡或文章中收藏单词。"))
                    .foregroundStyle(.secondary)
            } else {
                Text(store.t("Opening a word here doesn't mark it reviewed in Today.", "在这里打开单词不会将其计入今日复习进度。"))
                    .foregroundStyle(.secondary)
                ForEach(words) { word in
                    studyLink { WordDetail(word: word) } label: {
                        StudyLinkLabel(title: word.prompt, detail: word.meaning.text(store.language))
                    }
                }
            }
        }
        .studyLibraryMeasure()
        .navigationTitle(saved ? store.t("Saved words", "收藏单词") : store.t("Today's assigned words", "今日指定单词"))
    }
}

struct StudyLinkLabel: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .padding(.vertical, 4)
    }
}

extension View {
    func studyLibraryMeasure() -> some View {
        modifier(StudyLibraryMeasure())
    }

    @ViewBuilder
    func studyLandingListMeasure() -> some View {
        #if os(iOS)
        if #available(iOS 27.1, *), ProcessInfo.processInfo.isiOSAppOnMac {
            // Let List lay out its grouped rows in the adaptive tab's detail pane.
            self
        } else {
            studyLibraryMeasure()
        }
        #else
        studyLibraryMeasure()
        #endif
    }
}
struct StudyLibraryMeasure: ViewModifier {
    static let maximumWidth: CGFloat = 760

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            content.contentMargins(.horizontal, max(16, (geometry.size.width - Self.maximumWidth) / 2), for: .scrollContent)
        }
    }
}

#if os(macOS)
@MainActor func macStudyActionRow<Actions: View>(@ViewBuilder _ actions: () -> Actions) -> some View {
    ViewThatFits(in: .horizontal) {
        HStack(spacing: 12, content: actions).fixedSize(horizontal: true, vertical: false)
        VStack(alignment: .leading, spacing: 8, content: actions)
    }
}
#endif

struct DrillView: View {
    var mode: String
    var sessionKey: String? = nil
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    @State private var given = ""
    @State private var restart = false
    @State private var dictationScope = UUID()
    private var key: String { sessionKey ?? "\(store.prefix)/drill/\(store.plan?.id ?? "none")/\(mode)" }
    private var deck: [Word] { store.read(key + "/deck", fallback: store.plan?.words ?? []) }
    private var index: Int { store.read(key + "/index", fallback: 0) }
    private var answerKey: String { key + "/answer/\(index)" }
    private var checked: DrillAnswer? { store.read(answerKey, fallback: Optional<DrillAnswer>.none) }
    var body: some View {
        let assignment = sessionKey == nil ? store.assignment : nil
        let generation = store.generation
        let drillKey = key
        let cardIndex = index
        let draftKey = drillKey + "/draft/\(cardIndex)"
        let dictationTarget = PronunciationTarget(scope: dictationScope, excerpt: cardIndex)
        List {
            if cardIndex < deck.count {
                let word = deck[cardIndex]
                Section {
                    Text("\(index + 1) / \(deck.count)").foregroundStyle(.secondary)
                    if mode == "dictation" {
                        let canPlay = speech.canPronounce(word.prompt)
                        if canPlay {
                            SpeechButtons(text: word.prompt, concealsSource: checked == nil, showsVoiceRecovery: false,
                                          target: dictationTarget)
                        } else {
                            Text(store.t("Device Voice is unavailable. Use the meaning to recall the word.",
                                         "设备语音不可用。请根据释义回忆单词。"))
                                .font(.footnote).foregroundStyle(.secondary)
                            Text(word.meaning.text(store.language)).font(.title2)
                        }
                        SettingsView.VoiceRecoveryNotice(showsAvailability: !canPlay)
                    }
                    else { Text(word.meaning.text(store.language)).font(.title2) }
                    TextField(store.t("French, including the article", "法语，包含冠词"), text: $given)
                        .autocorrectionDisabled()
                        .onChange(of: given) { _, value in
                            guard generation == store.generation, assignment.map(store.isCurrent) != false else { return }
                            let persisted: String? = store.read(draftKey, fallback: nil)
                            if (persisted ?? "") != value { store.set(draftKey, value) }
                        }
                        .onSubmit {
                            guard generation == store.generation else { return }
                            store.checkDrillAnswer(word, given: given, sessionKey: drillKey, index: cardIndex, in: assignment)
                        }
                        .disabled(checked != nil)
                    if let checked {
                        Text(French.feedback(expected: checked.expected, given: checked.given, language: store.language))
                        if mode == "dictation" {
                            SpokenText(text: checked.expected, target: dictationTarget).font(.title3)
                        } else {
                            Text(checked.expected).font(.title3)
                        }
                        Text(word.example.plain)
                        Button(store.t("Next", "下一个")) {
                            guard store.advanceCheckedDrill(sessionKey: drillKey, index: cardIndex,
                                                           generation: generation, in: assignment) else { return }
                            given = store.read(drillKey + "/draft/\(cardIndex + 1)", fallback: "")
                        }.buttonStyle(.borderedProminent)
                    } else {
                        Button(store.t("Check", "检查")) {
                            guard generation == store.generation else { return }
                            store.checkDrillAnswer(word, given: given, sessionKey: drillKey, index: cardIndex, in: assignment)
                        }.buttonStyle(.borderedProminent)
                            .disabled(given.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Text(store.t("Answers and drafts save as you go. This drill does not complete today's word cards.",
                                 "答案和草稿即时保存。此练习不会自动完成今日单词卡。")).font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Section {
                    Label(store.t("Drill complete", "练习已完成"), systemImage: "checkmark.circle")
                    Button(store.t("Retry missed words", "重试错误单词")) {
                        guard generation == store.generation, assignment.map(store.isCurrent) != false else { return }
                        retryMissed(key: drillKey)
                    }
                }
            }
            Section { Button(store.t("Start over", "重新开始"), role: .destructive) { restart = true } }
        }
        .navigationTitle(mode == "dictation" ? store.t("Dictation", "听写") : mode == "sprint" ? store.t("Word sprint", "单词冲刺") : store.t("Text recall", "文字回忆"))
        .pronunciationToolbar()
        .onChange(of: drillKey) { _, _ in dictationScope = UUID() }
        .task(id: drillKey) {
            guard generation == store.generation, assignment.map(store.isCurrent) != false else { return }
            if store.replica.entries[drillKey + "/deck"] == nil {
                store.set(drillKey + "/deck", deck)
                store.set(drillKey + "/mode", mode)
            }
            given = store.read(draftKey, fallback: "")
        }
        .confirmationDialog(store.t("Restart this drill? Recorded mistakes are kept.", "重新开始此练习？已记录的错误会保留。"), isPresented: $restart) {
            Button(store.t("Start over", "重新开始"), role: .destructive) {
                guard generation == store.generation, assignment.map(store.isCurrent) != false else { return }
                reset(deck, key: drillKey)
            }
        }
    }
    private var deviceID: String { store.device }
    func reset(_ words: [Word], key: String) {
        do {
            try store.commit { replica in
                for field in replica.entries.keys.filter({ $0.hasPrefix(key + "/answer/") || $0.hasPrefix(key + "/draft/") }) {
                    replica.delete(field, device: deviceID)
                }
                try replica.set(key + "/deck", words, device: deviceID)
                try replica.set(key + "/index", 0, device: deviceID)
            }
            dictationScope = UUID()
            given = ""
        } catch { store.error = error.localizedDescription }
    }
    func retryMissed(key: String) {
        let missed = deck.enumerated().filter {
            let answer: DrillAnswer? = store.read(key + "/answer/\($0.offset)", fallback: Optional<DrillAnswer>.none)
            return answer?.correct == false
        }.map(\.element)
        if missed.isEmpty { store.error = store.t("No missed words to retry.", "没有需要重试的错误单词。") }
        else { reset(missed, key: key) }
    }
}
struct MistakesView: View {
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        List {
            if mistakes.isEmpty { Text(store.t("No recorded mistakes yet.", "暂无错误记录。")) }
            ForEach(mistakes, id: \.word.id) { item in
                studyLink { WordDetail(word: item.word) } label: {
                    VStack(alignment: .leading) {
                        Text(item.word.prompt)
                        Text("\(item.count) " + store.t("misses", "次错误")).foregroundStyle(.secondary)
                        Text(store.t("Last answer: ", "最近答案：") + item.answer)
                    }
                }
            }
        }
        .studyLibraryMeasure()
        .navigationTitle(store.t("Mistake review", "错误复习"))
    }
    var mistakes: [(word: Word, count: Int, answer: String)] {
        let answers: [DrillAnswer] = store.replica.entries.keys.filter { $0.hasPrefix("\(store.prefix)/mistake/") }
            .compactMap { store.read($0, fallback: Optional<DrillAnswer>.none) }
        let groups = Dictionary(grouping: answers.filter { $0.word != nil }, by: { $0.word!.id })
        return groups.values.compactMap { group in
            guard let last = group.last, let word = last.word else { return nil }
            return (word, group.count, last.given)
        }.sorted { $0.count > $1.count }
    }
}
struct SearchView: View {
    @EnvironmentObject private var store: StudyStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    #if os(iOS)
    @FocusState private var queryFocused: Bool
    @State private var selectedResult: Word?
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            if ProcessInfo.processInfo.isiOSAppOnMac {
                toolbarSearch
            } else {
                mobileSearch
            }
            #else
            toolbarSearch
            #endif
        }
        .navigationTitle(store.t("Look up", "查词"))
    }

    private var prompt: String { store.t("Word or meaning", "单词或释义") }
    private var help: String {
        store.t("Search French, English or 中文. Accents are optional for lookup.", "搜索法语、英语或中文。查词时可省略重音。")
    }

    private var toolbarSearch: some View {
        List {
            if query.isEmpty { Text(help) }
            else {
                matches { word in
                    studyLink(offersSearch: false) { WordDetail(word: word).onAppear { store.set("lookup/\(word.id)", word) } } label: {
                        resultLabel(word)
                    }
                }
            }
        }
        .studyLibraryMeasure()
        .searchable(text: $query, prompt: prompt)
        .toolbar { ToolbarItem { Button(store.t("Close", "关闭")) { dismiss() } } }
    }

    #if os(iOS)
    private var mobileSearch: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField(prompt, text: $query)
                        .textFieldStyle(.plain)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($queryFocused)
                        .onSubmit { queryFocused = false }
                        .accessibilityIdentifier("study.lookup.query")
                    if !query.isEmpty {
                        Button {
                            query = ""
                            queryFocused = true
                        } label: {
                            Label(store.t("Clear search", "清除搜索"), systemImage: "xmark.circle.fill")
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .frame(minHeight: 44)
            } footer: {
                if query.isEmpty {
                    Text(help).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !query.isEmpty {
                Section { matches(row: mobileResult) }
            }
        }
        .listStyle(.insetGrouped)
        .studyLibraryMeasure()
        .navigationDestination(item: $selectedResult) { word in
            WordDetail(word: word).pushedStudyToolbar(offersSearch: false)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(store.t("Close", "关闭")) { dismiss() }
            }
        }
    }

    private func mobileResult(_ word: Word) -> some View {
        Button {
            guard selectedResult == nil else { return }
            queryFocused = false
            // Record the choice before presenting its detail, not while SwiftUI lays it out.
            store.set("lookup/\(word.id)", word)
            selectedResult = word
        } label: {
            HStack {
                resultLabel(word)
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
    #endif

    private func resultLabel(_ word: Word) -> some View {
        StudyLinkLabel(title: word.prompt, detail: word.meaning.text(store.language))
    }

    @ViewBuilder private func matches<Row: View>(@ViewBuilder row: @escaping (Word) -> Row) -> some View {
        let words = results
        ForEach(words, content: row)
        if words.isEmpty {
            Text(store.t("No local match.", "本地未找到。"))
            if let url = URL(string: "https://www.frdic.com/dicts/fr/" + query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!) {
                Link(store.t("法语助手 · external dictionary", "法语助手 · 外部词典"), destination: url)
            }
        }
    }

    var results: [Word] {
        let needle = French.fold(query)
        var seen = Set<String>()
        return store.availableLessons.flatMap(\.words).filter {
            seen.insert($0.id).inserted && French.fold($0.prompt + " " + $0.meaning.en + " " + $0.meaning.zh).contains(needle)
        }.prefix(80).map { $0 }
    }
}
struct TextsView: View {
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        List {
            Text(store.t("Mark today's readings as read to update the daily plan. Other texts are previews.",
                         "将今日阅读标记为已读即可更新每日计划。其他文本仅供预览。"))
                .foregroundStyle(.secondary)
            if let plan = store.plan {
                Section(store.t("Today's readings", "今日阅读任务")) {
                    studyLink { ActivityView(activity: .text) } label: {
                        readingLink(.text, title: plan.lesson.text.title, plan: plan)
                    }
                    studyLink { ActivityView(activity: .reading) } label: {
                        readingLink(.reading, title: store.reading?.title ?? plan.reading.title, plan: plan)
                    }
                }
                #if os(macOS)
                .listSectionSeparator(.visible, edges: .bottom)
                #endif
            }
            Section(store.t("Browse lesson previews", "浏览课程文本预览")) {
                ForEach(store.availableLessons) { lesson in studyLink(lesson.title) { ReaderView(daily: false, preview: lesson) } }
            }
            Section {
                Link(store.t("Advanced reading · RFI · external", "进阶阅读 · RFI · 外部网站"), destination: URL(string: "https://francaisfacile.rfi.fr/")!)
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        .environment(\.defaultMinListRowHeight, 36)
        .frame(maxWidth: StudyLibraryMeasure.maximumWidth)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        #else
        .studyLandingListMeasure()
        #endif
        .navigationTitle(Destination.texts.title(store))
    }
    private func readingLink(_ activity: Activity, title: String, plan: DayPlan) -> some View {
        StudyLinkLabel(title: activity.planTitle(store),
                       detail: "\(title) · \(activity.progressLabel(in: plan, store: store))")
    }
}
struct ReaderView: View {
    var daily: Bool
    var preview: Lesson? = nil
    #if !os(macOS)
    @Environment(\.colorScheme) private var colorScheme
    #endif
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    @Environment(SpeechPlaybackPreparation.self) private var speechPreparation
    @State private var translation = false
    @State private var selectedWord: Word?
    @State private var position: Int?
    @State private var restored = false
    @State private var playbackScope = UUID()
    private var lesson: Lesson? { preview ?? store.plan?.lesson }
    private var activity: Activity { daily ? .reading : .text }
    private var positionKey: String { "\(store.prefix)/reader/\(preview?.id ?? store.plan?.id ?? "none")/\(activity.rawValue)" }
    private var usesIPadReaderLayout: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad && !ProcessInfo.processInfo.isiOSAppOnMac
        #else
        false
        #endif
    }
    private var needsVoiceRetry: Bool {
        if case .ready = speech.voiceAvailability, case .failed(.voiceUnavailable) = speech.playbackState { return true }
        return false
    }
    var body: some View {
        if let lesson {
            let assignment = preview == nil ? store.assignment : nil
            let generation = store.generation
            let positionKey = self.positionKey
            let dailyReading = daily ? store.reading : nil
            let dailyTranslations = dailyReading.flatMap { reading in
                store.curriculum.flatMap { ReadingEngine.translations(for: reading, curriculum: $0) }
            }
            let paragraphs = lesson.text.paragraphs
            let french = daily ? (dailyReading?.sentences.map { [$0] } ?? []) : paragraphs.map { $0.map(\.fr) }
            let passage = ReadingPassage(paragraphs: french, separator: daily ? " " : "\n\n")
            let words = daily ? (store.curriculum?.words ?? []) + (store.bundledCourses?.lessons.flatMap(\.words) ?? []) : lesson.words
            let linkedExcerpts = passage.excerpts.map { linkedText($0, words: words) }
            ScrollView {
                let column = LazyVStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(daily ? dailyReading?.title ?? "" : lesson.text.title).font(.largeTitle.weight(.semibold))
                        if preview != nil {
                            Text(store.t("Preview · doesn't count toward Today", "预览 · 不计入今日进度"))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Text(daily ? store.t("Scene templates · AI-assisted · composed on this device", "场景模板 · AI 辅助 · 在此设备生成") :
                            lesson.packId == "companion" ? store.t("Your own textbook reference and notes", "你自己的教材参考和笔记") :
                            source(lesson))
                            .font(.footnote).foregroundStyle(.secondary)
                        if daily {
                            Text("\(dailyReading?.level ?? "") · " + store.t("B1 uses A2 scenes.", "B1 使用 A2 场景。")).font(.footnote)
                            if (dailyReading?.learnerCount ?? 0) < 2 { Text(store.t("Starter scene: few studied words fit this passage yet.", "入门场景：目前适合此文章的已学词汇较少。")).font(.footnote) }
                        }
                        SpeechButtons(text: passage.plain, showsVoiceRecovery: false, style: .passage,
                                      target: PronunciationTarget(scope: playbackScope))
                            #if os(macOS)
                            .tint(.primary)
                            #endif
                        SettingsView.VoiceRecoveryNotice(showsRetry: needsVoiceRetry)
                        if !daily || dailyTranslations != nil {
                            translationToggle
                        } else if dailyReading != nil {
                            Text(store.t("Translations aren’t available for this reading.", "这篇阅读没有可用的翻译。"))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Text(store.t("Tap an underlined word to see its meaning without leaving the passage.", "点击带下划线的词语，即可不离开文章查看释义。"))
                            .font(.footnote)
                    }.id(-1)
                    ForEach(passage.excerpts.indices, id: \.self) { index in
                        let translated = translation ? (daily ? dailyTranslations?[index].text(store.language) :
                            paragraphs[index].map { $0.translation(store.language) }.joined(separator: " ")) : nil
                        ReadingExcerptView(passage: passage, index: index, scope: playbackScope,
                            linkedText: linkedExcerpts[index], translation: translated,
                            listenTitle: daily ? store.t("Listen to sentence \(index + 1)", "听第 \(index + 1) 句") :
                                store.t("Listen to paragraph \(index + 1)", "听第 \(index + 1) 段"))
                            .id(index)
                    }
                    if let checks = lesson.selfCheck, !daily {
                        ForEach(checks) { check in SelfCheckView(check: check, namespace: positionKey, assignment: assignment) }
                    }
                    if let assignment {
                        completionRow(assignment)
                    }
                }
                .scrollTargetLayout()
                readerColumn(column)
            }
            .scrollPosition(id: $position, anchor: .top)
            .onChange(of: position) { _, new in
                if restored, let new, generation == store.generation, assignment.map(store.isCurrent) != false {
                    store.set(positionKey, new)
                }
            }
            .onChange(of: passage) { _, _ in resetReaderPlayback() }
            .onChange(of: positionKey) { _, _ in resetReaderPlayback() }
            .task { position = store.read(positionKey, fallback: Optional<Int>.none); restored = true }
            .environment(\.openURL, OpenURLAction { url in
                if url.scheme == "atelierword", let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value {
                    selectedWord = (store.availableLessons.flatMap(\.words) + store.savedWords).first { $0.id == id }
                    if let selectedWord { store.set("lookup/\(selectedWord.id)", selectedWord) }
                    return .handled
                }
                return .systemAction
            })
            .sheet(item: $selectedWord) { word in
                NavigationStack { WordDetail(word: word).toolbar { ToolbarItem { Button(store.t("Close", "关闭")) { selectedWord = nil } } } }
                    .desktopSheetMinimum(width: 320, height: 420)
            }
            .navigationTitle(daily ? store.t("Daily reading", "每日阅读") : store.t("Lesson text", "课程文本"))
            .toolbar {
                if (speech.hasActivePlayback && speech.lastTarget?.scope == playbackScope) ||
                    speechPreparation.pendingOwner?.scope == playbackScope {
                    ToolbarItem {
                        Button(action: stopReaderPlayback) {
                            Label(store.t("Stop audio", "停止播放"), systemImage: "stop.fill")
                        }
                    }
                }
            }
            .pronunciationToolbar()
        } else { NoDayView() }
    }

    @ViewBuilder private func readerColumn<Content: View>(_ content: Content) -> some View {
        #if os(macOS)
        content
            .padding(.vertical, 24)
            .frame(maxWidth: 712, alignment: .leading)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .center)
        #else
        if usesIPadReaderLayout {
            content
                .padding(.vertical, 24)
                .frame(minWidth: 0, maxWidth: 712, alignment: .leading)
                .padding(.horizontal, 24)
                .containerRelativeFrame(.horizontal, alignment: .center)
        } else {
            content
                .padding(24)
                .frame(maxWidth: 760, alignment: .center)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        #endif
    }

    @ViewBuilder private var translationToggle: some View {
        let title = store.t("Show translations", "显示翻译")
        if usesIPadReaderLayout {
            let toggle = Toggle(isOn: $translation) {
                Text(title).fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                toggle.fixedSize(horizontal: true, vertical: false)
                toggle
            }
            .toggleStyle(.switch)
        } else {
            Toggle(title, isOn: $translation)
        }
    }

    @ViewBuilder private func completionRow(_ assignment: StudyAssignment) -> some View {
        #if os(macOS)
        macStudyActionRow { completionActions(assignment) }
        #else
        if usesIPadReaderLayout {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { completionActions(assignment) }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) { completionActions(assignment) }
            }
        } else {
            HStack { completionActions(assignment) }
        }
        #endif
    }

    @ViewBuilder private func completionActions(_ assignment: StudyAssignment) -> some View {
        Button(store.completed(activity) ? store.t("Undo mark as read", "取消已读标记") : store.t("Mark as read", "标记为已读")) { store.toggleRead(activity, in: assignment) }
            #if os(macOS)
            .buttonStyle(.bordered)
            .controlSize(.large)
            .tint(.primary)
            .foregroundStyle(.primary)
            #else
            .buttonStyle(.borderedProminent)
            .tint(colorScheme == .dark ? .white : .black)
            .foregroundStyle(colorScheme == .dark ? .black : .white)
            #endif
        if daily {
            Button(store.t("Switch reading", "换一篇")) { store.switchReading(in: assignment) }
                #if os(macOS)
                .tint(.primary)
                #endif
                .disabled(store.completed(.reading))
        }
    }

    private func stopReaderPlayback() {
        speechPreparation.cancel(scope: playbackScope)
        if speech.lastTarget?.scope == playbackScope && speech.hasActivePlayback { speech.stop() }
    }

    private func resetReaderPlayback() {
        stopReaderPlayback()
        playbackScope = UUID()
    }

    private func linkedText(_ excerpt: ReadingText, words: [Word]) -> AttributedString {
            var rendered = AttributedString(excerpt.plain)
            for link in excerpt.links {
                guard let word = words.first(where: { $0.id == link.wordID || $0.id.hasSuffix(":" + link.wordID) }),
                      let range = Range(link.range, in: rendered) else { continue }
                var components = URLComponents()
                components.scheme = "atelierword"
                components.host = "lookup"
                components.queryItems = [URLQueryItem(name: "id", value: word.id)]
                rendered[range].link = components.url
                rendered[range].swiftUI.foregroundColor = .primary
                rendered[range].underlineStyle = .single
            }
            return rendered
    }

    func source(_ lesson: Lesson) -> String {
        if ["original", "b1-starter"].contains(lesson.packId) {
            return store.t("Original Atelier français text · AI-assisted", "Atelier français 原创文本 · AI 辅助")
        }
        if let credit = store.bundledCourses?.credits.first(where: { $0.id == lesson.packId }) {
            return credit.title.text(store.language) + " · " + credit.author
        }
        let credit: PackCredit? = store.read("course/credit/\(lesson.packId)", fallback: Optional<PackCredit>.none)
        if let credit { return credit.title.text(store.language) + " · " + credit.author }
        return store.t("Learner-imported text · source not provided", "学习者导入文本 · 未提供来源")
    }
}

private struct ReadingExcerptView: View {
    let passage: ReadingPassage
    let index: Int
    let scope: UUID
    let linkedText: AttributedString
    let translation: String?
    let listenTitle: String
    @Environment(FrenchPronunciation.self) private var speech

    var body: some View {
        let excerpt = passage.excerpts[index]
        let active = speech.speechHighlight?.range(in: passage, excerpt: index, scope: scope)
        let wholePassage = PronunciationTarget(scope: scope)
        let passageTarget = active != nil && speech.lastTarget == wholePassage && speech.playbackSource == .deviceVoice &&
            speech.spokenRange.flatMap { passage.highlight(for: $0, excerpt: nil)?.excerpt } == index ? wholePassage : nil
        let rendered = active.map { linkedText.highlightingSpeech($0) } ?? linkedText
        VStack(alignment: .leading, spacing: 8) {
            Text(rendered).font(.title3).lineSpacing(7).textSelection(.enabled)
            if let translation { Text(translation) }
            SpeechButtons(text: excerpt.plain, showsVoiceRecovery: false, style: .excerpt(listenTitle: listenTitle),
                          target: PronunciationTarget(scope: scope, excerpt: index), narratingPassage: passageTarget)
                #if os(macOS)
                .tint(.primary)
                #endif
        }
    }

}

extension AttributedString {
    func highlightingSpeech(_ range: NSRange) -> Self {
        guard let target = Range(range, in: self) else { return self }
        var highlighted = self
        highlighted[target].swiftUI.backgroundColor = Color.primary.opacity(0.18)
        return highlighted
    }
}

struct SelfCheckView: View {
    let check: SelfCheck
    let namespace: String
    let assignment: StudyAssignment?
    @EnvironmentObject private var store: StudyStore
    @State private var answer = ""
    @State private var revealedKey: String?
    var body: some View {
        let generation = store.generation
        let key = namespace + "/self/\(check.id)"
        VStack(alignment: .leading, spacing: 12) {
            Text(check.prompt.text(store.language)).font(.headline)
            TextField(store.t("Your answer", "你的答案"), text: $answer, axis: .vertical)
                .textFieldStyle(.roundedBorder).onChange(of: answer) { _, new in
                    guard generation == store.generation, assignment.map(store.isCurrent) != false else { return }
                    let persisted: String? = store.read(key, fallback: nil)
                    if (persisted ?? "") != new { store.set(key, new) }
                }
            Button(store.t("Compare with model answer", "与参考答案比较")) { revealedKey = revealedKey == key ? nil : key }
            if revealedKey == key {
                SpokenPhrase(text: check.model.plain, translation: check.model.translation(store.language), showsVoiceRecovery: false)
                    .id(key)
            }
        }.task(id: key) {
            if revealedKey != key { revealedKey = nil }
            answer = store.read(key, fallback: "")
        }
    }
}
