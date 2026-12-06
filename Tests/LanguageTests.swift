import XCTest
@testable import AtelierCore

final class LanguageTests: XCTestCase {
    func testSystemMatchesSupportedLanguageAndFallsBackToEnglish() {
        XCTAssertEqual(InterfaceLanguage.resolve(preference: "system", preferredLanguages: ["zh-Hans-CN", "en"]), "zh")
        XCTAssertEqual(InterfaceLanguage.resolve(preference: "system", preferredLanguages: ["en-US"]), "en")
        XCTAssertEqual(InterfaceLanguage.resolve(preference: "system", preferredLanguages: ["fr-FR"]), "en")
    }
    func testManualOverrideAndReturningToSystem() {
        XCTAssertEqual(InterfaceLanguage.resolve(preference: "en", preferredLanguages: ["zh-Hans"]), "en")
        XCTAssertEqual(InterfaceLanguage.resolve(preference: "zh", preferredLanguages: ["en"]), "zh")
        XCTAssertEqual(InterfaceLanguage.resolve(preference: "system", preferredLanguages: ["zh-Hans"]), "zh")
    }
    @MainActor func testDefaultsAndCloudSyncKeepPreferenceNotResolvedAppearance() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierLanguageTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let planID = store.plan?.id
        XCTAssertEqual(store.languagePreference, "system")
        XCTAssertEqual(store.theme, "system")
        store.set("pref/language", "zh")
        XCTAssertEqual(store.language, "zh")
        store.set("pref/language", "system")
        store.set("pref/theme", "system")
        let projection = try CloudProjection.export(store.replica, curriculum: XCTUnwrap(store.curriculum))
        XCTAssertEqual(try projection.get("pref/language", as: String.self), "system")
        XCTAssertEqual(try projection.get("pref/theme", as: String.self), "system")
        XCTAssertEqual(store.plan?.id, planID)
    }
    func testCloudRejectsInvalidLanguageInsteadOfApplyingIt() throws {
        let curriculum = try Curriculum.load()
        var invalid = Replica()
        try invalid.set("pref/language", "notes must not sync", device: "test")
        XCTAssertThrowsError(try CloudProjection.export(invalid, curriculum: curriculum))
        XCTAssertThrowsError(try CloudProjection.receive(invalid, curriculum: curriculum, local: Replica()))
    }
}
