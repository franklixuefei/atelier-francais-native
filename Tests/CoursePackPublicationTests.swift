import CryptoKit
import XCTest
@testable import AtelierCore

final class CoursePackPublicationTests: XCTestCase {
    private let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("App/Core/Resources/course-packs", isDirectory: true)

    func testCandidateFile() throws {
        let environment = ProcessInfo.processInfo.environment
        let priorPath = environment["ATELIER_COURSE_PACK_BASELINE_FILE"]
        guard let path = environment["ATELIER_COURSE_PACK_FILE"] else {
            if priorPath != nil {
                XCTFail("Set ATELIER_COURSE_PACK_FILE when ATELIER_COURSE_PACK_BASELINE_FILE is set.")
                return
            }
            throw XCTSkip("Set ATELIER_COURSE_PACK_FILE to validate a candidate.")
        }
        let dependencies = try Dependencies()
        let data = try read(URL(fileURLWithPath: path))
        let pack = try validate(data, using: dependencies)
        if let priorPath {
            let prior = try validate(read(URL(fileURLWithPath: priorPath)), using: dependencies)
            try checkDisplayOnlyRevision(pack, against: prior)
            print("No decoded changes outside the revision number and pack or lesson titles: \(pack.id), revision \(prior.revision) to \(pack.revision)")
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        print("Native course validation passed: \(pack.id) revision \(pack.revision), \(data.count) bytes, SHA-256 \(digest)")
    }

    func testDisplayOnlyRevisionPasses() throws {
        let dependencies = try Dependencies()
        let prior = try validate(Data(RevisionFixture.prior.utf8), using: dependencies)
        let candidate = try validate(Data(RevisionFixture.headingOnly.utf8), using: dependencies)
        XCTAssertNotEqual(candidate.lessons[0].title, prior.lessons[0].title)
        XCTAssertNoThrow(try checkDisplayOnlyRevision(candidate, against: prior))
    }

    func testStableIDsDoNotMakeChangedModelAnswerCompatible() throws {
        let dependencies = try Dependencies()
        let prior = try validate(Data(RevisionFixture.prior.utf8), using: dependencies)
        let candidate = try validate(Data(RevisionFixture.changedModelAnswer.utf8), using: dependencies)
        XCTAssertEqual(candidate.id, prior.id)
        XCTAssertEqual(candidate.paths.map(\.id), prior.paths.map(\.id))
        XCTAssertEqual(candidate.lessons.map(\.id), prior.lessons.map(\.id))
        XCTAssertEqual(candidate.lessons[0].words.map(\.id), prior.lessons[0].words.map(\.id))
        let previousCheck = try XCTUnwrap(prior.lessons[0].selfCheck?.first)
        let nextCheck = try XCTUnwrap(candidate.lessons[0].selfCheck?.first)
        XCTAssertEqual(nextCheck.id, previousCheck.id)
        XCTAssertEqual(nextCheck.prompt, previousCheck.prompt)
        XCTAssertNotEqual(nextCheck.model.fr, previousCheck.model.fr)
        XCTAssertThrowsError(try checkDisplayOnlyRevision(candidate, against: prior)) {
            XCTAssertEqual($0 as? PublicationError, .revisionNeedsReview("Self-check exercises changed in publication-fixture/cafe."))
        }
    }

    func testCheckedInPacks() throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertFalse(files.isEmpty)
        let dependencies = try Dependencies()
        for file in files {
            XCTAssertNoThrow(try validate(read(file), using: dependencies), file.lastPathComponent)
        }
    }

