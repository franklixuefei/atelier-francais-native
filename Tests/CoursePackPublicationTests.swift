import CryptoKit
import XCTest
@testable import AtelierCore

final class CoursePackPublicationTests: XCTestCase {
    private let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("App/Core/Resources/course-packs", isDirectory: true)

    func testCandidateFile() throws {
        guard let path = ProcessInfo.processInfo.environment["ATELIER_COURSE_PACK_FILE"] else {
            throw XCTSkip("Set ATELIER_COURSE_PACK_FILE to validate a candidate.")
        }
        let data = try read(URL(fileURLWithPath: path))
        let pack = try validate(data, using: Dependencies())
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        print("Native course validation passed: \(pack.id) revision \(pack.revision), \(data.count) bytes, SHA-256 \(digest)")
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
        case notRegularJSON, notUTF8, unknownGrammar(String)

        var errorDescription: String? {
            switch self {
            case .notRegularJSON: "Use a regular .json file, not a symlink."
            case .notUTF8: "Save the exact candidate as UTF-8 JSON."
            case .unknownGrammar(let id): "Unknown bundled grammar reference: \(id)"
            }
        }
    }
}
