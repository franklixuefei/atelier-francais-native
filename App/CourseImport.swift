import Foundation

struct CourseImport: Identifiable {
    var id: String
    var title: Translation
    var author: String
    var revision: Int
    var lessons: [Lesson]
    var paths: [LearningPath]
    @MainActor init(data: Data, store: StudyStore) throws {
        guard data.count <= 2_000_000 else { throw ContentError.invalid }
        let raw = try JSONDecoder().decode(RawPack.self, from: data)
        let idPattern = #"^[a-z0-9][a-z0-9-]{0,46}[a-z0-9]$"#
        guard raw.format == "atelier-francais/course-pack", raw.formatVersion == 1, raw.revision > 0,
              raw.id.range(of: idPattern, options: .regularExpression) != nil,
              !["original", "b1-starter", "companion"].contains(raw.id),
              !store.availableLessons.contains(where: { $0.packId == raw.id }),
              (raw.media ?? []).isEmpty, !raw.author.isEmpty,
              (1...60).contains(raw.lessons.count), (1...12).contains(raw.paths.count) else { throw ContentError.invalid }
        id = raw.id; title = raw.title; author = raw.author; revision = raw.revision
        lessons = try raw.lessons.enumerated().map { index, lesson in
            guard lesson.id.range(of: idPattern, options: .regularExpression) != nil,
                  ["A1", "A2", "B1"].contains(lesson.level), (1...60).contains(lesson.words.count),
                  !lesson.title.isEmpty, !lesson.text.paragraphs.isEmpty,
                  lesson.verbs.allSatisfy({ id in store.curriculum?.verbs.contains { $0.id == id } == true }),
                  lesson.words.allSatisfy({ !$0.fr.isEmpty && !$0.meaning.en.isEmpty && !$0.meaning.zh.isEmpty }) else { throw ContentError.invalid }
            let uid = "\(raw.id)/\(lesson.id)"
            var words = lesson.words
            guard Set(words.map(\.id)).count == words.count else { throw ContentError.invalid }
            for i in words.indices { words[i].id = "\(uid):\(words[i].id)" }
            return Lesson(id: uid, packId: raw.id, revision: raw.revision, level: lesson.level,
                          number: lesson.number ?? index + 1, title: lesson.title, topic: lesson.topic,
                          practises: lesson.practises, words: words, text: lesson.text,
                          verbs: lesson.verbs, grammar: lesson.grammar ?? [], selfCheck: lesson.selfCheck)
        }
        paths = raw.paths.map { path in
            var copy = path
            copy.id = "\(raw.id)/\(path.id)"
            copy.lessons = path.lessons.map { $0.contains("/") ? $0 : "\(raw.id)/\($0)" }
            return copy
        }
        let lessonIDs = Set(lessons.map(\.id) + store.availableLessons.map(\.id))
        guard Set(lessons.map(\.id)).count == lessons.count, Set(paths.map(\.id)).count == paths.count,
              paths.allSatisfy({ !$0.lessons.isEmpty && $0.lessons.count <= 120 && $0.lessons.allSatisfy(lessonIDs.contains) }) else { throw ContentError.invalid }
    }
    @MainActor func install(in store: StudyStore) throws {
        try store.commit { replica in
            for lesson in lessons { try replica.set("course/lesson/\(lesson.id)", lesson, device: store.device) }
            for path in paths { try replica.set("course/path/\(path.id)", path, device: store.device) }
            try replica.set("course/credit/\(id)", PackCredit(id: id, title: title, author: author,
                summary: Translation(en: "Learner-imported text-only course", zh: "学习者导入的纯文本课程")), device: store.device)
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
