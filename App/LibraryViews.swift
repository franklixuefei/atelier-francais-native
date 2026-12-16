import SwiftUI
import UniformTypeIdentifiers

struct LessonsView: View {
    @EnvironmentObject private var store: StudyStore
    @State private var level = "All"
    @State private var importing = false
    @State private var candidate: CoursePack?
    var body: some View {
        List {
            Section {
                Picker(store.t("Level", "级别"), selection: $level) {
                    ForEach(["All", "A1", "A2", "B1"], id: \.self) { Text($0).tag($0) }
                }
            }
            Section(store.t("Add courses", "添加课程")) {
                Button { importing = true } label: {
                    Text(store.t("Import from Files", "从文件导入"))
                        .courseBrowserRowTarget()
                }
                studyLink {
                    CourseDownloadsView { candidate = $0 }
                } label: {
                    Text(store.t("Download from GitHub", "从 GitHub 下载"))
                        .courseBrowserRowTarget()
                }
            }
            ForEach(store.availablePaths.filter { path in
                level == "All" || path.lessons.contains { id in store.availableLessons.first { $0.id == id }?.level == level }
            }) { path in
                Section {
                    studyLink { PathView(path: path) } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(store.pathLabel(path)).font(.headline)
                            if let summary = path.summary { Text(summary.text(store.language)).foregroundStyle(.secondary) }
                            Text("\(path.lessons.count) " + store.t("lessons", "课"))
                        }.padding(.vertical, 6)
                    }
                }
            }
            Section(store.t("Content and rights", "内容与权利")) {
                Text(store.t("Original A1–B1 lessons, AI-assisted. Not textbook chapters or a certified course.",
                             "原创 A1–B1 材料，使用 AI 辅助创作。并非教材章节或认证课程。"))
                ForEach((store.curriculum?.packs ?? []) + (store.bundledCourses?.credits ?? [])) { credit in
                    VStack(alignment: .leading) { Text(credit.title.text(store.language)); Text(credit.author).font(.footnote).foregroundStyle(.secondary) }
                }
            }
        }
        .navigationTitle(store.t("Learning paths", "学习路径"))
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                candidate = try CoursePack(data: CoursePack.readFile(url), store: store)
            } catch {
                store.error = (error as? CourseImportError)?.message(store.language) ?? error.localizedDescription
            }
        }
        .sheet(item: $candidate) { pack in
            NavigationStack {
                List {
                    Text(pack.title.text(store.language)).font(.title2)
                    Text(pack.author)
                    Text(store.t("\(pack.lessons.count) lessons · \(pack.paths.count) paths · revision \(pack.revision)",
                                 "\(pack.lessons.count) 节课程 · \(pack.paths.count) 条路径 · 版本 \(pack.revision)"))
                    Text(store.t("Install only material you have rights to use. This native importer accepts new text-only JSON packs; ZIP/audio and replacing installed packs are not supported yet.",
                                 "仅安装你有权使用的材料。原生导入器支持新的纯文本 JSON 包，尚不支持 ZIP、音频或替换已有课程包。"))
                    Button(store.t("Install pack", "安装课程包")) {
                        do { try pack.install(in: store); candidate = nil }
                        catch {
                            store.error = (error as? CourseImportError)?.message(store.language) ?? error.localizedDescription
                        }
                    }.buttonStyle(.borderedProminent)
                    Button(store.t("Cancel", "取消")) { candidate = nil }
                }.navigationTitle(store.t("Import preview", "导入预览"))
            }.desktopSheetMinimum(width: 340, height: 440)
        }
    }
}

private struct CourseDownloadsView: View {
    let onPreview: (CoursePack) -> Void
    @EnvironmentObject private var store: StudyStore
    @State private var catalog: CourseDownloadCatalog?
    @State private var refreshID = 0
    @State private var refreshing = false
    @State private var refreshNotice: String?
    @State private var requested: CourseDownloadCatalog.Pack?

