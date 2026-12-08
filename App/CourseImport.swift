import Foundation

struct CoursePack: Identifiable {
    enum Origin { case imported, bundled }

    static let maximumBytes = 2_000_000
    let id: String
    let title: Translation
    let author: String
    let revision: Int
    let lessons: [Lesson]
    let paths: [LearningPath]
    private let origin: Origin
    private var importGeneration: UUID?

    static func isValidID(_ id: String) -> Bool {
        id.range(of: #"^[a-z0-9][a-z0-9-]{0,46}[a-z0-9]$"#, options: .regularExpression) != nil
    }

    @MainActor init(data: Data, store: StudyStore) throws {
        try self.init(data: data, origin: .imported, existingLessons: store.availableLessons,
                      verbIDs: Set(store.curriculum?.verbs.map(\.id) ?? []))
        try validateImport(in: store)
        importGeneration = store.generation
    }

    init(data: Data, origin: Origin, existingLessons: [Lesson], verbIDs: Set<String>) throws {
        guard data.count <= Self.maximumBytes else { throw CourseImportError.tooLarge }
        let raw = try JSONDecoder().decode(RawPack.self, from: data)
        let namespace = origin == .bundled ? BundledCourseCatalog.namespace + raw.id : raw.id
        guard raw.format == "atelier-francais/course-pack", raw.formatVersion == 1, raw.revision > 0,
              Self.isValidID(raw.id),
              !["original", "b1-starter", "companion"].contains(raw.id),
              origin == .imported || !existingLessons.contains(where: { $0.packId == namespace }),
              (raw.media ?? []).isEmpty, !raw.author.isEmpty,
              (1...60).contains(raw.lessons.count), (1...12).contains(raw.paths.count) else { throw ContentError.invalid }
        self.origin = origin
        id = namespace; title = raw.title; author = raw.author; revision = raw.revision
        lessons = try raw.lessons.enumerated().map { index, lesson in
            guard Self.isValidID(lesson.id),
                  ["A1", "A2", "B1"].contains(lesson.level), (1...60).contains(lesson.words.count),
                  !lesson.title.isEmpty, !lesson.text.paragraphs.isEmpty,
                  lesson.verbs.allSatisfy(verbIDs.contains),
                  lesson.words.allSatisfy({ !$0.fr.isEmpty && !$0.meaning.en.isEmpty && !$0.meaning.zh.isEmpty }) else { throw ContentError.invalid }
            let uid = "\(namespace)/\(lesson.id)"
            var words = lesson.words
            guard Set(words.map(\.id)).count == words.count else { throw ContentError.invalid }
            for i in words.indices { words[i].id = "\(uid):\(words[i].id)" }
            return Lesson(id: uid, packId: namespace, revision: raw.revision, level: lesson.level,
                          number: lesson.number ?? index + 1, title: lesson.title, topic: lesson.topic,
                          practises: lesson.practises, words: words, text: lesson.text,
                          verbs: lesson.verbs, grammar: lesson.grammar ?? [], selfCheck: lesson.selfCheck)
        }
        paths = raw.paths.map { path in
            var copy = path
            copy.id = "\(namespace)/\(path.id)"
            copy.lessons = path.lessons.map { $0.contains("/") ? $0 : "\(namespace)/\($0)" }
            return copy
        }
        let lessonIDs = Set(lessons.map(\.id) + existingLessons.map(\.id))
        guard Set(lessons.map(\.id)).count == lessons.count, Set(paths.map(\.id)).count == paths.count,
              paths.allSatisfy({ !$0.lessons.isEmpty && $0.lessons.count <= 120 && $0.lessons.allSatisfy(lessonIDs.contains) }) else { throw ContentError.invalid }
    }

    var credit: PackCredit {
        PackCredit(id: id, title: title, author: author, summary: origin == .bundled
            ? Translation(en: "Bundled original course", zh: "内置原创课程")
            : Translation(en: "Learner-imported text-only course", zh: "学习者导入的纯文本课程"))
    }

    @MainActor private func validateImport(in store: StudyStore) throws {
        guard origin == .imported else { throw ContentError.invalid }
        if let blocker = Self.importBlocker(for: id, store: store) { throw blocker }
        let knownLessons = Set(lessons.map(\.id) + store.availableLessons.map(\.id))
        guard paths.allSatisfy({ $0.lessons.allSatisfy(knownLessons.contains) }) else { throw ContentError.invalid }
    }

    @MainActor func install(in store: StudyStore) throws {
        guard importGeneration == store.generation else { throw CourseImportError.profileChanged }
        try validateImport(in: store)
        try store.commit { replica in
            for lesson in lessons { try replica.set("course/lesson/\(lesson.id)", lesson, device: store.device) }
            for path in paths { try replica.set("course/path/\(path.id)", path, device: store.device) }
            try replica.set("course/credit/\(id)", credit, device: store.device)
        }
    }

    @MainActor static func importBlocker(for id: String, store: StudyStore) -> CourseImportError? {
        if store.bundledCourses?.credits.contains(where: { $0.id == BundledCourseCatalog.namespace + id }) == true {
            return .alreadyBundled
        }
        return store.availableLessons.contains(where: { $0.packId == id }) ? .alreadyInstalled : nil
    }

    static func readFile(_ url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while data.count <= maximumBytes,
              let chunk = try file.read(upToCount: min(64_000, maximumBytes + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
        }
        return data
    }
}
enum CourseImportError: LocalizedError {
    case alreadyBundled, alreadyInstalled, profileChanged, tooLarge

    func message(_ language: String) -> String {
        let zh = language == "zh"
        switch self {
        case .alreadyBundled: return zh ? "此课程包已内置。请在学习路径中查找。" : "This pack already comes with Atelier. Find it under Learning paths."
        case .alreadyInstalled: return zh ? "此课程包已安装，未改动任何课程。" : "This course pack is already installed. No courses were changed."
        case .profileChanged: return zh ? "学习档案已切换，未安装课程。请重新打开预览。" : "Your study profile changed. Nothing was installed; open the preview again."
        case .tooLarge: return zh ? "课程包超过 2 MB 限制。" : "This course pack exceeds the 2 MB limit."
        }
    }
    var errorDescription: String? { message("en") }
}
private struct RawPack: Decodable {
    var format: String
    var formatVersion: Int
    var id: String
    var revision: Int
    var title: Translation
    var author: String
    var lessons: [RawLesson]
    var paths: [LearningPath]
    var media: [EmptyMedia]?
}
private struct EmptyMedia: Decodable {}
private struct RawLesson: Decodable {
    var id: String
    var level: String
    var number: Int?
    var title: String
    var topic: Translation
    var practises: Translation?
    var words: [Word]
    var text: LessonText
    var verbs: [String]
    var grammar: [String]?
    var selfCheck: [SelfCheck]?
}
