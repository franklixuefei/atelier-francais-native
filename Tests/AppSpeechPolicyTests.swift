import AtelierSpeech
import Foundation
import XCTest
@testable import AtelierCore

final class AppSpeechPolicyTests: XCTestCase {
    @MainActor func testPackagedPolicyResolvesInstalledFranceThomasWithoutPlaying() {
        let speech = FrenchPronunciation(automaticVoicePolicy: AppSpeechPolicy.load())
        XCTAssertNotEqual(speech.voiceAvailability, .automaticVoicePolicyUnavailable)
        let thomasNames = ["Thomas", "Thomas (Enhanced)", "Thomas (Premium)"]
        let thomas = speech.availableVoices.filter { thomasNames.contains($0.name) && $0.language == "fr-FR" }
        if let bestQuality = thomas.map(\.quality).max(), let automatic = speech.automaticVoice {
            XCTAssertTrue(thomas.contains(automatic))
            XCTAssertEqual(automatic.quality, bestQuality)
        } else {
            XCTAssertTrue(thomas.isEmpty, "Automatic did not resolve an installed France Thomas.")
        }
        if let automatic = speech.automaticVoice {
            XCTAssertEqual(automatic.language, "fr-FR")
            print("Bundled policy -> \(automatic.name) | \(automatic.language) | \(automatic.quality) | \(automatic.id)")
        }
        XCTAssertEqual(speech.playbackState, .idle)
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
            let speech = FrenchPronunciation(automaticVoicePolicy: policy)
            XCTAssertEqual(speech.voiceAvailability, .automaticVoicePolicyUnavailable)
            XCTAssertNil(speech.automaticVoice)
            XCTAssertFalse(speech.canPronounce("Une phrase."))
            XCTAssertTrue(speech.canPronounce("le café"))
        }
    }
}