    var body: some View {
        List {
            Section {
                Text(store.t("Download a public text-only course without signing in to GitHub. Nothing is uploaded; downloaded courses are installed locally only after you confirm.",
                             "从 GitHub 下载公开的纯文本课程，无需登录。应用不会上传内容；确认后才会在本机安装课程。"))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 12)
                Button { refreshID += 1 } label: {
                    Text(store.t("Refresh list", "刷新列表"))
                        .courseBrowserRowTarget()
                }
                .disabled(refreshing || requested != nil)
                #if !os(macOS)
                refreshStatus
                #endif
            }
            #if os(macOS)
            if refreshing || refreshNotice != nil {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        refreshStatus
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 12)
                    .accessibilityElement(children: .combine)
                }
            }
            #endif
            if let catalog {
                Section {
                    ForEach(catalog.packs) { entry in
                        let title = entry.displayName(store.language)
                        let blocker = entry.knownPackID.flatMap { CoursePack.importBlocker(for: $0, store: store) }
                        if let blocker {
                            packRow(title: title, status: blocker.message(store.language))
                                .fixedSize(horizontal: false, vertical: true)
                                .foregroundStyle(.primary)
                                .accessibilityElement(children: .combine)
                        } else {
                            Button { requested = entry } label: {
                                packRow(title: title, status: requested?.id == entry.id
                                    ? store.t("Downloading…", "正在下载…") : nil)
                                    .courseBrowserRowTarget()
                            }
                            .disabled(requested != nil)
                        }
                    }
                    if catalog.packs.isEmpty { Text(store.t("No courses are available to download.", "没有可下载的课程。")) }
                }
            }
        }
        .navigationTitle(store.t("Download from GitHub", "从 GitHub 下载"))
        .task(id: refreshID) { await refreshCatalog() }
        .task(id: requested?.id) {
            guard let entry = requested else { return }
            defer { if requested?.id == entry.id { requested = nil } }
            do {
                let pack = try await CourseDownloads().preview(entry, in: store)
                try Task.checkCancellation()
                onPreview(pack)
            } catch {
                if !Task.isCancelled {
                    store.error = (error as? CourseImportError)?.message(store.language) ??
                        (error as? CourseDownloadError)?.message(store.language) ?? error.localizedDescription
                }
            }
        }
    }

    @ViewBuilder private var refreshStatus: some View {
        if refreshing {
            Text(store.t("Checking for courses…", "正在检查课程…")).foregroundStyle(.secondary)
        } else if let refreshNotice {
            Text(refreshNotice)
                #if os(macOS)
                .fontWeight(.semibold)
                #else
                .foregroundStyle(.secondary)
                #endif
            Text(catalog != nil
                ? store.t("Showing the previous list.", "正在显示之前的列表。")
                : store.t("Import from Files is still available.", "仍可从文件导入。"))
                .foregroundStyle(.secondary)
        }
    }

    private func packRow(title: String, status: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            if let status {
                Text(status).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 10)
    }

    private func refreshCatalog() async {
        let known = try? CourseDownloadCatalog.load()
        if catalog == nil { catalog = known }
        refreshing = true
        defer { refreshing = false }
        do {
            let result = try await CourseDownloads().refreshCatalog(keeping: catalog, known: known)
            try Task.checkCancellation()
            switch result {
            case .updated(let updated):
                catalog = updated
                refreshNotice = nil
            case .unavailable(let previous, let rateLimited):
                catalog = previous
                refreshNotice = rateLimited
                    ? CourseDownloadError.rateLimited.message(store.language)
                    : store.t("Couldn’t refresh the GitHub course list.", "无法刷新 GitHub 课程列表。")
            }
        } catch {
            if !Task.isCancelled { refreshNotice = error.localizedDescription }
        }
    }
}

private extension View {
    func courseBrowserRowTarget() -> some View {
        fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
    }
}

