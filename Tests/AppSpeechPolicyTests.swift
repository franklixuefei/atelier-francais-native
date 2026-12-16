@testable import AtelierSpeech
import Foundation
import XCTest
@testable import AtelierCore

final class AppSpeechPolicyTests: XCTestCase {
    @MainActor func testPackagedPolicyPrefersThomasAndNeverFallsBackToExcludedVoices() {
        let driver = PickerDevice()
        let thomas = FrenchVoice(id: "thomas", name: "Thomas (Enhanced)", language: "fr-FR", quality: .enhanced)
        let compact = FrenchVoice(id: "compact", name: "Thomas", language: "fr-FR", quality: .standard)
        let eddy = FrenchVoice(id: "eddy", name: "Eddy", language: "fr-FR", quality: .premium)
        let fallback = FrenchVoice(id: "fallback", name: "Amélie", language: "fr-FR", quality: .premium)
        driver.voices = [eddy, fallback, compact, thomas]
        let speech = FrenchPronunciation(automaticVoicePolicy: AppSpeechPolicy.load(), driver: driver)
        XCTAssertEqual(speech.automaticVoice, thomas)
        driver.voices = [eddy, fallback]
        speech.refreshVoices()
        XCTAssertEqual(speech.automaticVoice, fallback)
        driver.voices = [eddy]
        speech.refreshVoices()
        XCTAssertFalse(speech.canPronounce("le café"))
        speech.pronounce("le café")
        XCTAssertEqual(speech.playbackState, .failed(.automaticFranceVoiceUnavailable))
        XCTAssertTrue(driver.requests.isEmpty)
        speech.selectVoice(identifier: eddy.id)
        speech.pronounce("le café")
        XCTAssertEqual(driver.requests.count, 1)
    }

    @MainActor func testMissingMalformedAndInvalidConfigurationDisableOnlyAutomatic() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("policy.json")
        let invalid = [
            "{",
            #"{"version":2,"locale":"fr-FR","preferredNames":["Thomas"],"excludedNames":["Eddy"]}"#,
            #"{"version":1,"locale":"fr-CA","preferredNames":["Thomas"],"excludedNames":["Eddy"]}"#,
            #"{"version":1,"locale":"fr-FR","preferredNames":["Thomas"],"excludedNames":[" thomas "]}"#,
            #"{"version":1,"locale":"fr-FR","preferredNames":["Thomas"]}"#,
        ]
        let policies = try invalid.map { json in
            try Data(json.utf8).write(to: url)
            return AppSpeechPolicy.load(from: url)
        } + [AppSpeechPolicy.load(from: nil)]
        for policy in policies {
            let speech = FrenchPronunciation(automaticVoicePolicy: policy, driver: PickerDevice())
            XCTAssertEqual(speech.voiceAvailability, .automaticVoicePolicyUnavailable)
            XCTAssertNil(speech.automaticVoice)
            XCTAssertFalse(speech.canPronounce("Une phrase."))
            XCTAssertFalse(speech.canPronounce("le café"))
        }
    }
}
