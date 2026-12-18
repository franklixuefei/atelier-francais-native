@testable import AtelierSpeech
import Foundation
import XCTest
@testable import AtelierCore

final class AppSpeechPolicyTests: XCTestCase {
    func testSpokenHighlightRequiresExactOwnerAndExpandsNativeUTF16Ranges() throws {
        let owner = SpokenContent(target: PronunciationTarget(scope: UUID()), text: "e\u{301} 🥐")
        let duplicate = SpokenContent(target: PronunciationTarget(scope: UUID()), text: owner.text)
        let canonicalLookalike = SpokenContent(target: owner.target, text: "é 🥐")
        let highlight = try XCTUnwrap(SpeechHighlight(state: .speaking, target: owner.target, text: owner.text,
                                                      range: NSRange(location: 1, length: 1)))
        XCTAssertEqual(highlight.range(for: owner), NSRange(location: 0, length: 2))
        XCTAssertNil(highlight.range(for: duplicate))
        XCTAssertNil(highlight.range(for: canonicalLookalike))
        let noTokenRanges = SpeechHighlight(state: .speaking, target: owner.target, text: owner.text, range: nil)
        XCTAssertEqual(noTokenRanges?.range(for: owner), NSRange(location: 0, length: 5))
        for state in [PronunciationState.idle, .preparing, .failed(.interrupted)] {
            XCTAssertNil(SpeechHighlight(state: state, target: owner.target, text: owner.text, range: nil))
        }
    }

    func testPassageHighlightDistinguishesWholePassageFromOneOfTwoIdenticalExcerpts() throws {
        let scope = UUID()
        let passage = ReadingPassage(paragraphs: [["Bonjour"], ["Bonjour"]], separator: "\n\n")
        let excerpt = PronunciationTarget(scope: scope, excerpt: 1)
        let one = try XCTUnwrap(SpeechHighlight(state: .speaking, target: excerpt, text: "Bonjour", range: nil))
        XCTAssertNil(one.range(in: passage, excerpt: 0, scope: scope))
        XCTAssertEqual(one.range(in: passage, excerpt: 1, scope: scope), NSRange(location: 0, length: 7))
        let whole = PronunciationTarget(scope: scope)
        let timed = SpeechHighlight(state: .speaking, target: whole, text: passage.plain, range: NSRange(location: 9, length: 4))
        XCTAssertNil(timed?.range(in: passage, excerpt: 0, scope: scope))
        XCTAssertEqual(timed?.range(in: passage, excerpt: 1, scope: scope), NSRange(location: 0, length: 4))
        let untimed = SpeechHighlight(state: .speaking, target: whole, text: passage.plain, range: nil)
        XCTAssertEqual(untimed?.range(in: passage, excerpt: 0, scope: scope), NSRange(location: 0, length: 7))
        XCTAssertEqual(untimed?.range(in: passage, excerpt: 1, scope: scope), NSRange(location: 0, length: 7))
    }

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