    func testNativeDecodeDoesNotProveGrammarReferenceExists() throws {
        let dependencies = try Dependencies()
        let baseline = try read(directory.appendingPathComponent("atelier-a1-extended.json"))
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: baseline) as? [String: Any])
        var lessons = try XCTUnwrap(raw["lessons"] as? [[String: Any]])
        let missing = "publication-test-missing-grammar"
        lessons[0]["grammar"] = [missing]
        raw["lessons"] = lessons
        let candidate = try JSONSerialization.data(withJSONObject: raw)

        XCTAssertNoThrow(try dependencies.decode(candidate))
        XCTAssertThrowsError(try validate(candidate, using: dependencies)) {
            XCTAssertEqual($0 as? PublicationError, .unknownGrammar(missing))
        }
    }

    func testRejectsNonUTF8AndOversizeInput() throws {
        let dependencies = try Dependencies()
        let baseline = try read(directory.appendingPathComponent("atelier-a1-extended.json"))
        let utf16 = try XCTUnwrap(String(data: baseline, encoding: .utf8)?.data(using: .utf16))
        XCTAssertThrowsError(try validate(utf16, using: dependencies)) {
            XCTAssertEqual($0 as? PublicationError, .notUTF8)
        }
        let oversized = baseline + Data(repeating: 0x20, count: CoursePack.maximumBytes + 1 - baseline.count)
        XCTAssertThrowsError(try validate(oversized, using: dependencies)) {
            XCTAssertEqual($0 as? CourseImportError, .tooLarge)
        }
    }

    private func read(_ file: URL) throws -> Data {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard file.pathExtension == "json", values.isRegularFile == true, values.isSymbolicLink == false else {
            throw PublicationError.notRegularJSON
        }
        return try CoursePack.readFile(file)
    }

    private func validate(_ data: Data, using dependencies: Dependencies) throws -> CoursePack {
        guard data.count <= CoursePack.maximumBytes else { throw CourseImportError.tooLarge }
        guard String(data: data, encoding: .utf8) != nil else { throw PublicationError.notUTF8 }
        let pack = try dependencies.decode(data)
        if let missing = pack.lessons.lazy.flatMap(\.grammar).first(where: { !dependencies.grammarIDs.contains($0) }) {
            throw PublicationError.unknownGrammar(missing)
        }
        return pack
    }

    private func checkDisplayOnlyRevision(_ candidate: CoursePack, against prior: CoursePack) throws {
        guard candidate.id == prior.id, candidate.revision > prior.revision else {
            throw PublicationError.revisionNeedsReview("Expected the same pack ID and a higher revision.")
        }
        guard candidate.author == prior.author else {
            throw PublicationError.revisionNeedsReview("The author field changed.")
        }
        guard candidate.lessons.map(\.id) == prior.lessons.map(\.id) else {
            throw PublicationError.revisionNeedsReview("Lesson IDs or order changed.")
        }
        for (next, previous) in zip(candidate.lessons, prior.lessons) {
            guard next.selfCheck == previous.selfCheck else {
                throw PublicationError.revisionNeedsReview("Self-check exercises changed in \(previous.id).")
            }
            var lesson = next
            lesson.revision = previous.revision
            lesson.title = previous.title
            guard lesson == previous else {
                throw PublicationError.revisionNeedsReview("Lesson content changed in \(previous.id).")
            }
        }
        guard candidate.paths.map(\.id) == prior.paths.map(\.id) else {
            throw PublicationError.revisionNeedsReview("Path IDs or order changed.")
        }
        for (next, previous) in zip(candidate.paths, prior.paths) {
            guard next.lessons == previous.lessons, next.label == previous.label,
                  next.summary == previous.summary, next.focus == previous.focus else {
                throw PublicationError.revisionNeedsReview("Path content changed in \(previous.id).")
            }
        }
    }

    private struct Dependencies {
        let lessons: [Lesson]
        let verbIDs: Set<String>
        let grammarIDs: Set<String>

        init() throws {
            let legacy = try Curriculum.load()
            lessons = legacy.lessons + (try BundledCourseCatalog.load(legacy: legacy)).lessons
            verbIDs = Set(legacy.verbs.map(\.id))
            grammarIDs = Set(legacy.grammar.map(\.id))
        }

        func decode(_ data: Data) throws -> CoursePack {
            try CoursePack(data: data, origin: .imported, existingLessons: lessons, verbIDs: verbIDs)
        }
    }

    private enum PublicationError: LocalizedError, Equatable {
        case notRegularJSON, notUTF8, unknownGrammar(String), revisionNeedsReview(String)

        var errorDescription: String? {
            switch self {
            case .notRegularJSON: "Use a regular .json file, not a symlink."
            case .notUTF8: "Save the exact candidate as UTF-8 JSON."
            case .unknownGrammar(let id): "Unknown bundled grammar reference: \(id)"
            case .revisionNeedsReview(let reason): "Course revision needs review: \(reason)"
            }
        }
    }
}

