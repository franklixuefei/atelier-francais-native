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
            let legacySprints = typedSprints
            if store.plan?.words.isEmpty == false || !earlierDrills.isEmpty || !legacySprints.isEmpty {
                Section(store.t("Optional practice", "选做练习")) {
                    if store.plan?.words.isEmpty == false {
                        drillLink("dictation")
                        drillLink("recall")
                        drillLink(WordSprintRound.mode)
                    }
                    ForEach(legacySprints, id: \.self) { key in
                        let words = store.read(key + "/deck", fallback: [Word]())
                        let title = store.t("Earlier typed sprint", "旧版打字冲刺")
                        let detail = words.first?.prompt ?? ""
                        studyLink { DrillView(mode: "sprint", sessionKey: key) } label: {
                            StudyLinkLabel(title: title, detail: detail)
                        }
                    }
                    ForEach(earlierDrills, id: \.self) { key in
                        let mode = store.read(key + "/mode", fallback: "recall")
                        studyLink { DrillView(mode: mode, sessionKey: key) } label: {
                            StudyLinkLabel(title: store.t("Resume previous drill", "继续上次练习"),
                                           detail: DrillWording.title(mode, store: store))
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

    private func drillLink(_ mode: String) -> some View {
        studyLink { DrillView(mode: mode) } label: {
            StudyLinkLabel(title: DrillWording.title(mode, store: store),
                           detail: DrillWording.launchDescription(mode, store: store))
        }
    }

    private var typedSprints: [String] {
        store.replica.entries.values.filter {
            $0.key.hasPrefix("\(store.prefix)/drill/") && $0.key.hasSuffix("/sprint/deck") && $0.value != nil
        }.sorted { $0.stamp > $1.stamp }.map { String($0.key.dropLast(5)) }
    }

    private var previousDrills: [String] {
        let prefix = "\(store.prefix)/drill/"
        return store.replica.entries.keys.filter { $0.hasPrefix(prefix) && $0.hasSuffix("/deck") }
            .map { String($0.dropLast(5)) }
            .filter { key in
                let deck: [Word] = store.read(key + "/deck", fallback: [])
                let index: Int = store.read(key + "/index", fallback: 0)
                return !key.hasSuffix("/sprint") && !key.contains(store.plan?.id ?? "none") && index < deck.count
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

@MainActor private enum DrillWording {
    static func title(_ mode: String, store: StudyStore) -> String {
        switch mode {
        case "dictation": store.t("Dictation", "听写")
        case "sprint": store.t("Earlier typed sprint", "旧版打字冲刺")
        case WordSprintRound.mode: store.t("Word sprint", "单词冲刺")
        default: store.t("Text recall", "文字回忆")
        }
    }

    static func launchDescription(_ mode: String, store: StudyStore) -> String {
        guard mode == WordSprintRound.mode else { return instruction(mode, store: store) }
        return store.t("Pick the meaning from shuffled choices. No timer; see your score at the end.",
                       "从打乱的选项中选出释义。不计时，结束后查看得分。")
    }

    static func instruction(_ mode: String, store: StudyStore) -> String {
        switch mode {
        case "dictation":
            store.t("Listen, then type the French word with its article.", "听发音，然后输入法语单词及其冠词。")
        case WordSprintRound.mode:
            store.t("Read the French word and choose its meaning. No time limit.",
                    "阅读法语单词并选择释义。不限时。")
        default:
            store.t("Read the meaning, then type the French word with its article.",
                    "阅读释义，然后输入法语单词及其冠词。")
        }
    }
}

struct DrillView: View {
    var mode: String
    var sessionKey: String? = nil
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    @State private var draft: Draft?
    @State private var inspecting: Inspection?
    @State private var restart: Restart?
    @State private var dictationScope = UUID()
    @State private var editor = UUID()
    @FocusState private var answerFocused: Bool
    private var key: String { sessionKey ?? "\(store.prefix)/drill/\(store.plan?.id ?? "none")/\(mode)" }
    private var session: StudyStore.DrillSession? { store.drillSession(key: key, in: sessionKey == nil ? store.assignment : nil) }
    private var isSprint: Bool { mode == WordSprintRound.mode }

    private struct Draft {
        let session: StudyStore.DrillSession
        let index: Int
        let text: String
    }

    private struct Inspection {
        let session: StudyStore.DrillSession
        let anchor: Int
        let index: Int
    }

    private struct Restart {
        let session: StudyStore.DrillSession
        let anchor: Int
    }

    var body: some View {
        List {
            if let session, let position = position(in: session) {
                let words = store.drillWords(session)
                if words.indices.contains(position.index) {
                    if isSprint {
                        sprintSection(words, in: session, position: position)
                    } else {
                        wordSection(words, in: session, position: position)
                    }
                } else {
                    Section {
                        Label(store.t("Drill complete", "练习已完成"), systemImage: "checkmark.circle")
                        if isSprint {
                            let correct = words.indices.filter { store.drillAnswer($0, in: session)?.correct == true }.count
                            Text(store.t("\(correct) of \(words.count) correct", "共 \(words.count) 题，答对 \(correct) 题"))
                                .font(.title2.weight(.semibold))
                                .accessibilityIdentifier("drill.sprint.score")
                        }
                        Button(store.t("Retry missed words", "重试错误单词")) {
                            reset(Restart(session: session, anchor: position.anchor), missedOnly: true)
                        }
                    }
                }
                historyControls(session, position: position, count: words.count)
                restartControl(session, anchor: position.anchor)
            } else {
                Text(store.t("This drill is no longer available. Return to Words to open another drill.",
                             "此练习已不可用。请返回单词页面选择其他练习。"))
            }
        }
        .navigationTitle(DrillWording.title(mode, store: store))
        .pronunciationToolbar()
        .onChange(of: session) { _, _ in clearTransientState() }
        .onDisappear { clearTransientState() }
        .task(id: session) {
            if let session { store.prepareDrill(session, mode: mode) }
        }
    }

    private func sprintSection(_ words: [Word], in session: StudyStore.DrillSession, position: StudyStore.DrillPosition) -> some View {
        let index = position.index
        let word = words[index]
        let choices = store.sprintChoices(for: word, in: session)
        let checked = store.drillAnswer(index, in: session)
        return Section {
            Text(DrillWording.instruction(mode, store: store)).font(.footnote).foregroundStyle(.secondary)
            drillProgress(index, count: words.count)
            Text(verbatim: word.prompt).font(.title2)
            if let checked {
                let choice = checked.chosenMeaning?.text(store.language) ?? checked.given
                Label(checked.correct ? store.t("Correct", "正确") : store.t("Not quite", "不完全正确"),
                      systemImage: checked.correct ? "checkmark.circle" : "info.circle")
                Text(verbatim: store.t("Your choice: \(choice)", "你的选择：\(choice)"))
                if !checked.correct {
                    let meaning = word.meaning.text(store.language)
                    Text(verbatim: store.t("Correct meaning: \(meaning)", "正确释义：\(meaning)"))
                }
                if index == position.anchor {
                    Button(words.indices.contains(index + 1) ? store.t("Next question", "下一题") : store.t("See results", "查看结果")) {
                        advance(session, from: position)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("drill.advance")
                }
            } else if session.deckRevision == nil {
                Text(store.t("Preparing questions…", "正在准备题目…"))
            } else if choices.count < 2 {
                Text(store.t("This word doesn’t have enough distinct choices. Try Text recall instead.",
                             "此单词没有足够不同的选项。请改用文字回忆。"))
            } else {
                ForEach(choices) { choice in
                    Button {
                        guard self.position(in: session)?.index == index else { return }
                        store.checkSprintChoice(choice.id, for: word, index: index, in: session)
                    } label: {
                        Text(verbatim: choice.meaning.text(store.language))
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("drill.sprint.choice")
                }
            }
        }
    }

    private func drillProgress(_ index: Int, count: Int) -> some View {
        Text("\(index + 1) / \(count)").foregroundStyle(.secondary)
            .accessibilityLabel(store.t("Word \(index + 1) of \(count)", "第 \(index + 1) 个单词，共 \(count) 个"))
            .accessibilityIdentifier("drill.position")
    }

    private func wordSection(_ words: [Word], in session: StudyStore.DrillSession, position: StudyStore.DrillPosition) -> some View {
        let index = position.index
        let checked = store.drillAnswer(index, in: session)
        let word = checked?.word ?? words[index]
        let target = PronunciationTarget(scope: dictationScope, excerpt: index)
        let version = editor
        let given = Binding(get: {
            if let draft, draft.session == session, draft.index == index { return draft.text }
            return store.read(session.draftKey(index), fallback: "")
        }, set: { value in
            guard isEditing(session, index: index, version: version) else { return }
            draft = Draft(session: session, index: index, text: value)
            if store.read(session.draftKey(index), fallback: "") != value {
                store.set(session.draftKey(index), value)
            }
        })
        let submit = {
            guard isEditing(session, index: index, version: version) else { return }
            store.checkDrillAnswer(word, given: given.wrappedValue, sessionKey: session.key, index: index, in: session.assignment)
        }
        return Section {
            Text(DrillWording.instruction(mode, store: store)).font(.footnote).foregroundStyle(.secondary)
            drillProgress(index, count: words.count)
            drillPrompt(word, checked: checked, target: target)
            if let checked {
                Text(verbatim: checked.given)
                    .accessibilityLabel(Text(verbatim: store.t("Your answer: \(checked.given)", "你的答案：\(checked.given)")))
                Text(French.feedback(expected: checked.expected, given: checked.given, language: store.language))
                if mode == "dictation" {
                    SpokenText(text: checked.expected, target: target).font(.title3)
                } else {
                    Text(checked.expected).font(.title3)
                }
                Text(word.example.plain)
                if position.index == position.anchor {
                    Button(store.t("Next", "下一个")) { advance(session, from: position) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("drill.advance")
                }
            } else {
                TextField(store.t("French, including the article", "法语，包含冠词"), text: given)
                    .autocorrectionDisabled()
                    .focused($answerFocused)
                    .id(version)
                    .onSubmit(submit)
                    .disabled(session.deckRevision == nil)
                    .accessibilityIdentifier("drill.answer")
                Button(store.t("Check", "检查"), action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(session.deckRevision == nil || given.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("drill.check")
            }
            Text(store.t("Answers and drafts save as you go. This drill does not complete today's word cards.",
                         "答案和草稿即时保存。此练习不会自动完成今日单词卡。")).font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func drillPrompt(_ word: Word, checked: DrillAnswer?, target: PronunciationTarget) -> some View {
        if mode == "dictation" {
            let french = checked?.expected ?? word.prompt
            let canPlay = speech.canPronounce(french)
            if canPlay {
                SpeechButtons(text: french, concealsSource: checked == nil, showsVoiceRecovery: false, target: target)
            } else {
                Text(store.t("Device Voice is unavailable. Use the meaning to recall the word.",
                             "设备语音不可用。请根据释义回忆单词。"))
                    .font(.footnote).foregroundStyle(.secondary)
                Text(word.meaning.text(store.language)).font(.title2)
            }
            SettingsView.VoiceRecoveryNotice(showsAvailability: !canPlay)
        } else {
            Text(word.meaning.text(store.language)).font(.title2)
        }
    }

    @ViewBuilder private func historyControls(_ session: StudyStore.DrillSession, position: StudyStore.DrillPosition, count: Int) -> some View {
        if position.previous != nil || position.next != nil {
            Section {
                if let previous = position.previous {
                    Button { inspect(previous, from: position.index, in: session) } label: {
                        Label(store.t("Previous word", "上一个单词"), systemImage: "chevron.backward")
                    }
                    .accessibilityIdentifier("drill.previous")
                }
                if let next = position.next {
                    Button { inspect(next, from: position.index, in: session) } label: {
                        Label(next == count ? store.t("Return to results", "返回练习结果") :
                              next == position.anchor ? store.t("Return to current word", "返回当前单词") :
                              store.t("Next word", "下一个单词"), systemImage: "chevron.forward")
                    }
                    .accessibilityIdentifier("drill.next")
                }
            }
        }
    }

    private func restartControl(_ session: StudyStore.DrillSession, anchor: Int) -> some View {
        Section {
            Button(store.t("Start over", "重新开始"), role: .destructive) {
                guard store.drillPosition(in: session)?.anchor == anchor else { return }
                answerFocused = false
                restart = Restart(session: session, anchor: anchor)
            }
            .accessibilityIdentifier("drill.restart")
            .disabled(session.deckRevision == nil)
            .alert(store.t("Restart this drill?", "重新开始此练习？"), isPresented: Binding(
                get: { restart != nil }, set: { if !$0 { restart = nil } }
            ), presenting: restart) { request in
                Button(store.t("Cancel", "取消"), role: .cancel) {}
                Button(store.t("Start over", "重新开始"), role: .destructive) { reset(request) }
            } message: { _ in
                Text(store.t("Only this drill’s answers and drafts will be cleared. Recorded mistakes are kept.",
                             "仅清除此练习的答案和草稿。已记录的错误会保留。"))
            }
        }
    }

    private func position(in session: StudyStore.DrillSession) -> StudyStore.DrillPosition? {
        guard self.session == session, let current = store.drillPosition(in: session) else { return nil }
        guard let inspecting, inspecting.session == session, inspecting.anchor == current.anchor else { return current }
        return store.drillPosition(in: session, inspecting: inspecting.index)
    }

    private func isEditing(_ session: StudyStore.DrillSession, index: Int, version: UUID) -> Bool {
        guard editor == version, session.deckRevision != nil,
              let current = position(in: session), current.index == index, current.anchor == index else { return false }
        return store.drillAnswer(index, in: session) == nil
    }

    private func inspect(_ target: Int, from index: Int, in session: StudyStore.DrillSession) {
        guard let current = position(in: session), current.index == index,
              target == current.previous || target == current.next else { return }
        editor = UUID()
        answerFocused = false
        inspecting = target == current.anchor ? nil : Inspection(session: session, anchor: current.anchor, index: target)
    }

    private func advance(_ session: StudyStore.DrillSession, from position: StudyStore.DrillPosition) {
        guard let current = self.position(in: session), current.index == position.index, current.index == current.anchor,
              store.advanceCheckedDrill(sessionKey: session.key, index: position.index, generation: session.generation,
                                        in: session.assignment) else { return }
        editor = UUID()
        answerFocused = false
        draft = nil
    }

    private func reset(_ request: Restart, missedOnly: Bool = false) {
        guard session == request.session else { return }
        if store.resetDrill(request.session, at: request.anchor, missedOnly: missedOnly) { clearTransientState() }
    }

    private func clearTransientState() {
        editor = UUID()
        dictationScope = UUID()
        answerFocused = false
        draft = nil
        inspecting = nil
        restart = nil
    }
}
struct MistakesView: View {
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        let mistakes = store.mistakeGroups
        List {
            if mistakes.isEmpty { Text(store.t("No recorded mistakes yet.", "暂无错误记录。")) }
            ForEach(mistakes) { item in
                HStack(spacing: 8) {
                    studyLink { WordDetail(word: item.word) } label: {
                        VStack(alignment: .leading) {
                            Text(item.word.prompt)
                            Text(store.t(item.count == 1 ? "1 miss" : "\(item.count) misses", "\(item.count) 次错误"))
                                .foregroundStyle(.secondary)
                            Text(store.t("Last answer: ", "最近答案：") + item.lastAnswer)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    Button(role: .destructive) {
                        store.removeMistakeGroup(item)
                    } label: {
                        Image(systemName: "trash")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text(verbatim: store.t("Delete mistakes for \(item.word.prompt)", "删除 \(item.word.prompt) 的错误记录")))
                    .accessibilityIdentifier("mistakes.remove")
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        store.removeMistakeGroup(item)
                    } label: {
                        Label(store.t("Delete", "删除"), systemImage: "trash")
                    }
                }
            }
        }
        .studyLibraryMeasure()
        .navigationTitle(store.t("Mistake review", "错误复习"))
    }
}
struct SearchView: View {
    @EnvironmentObject private var store: StudyStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Query?
    @State private var selectedResult: Word?
    @State private var clearRequest: ClearRequest?
    #if os(iOS)
    @FocusState private var queryFocused: Bool
    #endif

    private struct Query {
        let generation: UUID
        let text: String
    }

    private struct ClearRequest {
        let generation: UUID
        let searches: [String]
    }

    var body: some View {
        let generation = store.generation
        let binding = Binding(get: { draft?.generation == generation ? draft?.text ?? "" : "" }, set: {
            guard store.generation == generation else { return }
            draft = Query(generation: generation, text: $0)
        })
        Group {
            #if os(iOS)
            if ProcessInfo.processInfo.isiOSAppOnMac {
                toolbarSearch(binding, generation: generation)
            } else {
                mobileSearch(binding, generation: generation)
            }
            #else
            toolbarSearch(binding, generation: generation)
            #endif
        }
        .navigationDestination(item: $selectedResult) { word in
            WordDetail(word: word).pushedStudyToolbar(offersSearch: false)
        }
        .onChange(of: generation) { _, _ in
            draft = nil
            selectedResult = nil
            clearRequest = nil
        }
        .navigationTitle(store.t("Look up", "查词"))
    }

    private var prompt: String { store.t("Word or meaning", "单词或释义") }
    private var help: String {
        store.t("Search French, English or 中文. Accents are optional for lookup.", "搜索法语、英语或中文。查词时可省略重音。")
    }

    private func toolbarSearch(_ query: Binding<String>, generation: UUID) -> some View {
        let term = query.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return List {
            if term.isEmpty {
                Text(help)
                history(query, generation: generation)
            } else {
                matches(term, generation: generation)
            }
        }
        .studyLibraryMeasure()
        .searchable(text: query, prompt: prompt)
        .onSubmit(of: .search) { submit(generation: generation) }
        .toolbar { ToolbarItem { Button(store.t("Close", "关闭")) { dismiss() } } }
    }

    #if os(iOS)
    private func mobileSearch(_ query: Binding<String>, generation: UUID) -> some View {
        let term = query.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return List {
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField(prompt, text: query)
                        .textFieldStyle(.plain)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($queryFocused)
                        .onSubmit { submit(generation: generation) }
                        .accessibilityIdentifier("study.lookup.query")
                    if !query.wrappedValue.isEmpty {
                        Button {
                            query.wrappedValue = ""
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
                if term.isEmpty {
                    Text(help).fixedSize(horizontal: false, vertical: true)
                }
            }
            if term.isEmpty {
                history(query, generation: generation)
            } else {
                Section { matches(term, generation: generation) }
            }
        }
        .listStyle(.insetGrouped)
        .studyLibraryMeasure()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(store.t("Close", "关闭")) { dismiss() }
            }
        }
    }

    #endif

    @ViewBuilder private func history(_ query: Binding<String>, generation: UUID) -> some View {
        if store.recentSearchesUnavailable {
            Text(store.t("Recent searches couldn’t be loaded. You can still look up words.",
                         "无法载入最近搜索。你仍然可以查词。"))
                .foregroundStyle(.secondary)
        } else if !store.recentSearches.isEmpty {
            Section(store.t("Recent searches", "最近搜索")) {
                ForEach(store.recentSearches, id: \.self) { term in
                    HStack(spacing: 8) {
                        Button {
                            guard store.generation == generation else { return }
                            query.wrappedValue = term
                            hideKeyboard()
                        } label: {
                            Label {
                                Text(verbatim: term).fixedSize(horizontal: false, vertical: true)
                            } icon: { Image(systemName: "clock") }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("study.lookup.recent")
                        Button {
                            store.removeRecentSearch(term, generation: generation)
                        } label: {
                            Image(systemName: "xmark")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text(verbatim: store.t("Remove search: \(term)", "移除此搜索：\(term)")))
                        .accessibilityIdentifier("study.lookup.remove-recent")
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            store.removeRecentSearch(term, generation: generation)
                        } label: {
                            Label(store.t("Delete", "删除"), systemImage: "trash")
                        }
                    }
                }
                Button(store.t("Clear history", "清除搜索历史"), role: .destructive) {
                    guard store.generation == generation else { return }
                    clearRequest = ClearRequest(generation: generation, searches: store.recentSearches)
                }
                .accessibilityIdentifier("study.lookup.clear-history")
                .alert(store.t("Clear recent searches?", "清除最近搜索？"), isPresented: Binding(
                    get: { clearRequest != nil }, set: { if !$0 { clearRequest = nil } }
                ), presenting: clearRequest) { request in
                    Button(store.t("Cancel", "取消"), role: .cancel) {}
                    Button(store.t("Clear history", "清除搜索历史"), role: .destructive) {
                        store.clearRecentSearches(expected: request.searches, generation: request.generation)
                    }
                } message: { _ in
                    Text(store.t("This removes search terms for this profile on this device. Your saved words and study progress stay.",
                                 "仅清除此设备上此档案的搜索词。已收藏的单词和学习进度不会更改。"))
                }
            }
        }
    }

    private func result(_ word: Word, term: String, generation: UUID) -> some View {
        Button {
            guard selectedResult == nil, store.generation == generation,
                  draft?.text.trimmingCharacters(in: .whitespacesAndNewlines) == term else { return }
            hideKeyboard()
            store.rememberSearch(term, generation: generation)
            store.set("lookup/\(word.id)", word)
            selectedResult = word
        } label: {
            HStack {
                StudyLinkLabel(title: word.prompt, detail: word.meaning.text(store.language))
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

    private func submit(generation: UUID) {
        guard store.generation == generation, let draft, draft.generation == generation else { return }
        store.rememberSearch(draft.text, generation: generation)
        hideKeyboard()
    }

    private func hideKeyboard() {
        #if os(iOS)
        queryFocused = false
        #endif
    }

    @ViewBuilder private func matches(_ term: String, generation: UUID) -> some View {
        let words = results(term)
        ForEach(words) { result($0, term: term, generation: generation) }
        if words.isEmpty {
            Text(store.t("No local match.", "本地未找到。"))
            if let encoded = term.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
               let url = URL(string: "https://www.frdic.com/dicts/fr/" + encoded) {
                Link(store.t("法语助手 · external dictionary", "法语助手 · 外部词典"), destination: url)
            }
        }
    }

    private func results(_ term: String) -> [Word] {
        let needle = French.fold(term)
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
    @State private var restored: ScrollContext?
    @State private var proposal: StudyStore.ReadingProposal?
    @State private var expandedPreview: ScrollContext?
    @State private var playbackScope = UUID()

    private struct ScrollContext: Hashable {
        let key: String
        let generation: UUID
        let reading: Reading?
    }

    private var lesson: Lesson? { preview ?? store.plan?.lesson }
    private var activity: Activity { daily ? .reading : .text }
    private var positionKey: String { "\(store.prefix)/reader/\(preview?.id ?? store.plan?.id ?? "none")/\(activity.rawValue)" }
    private var scrollContext: ScrollContext {
        ScrollContext(key: positionKey, generation: store.generation, reading: daily ? store.reading : nil)
    }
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
            let positionKey = self.positionKey
            let dailyReading = daily ? store.reading : nil
            let scrollContext = self.scrollContext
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
                        if daily, dailyReading != nil, let assignment, !store.completed(.reading) {
                            Button {
                                proposal = store.proposeReading(in: assignment)
                            } label: {
                                Label(store.t("Try another passage", "试读另一篇"), systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("reading.try-another")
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
                    if let checks = lesson.selfCheck, !daily, !checks.isEmpty {
                        if preview != nil {
                            DisclosureGroup(store.t("Practice what you read (optional)", "阅读自测（选做）"),
                                            isExpanded: Binding(get: { expandedPreview == scrollContext }, set: {
                                guard self.scrollContext == scrollContext else { return }
                                expandedPreview = $0 ? scrollContext : nil
                            })) {
                                if expandedPreview == scrollContext {
                                    selfChecks(checks, namespace: positionKey, assignment: assignment)
                                }
                            }
                            .accessibilityIdentifier("reading.preview.self-checks")
                        } else {
                            selfChecks(checks, namespace: positionKey, assignment: assignment)
                        }
                    }
                    if let assignment {
                        completionRow(assignment)
                    }
                }
                .scrollTargetLayout()
                readerColumn(column)
            }
            .scrollPosition(id: Binding(get: { position }, set: { new in
                guard self.scrollContext == scrollContext else { return }
                position = new
            }), anchor: .top)
            .id(scrollContext)
            .onChange(of: position) { _, new in
                if restored == scrollContext, self.scrollContext == scrollContext, proposal == nil, let new,
                   assignment.map(store.isCurrent) != false, store.read(positionKey, fallback: Optional<Int>.none) != new {
                    store.set(positionKey, new)
                }
            }
            .onChange(of: passage) { _, _ in resetReaderPlayback() }
            .onChange(of: positionKey) { _, _ in resetReaderPlayback() }
            .onChange(of: scrollContext) { _, _ in
                expandedPreview = nil
                proposal = nil
            }
            .onDisappear { expandedPreview = nil }
            .task(id: scrollContext) {
                guard self.scrollContext == scrollContext else { return }
                position = store.read(positionKey, fallback: Optional<Int>.none)
                restored = scrollContext
            }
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
            .sheet(item: $proposal) { proposed in
                ReadingAlternativePreview(reading: proposed.candidate) {
                    let result = store.useReading(proposed)
                    if result == .used {
                        stopReaderPlayback()
                        restored = nil
                        position = -1
                        proposal = nil
                    }
                    return result
                } keep: {
                    proposal = nil
                }
                .desktopSheetMinimum(width: 440, height: 330)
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

    private func selfChecks(_ checks: [SelfCheck], namespace: String, assignment: StudyAssignment?) -> some View {
        ForEach(checks) { check in
            SelfCheckView(check: check, namespace: namespace, assignment: assignment)
        }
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

    private func completionRow(_ assignment: StudyAssignment) -> some View {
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
            .accessibilityIdentifier("reading.mark-read")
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

private struct ReadingAlternativePreview: View {
    @EnvironmentObject private var store: StudyStore
    @State private var failure: String?
    @State private var stale = false
    let reading: Reading
    let use: () -> StudyStore.ReadingUseResult
    let keep: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(store.t("Try another passage", "试读另一篇")).font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(store.t("Preview a different practice passage for today on this device. Your lesson won’t change.",
                                 "预览本设备今天可练习的另一篇文章。今日课程不会更改。"))
                        .foregroundStyle(.secondary)
                    Divider()
                    Text(verbatim: reading.title).font(.headline)
                    Text(verbatim: ReadingText(sentences: Array(reading.sentences.prefix(2))).plain)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("reading.preview.opening")
                    if let failure {
                        Text(verbatim: failure).foregroundStyle(.red)
                            .accessibilityIdentifier("reading.preview.failure")
                    }
                }
                .frame(maxWidth: 620, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(24)
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { actions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) { actions }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    @ViewBuilder private var actions: some View {
        Button(store.t("Keep current passage", "保留当前文章"), role: .cancel, action: keep)
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("reading.preview.keep")
        Button(store.t("Use this passage", "使用这篇文章")) {
            switch use() {
            case .used: break
            case .failed(let message): failure = message
            case .stale(let message): failure = message; stale = true
            }
            if let failure { AccessibilityNotification.Announcement(failure).post() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(stale)
        .accessibilityIdentifier("reading.preview.use")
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