struct PathView: View {
    let path: LearningPath
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    var body: some View {
        List {
            Section {
                Text(store.pathLabel(path)).font(.title2)
                if let summary = path.summary { Text(summary.text(store.language)) }
                if BundledCourseCatalog.owns(path.id) {
                    Text(availabilityLabel).foregroundStyle(.secondary)
                }
                Button(store.usesAppleCourseRecord ? store.t("Use as my usual study path", "设为常用学习路径")
                       : store.t("Use this path from my next study day", "从下个学习日使用此路径")) {
                    store.selectPath(path.id)
                }
                if store.usesAppleCourseRecord {
                    Text(store.t("Choosing a path is separate from choosing a specific next lesson.",
                                 "选择常用路径不会替你选择下节课。")).font(.footnote).foregroundStyle(.secondary)
                }
                if store.plan == nil || !store.hasWork && store.dayPlans.allSatisfy({ $0.date == StudyPlanner.dateKey() }) {
                    Button(store.t("Start this path today", "今天开始此路径")) { store.start(path: path, today: true) }
                }
            }
            Section(store.t("Lessons", "课程")) {
                ForEach(path.lessons, id: \.self) { id in
                    if let lesson = store.availableLessons.first(where: { $0.id == id }) {
                        studyLink { LessonPreview(lesson: lesson, path: path) } label: {
                            HStack {
                                VStack(alignment: .leading) { Text(lesson.title); Text(lesson.level).foregroundStyle(.secondary) }
                                Spacer()
                                if store.dayPlans.contains(where: { $0.pathID == path.id && $0.lesson.id == id }) {
                                    Text(store.t("Assigned", "已分配")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }.navigationTitle(store.pathLabel(path))
    }

    private var availabilityLabel: String {
        if !store.usesAppleCourseRecord {
            return store.t("Available offline. Progress on this path stays on this device.", "可离线学习。此路径的进度仅保存在本机。")
        }
        if account.enabled && account.canEnableSync {
            return store.t("Available offline. Eligible progress syncs while iCloud sync is on.", "可离线学习。启用 iCloud 同步时，符合条件的进度会同步。")
        }
        return store.t("Available offline. iCloud sync is not active.", "可离线学习。iCloud 同步当前未启用。")
    }
}
struct LessonPreview: View {
    let lesson: Lesson
    let path: LearningPath
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    var body: some View {
        List {
            Section {
                Text(lesson.title).font(.title2)
                if let practises = lesson.practises { Text(practises.text(store.language)) }
                Text(store.t("Previewing never changes today's lesson.", "预览不会改变今日课程。")).font(.footnote).foregroundStyle(.secondary)
                switch Result(catching: { try account.nextLessonStartControl(path: path, lesson: lesson, for: store) }) {
                case .success(let control) where control.needsResolution:
                    studyNavigationLink(.row) {
                        Form { AppleNextLessonSection() }
                            .navigationTitle(store.t("Next study day", "下个学习日"))
                    } label: {
                        Text(store.t("Resolve next lesson choices", "解决下节课的选项冲突"))
                    }
                case .success(let control) where control.isScheduled:
                    Label(store.t("Selected for the next study day", "已选为下个学习日的课程"), systemImage: "checkmark.circle")
                case .success(let control):
                    Button(store.t("Start here next study day", "下个学习日从这里开始")) {
                        account.startNextLesson(from: control, for: store)
                    }
                case .failure:
                    Text(store.t("The next lesson choices couldn’t be verified.", "无法验证下节课的选项。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                studyLink(store.t("Read lesson text", "阅读课程文本")) { ReaderView(daily: false, preview: lesson) }
            }
            earlierProgress
            Section(store.t("Words", "单词")) {
                ForEach(lesson.words) { word in studyLink(word.prompt) { WordDetail(word: word) } }
            }
            Section(store.t("Related grammar", "相关语法")) {
                ForEach(lesson.grammar, id: \.self) { id in
                    if let note = store.curriculum?.grammar.first(where: { $0.id == id }) {
                        studyLink(note.title.text(store.language)) { GrammarDetail(note: note) }
                    }
                }
            }
        }
        #if os(macOS)
        .studyLibraryMeasure()
        .environment(\.defaultMinListRowHeight, 36)
        #endif
        .navigationTitle(lesson.level)
    }

    @ViewBuilder private var earlierProgress: some View {
        let rows = Result {
            try store.earlierAppleProgress(path: path, lesson: lesson).map { day in
                (day: day, date: try day.dateLabel(language: store.language))
            }
        }
        switch rows {
        case .success(let days) where !days.isEmpty:
            Section {
                ForEach(days, id: \.day.id) { row in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: row.date).font(.subheadline.weight(.semibold))
                        Text(verbatim: row.day.vocabularyLabel(language: store.language))
                        ForEach(row.day.activities) { activity in
                            Text(verbatim: activity.label(language: store.language))
                            if row.day.vocabularyGoals.count > 1 {
                                Text(store.t("Goals: \(activity.vocabularyGoal) words · \(activity.verbGoal) forms",
                                             "目标：\(activity.vocabularyGoal) 个单词 · \(activity.verbGoal) 个变位"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text(store.t("Earlier progress", "以往进度"))
            } footer: {
                Text(store.t("Read only. Your current lesson stays the same.", "仅供查看。当前课程不会改变。"))
            }
        case .failure:
            Section(store.t("Earlier progress", "以往进度")) {
                Text(store.t("Earlier progress couldn’t be verified.", "无法验证以往进度。")).foregroundStyle(.secondary)
            }
        default:
            EmptyView()
        }
    }
}
struct ConjugationView: View {
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        List {
            Text(store.t("Check today's assigned forms to update the daily plan, or pick a verb to practise on your own.",
                         "检查今日指定的动词变位可更新每日计划，也可以选择动词自行练习。"))
                .foregroundStyle(.secondary)
            if let plan = store.plan, !plan.prompts.isEmpty {
                Section(store.t("Today's assignment", "今日任务")) {
                    studyLink { ActivityView(activity: .verbs) } label: {
                        StudyLinkLabel(
                            title: store.completed(.verbs) ? store.t("Revisit today's verb practice", "回顾今日动词练习") :
                                store.t("Continue today's verb practice", "继续今日动词练习"),
                            detail: Activity.verbs.progressLabel(in: plan, store: store)
                        )
                    }
                }
            }
            Section(store.t("Practise by verb", "按动词练习")) {
                ForEach(1...3, id: \.self) { group in
                    studyLink(store.t("Group \(group) verbs", "第 \(group) 组动词")) { VerbGroupView(group: group) }
                }
            }
        }
        .studyLandingListMeasure()
        .navigationTitle(Destination.conjugation.title(store))
    }
}

private struct VerbGroupView: View {
    let group: Int
    @EnvironmentObject private var store: StudyStore

    var body: some View {
        List {
            ForEach(store.curriculum?.verbs.filter { $0.group == group } ?? []) { verb in
                studyLink { VerbPractice(verb: verb) } label: {
                    StudyLinkLabel(title: verb.infinitive, detail: verb.meaning.text(store.language))
                }
            }
        }
        .studyLibraryMeasure()
        .navigationTitle(store.t("Group \(group) verbs", "第 \(group) 组动词"))
    }
}
struct DailyVerbView: View {
    @EnvironmentObject private var store: StudyStore
    @State private var index: Int?
    @State private var given = ""
    var body: some View {
        if let plan = store.plan, let assignment = store.assignment, !plan.prompts.isEmpty {
            let current = min(index ?? store.nextVerbIndex(in: plan), plan.prompts.count - 1)
            let prompt = plan.prompts[current]
            if let verb = store.curriculum?.verbs.first(where: { $0.id == prompt.verbID }) {
                List {
                    Section {
                        Text("\(current + 1) / \(plan.prompts.count)").foregroundStyle(.secondary)
                        Text(verb.infinitive).font(.largeTitle)
                        Text(verb.meaning.text(store.language))
                        Text(verb.subject(prompt.person) + " …").font(.title2)
                        TextField(store.t("Present tense, with or without subject", "现在时，可带或不带主语"), text: $given)
                            .autocorrectionDisabled().onSubmit { store.answer(prompt, given: given, verb: verb, in: assignment) }
                            .onChange(of: given) { _, new in store.draftVerbAnswer(new, for: prompt, in: assignment) }
                            .disabled(store.verbAnswer(prompt) != nil)
                        if let answer = store.verbAnswer(prompt) {
                            Text(answer.correct ? store.t("Correct", "正确") : store.t("Compare your answer:", "比较你的答案："))
                            Text(answer.expected).font(.title3)
                            SpeechButtons(text: answer.expected)
                            Button(store.t("Next form", "下一个变位")) {
                                index = min(current + 1, plan.prompts.count - 1)
                                given = store.read(assignment.workKey(.verbs, item: "draft/\(plan.prompts[index!].id)"), fallback: "")
                            }
                        } else {
                            Button(store.t("Check", "检查")) { store.answer(prompt, given: given, verb: verb, in: assignment) }
                                .buttonStyle(.borderedProminent).disabled(given.isEmpty)
                        }
                        if store.completed(.verbs) { Label(store.t("Today's conjugation complete", "今日动词练习已完成"), systemImage: "checkmark.circle") }
                    }
                }.navigationTitle(store.t("Present tense", "现在时"))
                    .pronunciationToolbar()
                    .task(id: assignment.workKey(.verbs, item: "draft/\(prompt.id)")) {
                        given = store.read(assignment.workKey(.verbs, item: "draft/\(prompt.id)"), fallback: "")
                    }
            }
        } else { NoDayView() }
    }
}
struct VerbPractice: View {
    let verb: Verb
    @EnvironmentObject private var store: StudyStore
    @State private var person = 0
    @State private var given = ""
    @State private var checked = false
    var body: some View {
        List {
            Section {
                Text(verb.meaning.text(store.language))
                if let note = verb.note { Text(note.text(store.language)) }
                Text(verb.subject(person) + " …").font(.largeTitle)
                TextField(store.t("Your answer", "你的答案"), text: $given).autocorrectionDisabled()
                Button(store.t("Check", "检查")) { checked = true }.disabled(given.isEmpty)
                if checked {
                    Text(verb.accepts(given, person: person) ? store.t("Correct", "正确") : store.t("Model: ", "参考：") + verb.spoken(person))
                    SpeechButtons(text: verb.spoken(person))
                    Button(store.t("Next person", "下一个人称")) { person = (person + 1) % 6; given = ""; checked = false }
                }
            }
            Section(store.t("Present indicative", "直陈式现在时")) {
                ForEach(0..<6, id: \.self) { person in
                    VStack(alignment: .leading) { Text(verb.spoken(person)); SpeechButtons(text: verb.spoken(person)) }
                }
            }
            Text(store.t("Independent practice does not change today's progress.", "独立练习不会改变今日进度。")).font(.footnote).foregroundStyle(.secondary)
        }.navigationTitle(verb.infinitive)
            .pronunciationToolbar()
    }
}
struct GrammarView: View {
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        List {
            Text(store.t("Look up a rule and read its examples. This reference doesn't change today's progress.",
                         "查阅语法规则及例句。查阅不会改变今日进度。"))
                .foregroundStyle(.secondary)
            ForEach(store.curriculum?.grammarGroups ?? []) { group in
                Section(group.title.text(store.language)) {
                    ForEach(store.curriculum?.grammar.filter { $0.group == group.id } ?? []) { note in
                        studyLink(note.title.text(store.language)) { GrammarDetail(note: note) }
                    }
                }
            }
        }
        .studyLandingListMeasure()
        .navigationTitle(Destination.grammar.title(store))
    }
}
struct GrammarDetail: View {
    let note: GrammarNote
    @EnvironmentObject private var store: StudyStore
    @State private var reference = ""
    var body: some View {
        List {
            Section {
                Text(note.title.text(store.language)).font(.title2)
                Text(note.summary.text(store.language))
                ForEach(Array(note.body.enumerated()), id: \.offset) { _, paragraph in Text(paragraph.text(store.language)) }
            }
            Section(store.t("Examples", "例句")) {
                ForEach(Array(note.examples.enumerated()), id: \.offset) { _, example in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(example.plain).font(.title3)
                        Text(example.translation(store.language)).foregroundStyle(.secondary)
                        SpeechButtons(text: example.plain)
                    }
                }
            }
            Section(store.t("Your 你好法语 reference", "你的你好法语参考")) {
                TextField(store.t("Volume, lesson and pages", "册、课和页码"), text: $reference, axis: .vertical)
                    .onChange(of: reference) { _, new in store.set("grammarReference/\(note.id)", new) }
                studyLink(store.t("Practise conjugation", "练习动词变位")) { ConjugationView() }
            }
            Section(store.t("Related topics", "相关主题")) {
                ForEach(note.related, id: \.self) { id in
                    if let related = store.curriculum?.grammar.first(where: { $0.id == id }) {
                        studyLink(related.title.text(store.language)) { GrammarDetail(note: related) }
                    }
                }
            }
        }
            .studyLibraryMeasure()
            .navigationTitle(note.level)
            .pronunciationToolbar()
            .onAppear { reference = store.read("grammarReference/\(note.id)", fallback: "") }
    }
}
struct CompanionView: View {
    @EnvironmentObject private var store: StudyStore
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var newRecord = false
    @State private var importing = false
    @State private var pending: [CompanionRecord]?
    @State private var exporting = false
    private var usesCompactTitle: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    var body: some View {
        List {
            Section {
                Text(usesCompactTitle
                     ? store.t("Organize your notes, references and vocabulary for 你好法语. No publisher passages or recordings are bundled.",
                               "整理你的《你好法语》笔记、参考资料和词汇。应用不提供出版社课文或录音。")
                     : store.t("Organize your own book references, notes and words. No publisher passages or recordings are bundled.",
                               "整理你自己的教材参考、笔记和词汇。应用不提供出版社课文或录音。"))
                    .fixedSize(horizontal: false, vertical: true)
                Button(store.t("Add lesson record", "添加课程记录")) { newRecord = true }
                Button(store.t("Import companion JSON", "导入伴学 JSON")) { importing = true }
                Button(store.t("Export companion JSON", "导出伴学 JSON")) { exporting = true }
            }
            ForEach(store.companionRecords) { record in
                studyLink(record.title) { CompanionEditor(record: record) }
            }
            if store.availablePaths.contains(where: { $0.id == "companion" }) {
                Button(store.t("Use companion from next study day", "下个学习日使用伴学路径")) { store.selectPath("companion") }
            }
        }.navigationTitle(usesCompactTitle ? Destination.companion.compactTitle(store) : Destination.companion.title(store))
            .sheet(isPresented: $newRecord) {
                NavigationStack {
                    CompanionEditor(record: CompanionRecord(volume: 1, lesson: "", title: "", pages: "", notes: "", audioURL: "", words: []), isNew: true)
                }.desktopSheetMinimum(width: 360, height: 520)
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let data = try Data(contentsOf: url)
                    guard data.count < 2_000_000 else { throw ContentError.invalid }
                    let records = try JSONDecoder().decode([CompanionRecord].self, from: data)
                    guard records.count <= 100, Set(records.map(\.id)).count == records.count,
                          records.allSatisfy({ !$0.title.isEmpty && [1, 2].contains($0.volume) && $0.words.count <= 60 }) else { throw ContentError.invalid }
                    pending = records
                } catch { store.error = error.localizedDescription }
            }
            .confirmationDialog(store.t("Import preview", "导入预览") + " · \(pending?.count ?? 0) " + store.t("records; matching IDs replace your existing records", "条记录；相同 ID 将替换已有记录"),
                                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible) {
                Button(store.t("Import", "导入")) {
                    do {
                        try store.commit { replica in
                            for record in pending ?? [] { try replica.set("companion/\(record.id)", record, device: store.device) }
                        }
                        pending = nil
                    } catch { store.error = error.localizedDescription }
                }
                Button(store.t("Cancel", "取消"), role: .cancel) { pending = nil }
            }
            .fileExporter(isPresented: $exporting, document: JSONDocument(value: store.companionRecords),
                          contentType: .json, defaultFilename: "atelier-companion") { result in
                if case .failure(let error) = result { store.error = error.localizedDescription }
            }
    }
}
struct CompanionEditor: View {
    @State var record: CompanionRecord
    var isNew = false
    @State private var word = ""
    @State private var meaning = ""
    @State private var remove = false
    @EnvironmentObject private var store: StudyStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Form {
            Section {
                Picker(store.t("Volume", "册"), selection: $record.volume) { Text("1").tag(1); Text("2").tag(2) }
                TextField(store.t("Lesson", "课"), text: $record.lesson)
                TextField(store.t("Title", "标题"), text: $record.title)
                TextField(store.t("Pages", "页码"), text: $record.pages)
                TextField(store.t("Your notes", "你的笔记"), text: $record.notes, axis: .vertical)
                TextField(store.t("Authorized audio link (https)", "有权使用的音频链接（https）"), text: $record.audioURL)
                if let url = URL(string: record.audioURL), url.scheme == "https" {
                    Link(store.t("Open your audio · external", "打开你的音频 · 外部链接"), destination: url)
                }
            }
            Section(store.t("Your words", "你的词汇")) {
                ForEach(record.words) { item in Text(item.prompt + " · " + item.meaning.text(store.language)) }
                TextField(store.t("French word (include article)", "法语单词（包含冠词）"), text: $word)
                TextField(store.t("Meaning", "释义"), text: $meaning)
                Button(store.t("Add word", "添加单词")) {
                    record.words.append(Word(id: "companion/\(record.id):\(UUID().uuidString)", fr: word, pos: "expr",
                                             meaning: Translation(en: meaning, zh: meaning),
                                             example: Example(fr: word, en: meaning, zh: meaning)))
                    word = ""; meaning = ""
                }.disabled(word.isEmpty || meaning.isEmpty || record.words.count >= 60)
            }
            Section {
                Button(store.t("Save record", "保存记录")) {
                    guard record.audioURL.isEmpty || URL(string: record.audioURL)?.scheme == "https" else { store.error = "Audio links must use https."; return }
                    store.set("companion/\(record.id)", record)
                    if store.error == nil { dismiss() }
                }.disabled(record.title.isEmpty || record.lesson.isEmpty)
                if isNew {
                    Button(store.t("Cancel", "取消"), role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button(store.t("Delete record", "删除记录"), role: .destructive) { remove = true }
                }
            }
        }.navigationTitle(store.t("Lesson record", "课程记录"))
            .confirmationDialog(store.t("Delete this record? Existing daily snapshots stay available.", "删除此记录？已有每日快照会保留。"), isPresented: $remove, titleVisibility: .visible) {
                Button(store.t("Delete", "删除"), role: .destructive) { store.delete("companion/\(record.id)"); dismiss() }
                Button(store.t("Cancel", "取消"), role: .cancel) { remove = false }
            }
    }
}
struct JSONDocument<Value: Codable>: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var value: Value
    init(value: Value) { self.value = value }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        value = try JSONDecoder().decode(Value.self, from: data)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: try JSONEncoder().encode(value)) }
}