private enum RevisionFixture {
    static let prior = """
    {
      "format": "atelier-francais/course-pack", "formatVersion": 1, "id": "publication-fixture", "revision": 1,
      "title": {"en": "Cafe practice fixture", "zh": "咖啡馆练习测试"}, "author": "Synthetic fixture",
      "lessons": [{
        "id": "cafe", "level": "A1", "number": 1, "title": "Le café", "topic": {"en": "Drinks", "zh": "饮品"},
        "words": [{"id": "coffee", "fr": "café", "pos": "n", "article": "le",
          "meaning": {"en": "coffee", "zh": "咖啡"},
          "example": {"fr": "Je bois du café.", "en": "I drink coffee.", "zh": "我喝咖啡。"}}],
        "text": {"title": "Au café", "paragraphs": [[{"fr": "Je bois du café.", "en": "I drink coffee.", "zh": "我喝咖啡。"}]]},
        "verbs": [], "selfCheck": [{"id": "drink", "prompt": {"en": "What do I drink?", "zh": "我喝什么？"},
          "model": {"fr": "Tu bois du café.", "en": "You drink coffee.", "zh": "你喝咖啡。"}}]
      }],
      "paths": [{"id": "path-one", "label": {"en": "Cafe path", "zh": "咖啡馆学习路径"}, "lessons": ["cafe"]}]
    }
    """

    static let headingOnly = """
    {
      "format": "atelier-francais/course-pack", "formatVersion": 1, "id": "publication-fixture", "revision": 2,
      "title": {"en": "Cafe practice fixture", "zh": "咖啡馆练习测试"}, "author": "Synthetic fixture",
      "lessons": [{
        "id": "cafe", "level": "A1", "number": 1, "title": "Commander au café", "topic": {"en": "Drinks", "zh": "饮品"},
        "words": [{"id": "coffee", "fr": "café", "pos": "n", "article": "le",
          "meaning": {"en": "coffee", "zh": "咖啡"},
          "example": {"fr": "Je bois du café.", "en": "I drink coffee.", "zh": "我喝咖啡。"}}],
        "text": {"title": "Au café", "paragraphs": [[{"fr": "Je bois du café.", "en": "I drink coffee.", "zh": "我喝咖啡。"}]]},
        "verbs": [], "selfCheck": [{"id": "drink", "prompt": {"en": "What do I drink?", "zh": "我喝什么？"},
          "model": {"fr": "Tu bois du café.", "en": "You drink coffee.", "zh": "你喝咖啡。"}}]
      }],
      "paths": [{"id": "path-one", "label": {"en": "Cafe path", "zh": "咖啡馆学习路径"}, "lessons": ["cafe"]}]
    }
    """

    static let changedModelAnswer = """
    {
      "format": "atelier-francais/course-pack", "formatVersion": 1, "id": "publication-fixture", "revision": 2,
      "title": {"en": "Cafe practice fixture", "zh": "咖啡馆练习测试"}, "author": "Synthetic fixture",
      "lessons": [{
        "id": "cafe", "level": "A1", "number": 1, "title": "Le café", "topic": {"en": "Drinks", "zh": "饮品"},
        "words": [{"id": "coffee", "fr": "café", "pos": "n", "article": "le",
          "meaning": {"en": "coffee", "zh": "咖啡"},
          "example": {"fr": "Je bois du café.", "en": "I drink coffee.", "zh": "我喝咖啡。"}}],
        "text": {"title": "Au café", "paragraphs": [[{"fr": "Je bois du café.", "en": "I drink coffee.", "zh": "我喝咖啡。"}]]},
        "verbs": [], "selfCheck": [{"id": "drink", "prompt": {"en": "What do I drink?", "zh": "我喝什么？"},
          "model": {"fr": "Tu bois du thé.", "en": "You drink tea.", "zh": "你喝茶。"}}]
      }],
      "paths": [{"id": "path-one", "label": {"en": "Cafe path", "zh": "咖啡馆学习路径"}, "lessons": ["cafe"]}]
    }
    """
}
