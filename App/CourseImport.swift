import Foundation

struct CoursePack: Identifiable {
    enum Origin { case imported, bundled }

    let id: String
    let title: Translation
    let author: String
    let revision: Int
    let lessons: [Lesson]
    let paths: [LearningPath]
    private let origin: Origin

    static func isValidID(_ id: String) -> Bool {
        id.range(of: #"^[a-z0-9][a-z0-9-]{0,46}[a-z0-9]$"#, options: .regularExpression) != nil
    }

    @MainActor init(data: Data, store: StudyStore) throws {
        try self.init(data: data, origin: .imported, existingLessons: store.availableLessons,
                      verbIDs: Set(store.curriculum?.verbs.map(\.id) ?? []))
        try validateImport(in: store)
    }

    init(data: Data, origin: Origin, existingLessons: [Lesson], verbIDs: Set<String>) throws {
        guard data.count <= 2_000_000 else { throw ContentError.invalid }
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
        guard store.bundledCourses?.credits.contains(where: { $0.id == BundledCourseCatalog.namespace + id }) != true else {
            throw CourseImportError.alreadyBundled
        }
        guard !store.availableLessons.contains(where: { $0.packId == id }) else {
            throw CourseImportError.alreadyInstalled
        }
        let knownLessons = Set(lessons.map(\.id) + store.availableLessons.map(\.id))
        guard paths.allSatisfy({ $0.lessons.allSatisfy(knownLessons.contains) }) else { throw ContentError.invalid }
    }

    @MainActor func install(in store: StudyStore) throws {
        try validateImport(in: store)
        try store.commit { replica in
            for lesson in lessons { try replica.set("course/lesson/\(lesson.id)", lesson, device: store.device) }
            for path in paths { try replica.set("course/path/\(path.id)", path, device: store.device) }
            try replica.set("course/credit/\(id)", credit, device: store.device)
        }
    }
}
enum CourseImportError: LocalizedError {
    case alreadyBundled, alreadyInstalled

    var errorDescription: String? {
        switch self {
        case .alreadyBundled: return "This pack already comes with Atelier. Find it under Learning paths."
        case .alreadyInstalled: return "This course pack is already installed. No courses were changed."
        }
    }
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
