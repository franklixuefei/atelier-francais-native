import AVFoundation
import Foundation
import Testing
@testable import AtelierSpeech

@Suite @MainActor
struct FrenchPronunciationTests {
    private let france = FrenchVoice(id: "france", name: "France", language: "fr-FR", quality: .standard)
    private let premiumFrance = FrenchVoice(id: "premium-france", name: "France premium", language: "fr-FR", quality: .premium)
    private let canada = FrenchVoice(id: "canada", name: "Canada", language: "fr-CA", quality: .premium)
    private let english = FrenchVoice(id: "english", name: "English", language: "en-US", quality: .premium)

    private var francePolicy: AutomaticVoicePolicy {
        get throws {
            try AutomaticVoicePolicy(franceLocale: "fr-FR", preferredNames: ["Thomas", "Thomas (Premium)"],
                                     excludedNames: ["Eddy", "Jacques", "Jacques (Enhanced)"])
        }
    }

    @Test func manualRefreshReportsEmptyUnchangedAndUpdatedWithoutChangingExplicitSelection() throws {
        let driver = FakeSpeechDriver(voices: [france, canada])
        let speech = FrenchPronunciation(automaticVoicePolicy: try francePolicy, driver: driver)
        speech.selectVoice(identifier: canada.id)
        #expect(speech.refreshVoices() == .unchanged)
        driver.voices = [english]
        #expect(speech.refreshVoices() == .noneInstalled)
        #expect(speech.selectedVoiceID == canada.id)
        driver.voices = [premiumFrance]
        #expect(speech.refreshVoices() == .updated(count: 1))
        #expect(speech.selectedVoiceID == canada.id)
        #expect(speech.voiceAvailability == .selectedVoiceUnavailable(identifier: canada.id))
    }

    @Test func thomasMetadataAndBestInstalledVariantWinWithoutIdentifierPinning() throws {
        let standard = FrenchVoice(id: "platform-A", name: "Thomas", language: "fr-FR", quality: .standard)
        let enhanced = FrenchVoice(id: "platform-B", name: "Thomas", language: "fr-FR", quality: .enhanced)
        let premium = FrenchVoice(id: "platform-C", name: "Thomas (Premium)", language: "fr_FR", quality: .premium)
        let premiumTie = FrenchVoice(id: "platform-D", name: "Thomas (Premium)", language: "fr_FR", quality: .premium)
        let wrongLocale = FrenchVoice(id: "misleading-fr-FR-Thomas", name: "Thomas", language: "fr-CA", quality: .premium)
        for catalog in [[premiumFrance, standard, wrongLocale], [premiumTie, enhanced, premium, standard, wrongLocale]] {
            let expected = catalog.contains(premium) ? premium : standard
            let driver = FakeSpeechDriver(voices: catalog)
            let speech = FrenchPronunciation(automaticVoicePolicy: try francePolicy, driver: driver)
            #expect(speech.automaticVoice == expected)
            speech.pronounce("Une phrase.")
            #expect(driver.requests.last?.voiceID == expected.id)
            driver.voices.reverse()
            speech.refreshVoices()
            #expect(speech.automaticVoice == expected)
        }
    }

    @Test func eligibleFranceFallbackExcludesRejectedVoicesAndUsesStableQualityOrder() throws {
        let eddy = FrenchVoice(id: "eddy", name: "Eddy", language: "fr-FR", quality: .premium)
        let jacques = FrenchVoice(id: "jacques", name: "Jacques", language: "fr-FR", quality: .premium)
        let alternative = FrenchVoice(id: "a", name: "Another France voice", language: "fr-FR", quality: .enhanced)
        let tie = FrenchVoice(id: "b", name: alternative.name, language: "fr-FR", quality: .enhanced)
        let driver = FakeSpeechDriver(voices: [tie, eddy, canada, france, alternative, jacques])
        let speech = FrenchPronunciation(automaticVoicePolicy: try francePolicy, driver: driver)
        #expect(speech.automaticVoice == alternative)
        #expect(speech.availableVoices.contains(eddy))
        #expect(speech.availableVoices.contains(jacques))
        speech.pronounce("Une phrase.")
        #expect(driver.requests.last?.voiceID == alternative.id)
        driver.voices.reverse()
        speech.refreshVoices()
        #expect(speech.automaticVoice == alternative)
    }

    @Test func onlyRejectedFranceAndNonFranceVoicesRequireExplicitChoiceOrInstall() throws {
        let eddy = FrenchVoice(id: "eddy", name: "Eddy", language: "fr-FR", quality: .premium)
        let jacques = FrenchVoice(id: "jacques", name: "Jacques (Enhanced)", language: "fr-FR", quality: .enhanced)
        let driver = FakeSpeechDriver(voices: [eddy, jacques, canada, english])
        let speech = FrenchPronunciation(automaticVoicePolicy: try francePolicy, driver: driver)
        #expect(speech.automaticVoice == nil)
        #expect(speech.voiceAvailability == .noAutomaticFranceVoice)
        #expect(speech.selectedVoiceID == nil)
        #expect(!speech.canPronounce("Une phrase."))
        #expect(!speech.canPronounce("le café"))
        speech.pronounce("le café")
        #expect(speech.playbackState == .failed(.automaticFranceVoiceUnavailable))
        #expect(driver.requests.isEmpty)
        for voice in [eddy, jacques, canada] {
            speech.selectVoice(identifier: voice.id)
            speech.pronounce("Une phrase.")
            #expect(speech.voiceAvailability == .ready(voiceID: voice.id))
            #expect(driver.requests.last?.voiceID == voice.id)
        }
        driver.voices = [eddy, jacques]
        speech.refreshVoices()
        #expect(speech.selectedVoiceID == canada.id)
        #expect(speech.voiceAvailability == .selectedVoiceUnavailable(identifier: canada.id))
        speech.selectVoice(identifier: nil)
        #expect(speech.voiceAvailability == .noAutomaticFranceVoice)
        driver.voices.append(FrenchVoice(id: "new-system-id", name: "Thomas", language: "fr-FR", quality: .standard))
        speech.refreshVoices()
        #expect(speech.voiceAvailability == .ready(voiceID: "new-system-id"))
    }

    @Test func unavailablePolicyCannotUseCatalogFallbackButManualVoiceRemainsUsable() {
        let driver = FakeSpeechDriver(voices: [france, canada])
        let speech = FrenchPronunciation(automaticVoicePolicy: .unavailable, driver: driver)
        #expect(speech.automaticVoice == nil)
        #expect(speech.voiceAvailability == .automaticVoicePolicyUnavailable)
        #expect(!speech.canPronounce("le café"))
        speech.pronounce("le café")
        #expect(speech.playbackState == .failed(.automaticVoicePolicyUnavailable))
        #expect(driver.requests.isEmpty)
        speech.selectVoice(identifier: canada.id)
        speech.pronounce("le café")
        #expect(driver.requests.last?.voiceID == canada.id)
        speech.selectVoice(identifier: nil)
        #expect(speech.voiceAvailability == .automaticVoicePolicyUnavailable)
    }

    @Test func nativeRangesStayWithTheRequestAcrossReplayAndReplacement() throws {
        let driver = FakeSpeechDriver(voices: [france])
        let speech = FrenchPronunciation(driver: driver)
        let scope = UUID()
        let passage = PronunciationTarget(scope: scope)
        let secondExcerpt = PronunciationTarget(scope: scope, excerpt: 1)
        let text = "\n L’e\u{301}cole.\n\nL’e\u{301}cole. "
        speech.pronounce(text, speed: .slow, target: passage)
        let first = try #require(driver.requests.last)
        #expect(first.text == "L’e\u{301}cole.\n\nL’e\u{301}cole.")
        #expect(speech.spokenRange == nil)
        let firstWord = NSRange(location: 0, length: 8)
        let secondWord = NSRange(location: 11, length: 8)
        driver.emit(.willSpeak(firstWord), id: first.id)
        driver.emit(.started, id: first.id)
        #expect(speech.playbackState == .speaking)
        #expect(speech.spokenRange == NSRange(location: 2, length: 8))
        driver.emit(.willSpeak(secondWord), id: first.id)
        driver.emit(.willSpeak(firstWord), id: first.id)
        driver.emit(.willSpeak(NSRange(location: NSNotFound, length: Int.max)), id: first.id)
        #expect(speech.spokenRange == NSRange(location: 13, length: 8))
        #expect(speech.lastTarget == passage)

        speech.replay(speed: .normal)
        let replay = try #require(driver.requests.last)
        #expect(replay.id != first.id)
        #expect(replay.speed == .normal)
        #expect(speech.spokenRange == nil)
        #expect(speech.lastTarget == passage)
        driver.emit(.willSpeak(secondWord), id: first.id)
        #expect(speech.spokenRange == nil)
        driver.emit(.willSpeak(firstWord), id: replay.id)
        #expect(speech.spokenRange == NSRange(location: 2, length: 8))

        speech.pronounce("L’e\u{301}cole.", target: secondExcerpt)
        let direct = try #require(driver.requests.last)
        driver.emit(.cancelled, id: replay.id)
        driver.emit(.willSpeak(firstWord), id: direct.id)
        #expect(speech.lastTarget == secondExcerpt)
        #expect(speech.spokenRange == firstWord)
        driver.emit(.cancelled, id: direct.id)
        driver.emit(.willSpeak(firstWord), id: direct.id)
        #expect(speech.playbackState == .failed(.interrupted))
        #expect(speech.spokenRange == nil)

        speech.replay()
        let recovery = try #require(driver.requests.last)
        driver.emit(.willSpeak(firstWord), id: recovery.id)
        driver.emit(.finished, id: recovery.id)
        #expect(speech.spokenRange == nil)
        speech.replay()
        let stopped = try #require(driver.requests.last)
        driver.emit(.willSpeak(firstWord), id: stopped.id)
        speech.stop()
        driver.emit(.willSpeak(firstWord), id: stopped.id)
        #expect(speech.playbackState == .idle)
        #expect(speech.spokenRange == nil)
    }

    @Test func preservesFrenchCatalogOrderingButAutomaticStaysFrance() throws {
        let driver = FakeSpeechDriver(voices: [english, canada, france, premiumFrance])
        let speech = FrenchPronunciation(automaticVoicePolicy: try francePolicy, driver: driver)
        #expect(speech.availableVoices.map(\.id) == [premiumFrance.id, canada.id, france.id])
        #expect(speech.selectedVoiceID == premiumFrance.id)

        let canadianSpeech = FrenchPronunciation(preferredLocale: "FR_ca", automaticVoicePolicy: try francePolicy,
                                                driver: FakeSpeechDriver(voices: driver.voices))
        #expect(canadianSpeech.availableVoices.map(\.id) == [canada.id, premiumFrance.id, france.id])
        #expect(canadianSpeech.selectedVoiceID == premiumFrance.id)
    }

    @Test func nonFranceQualityNeverOverridesAutomaticFranceFallback() throws {
        let enhancedBelgium = FrenchVoice(id: "belgium", name: "Belgium", language: "fr-BE", quality: .enhanced)
        let driver = FakeSpeechDriver(voices: [france, enhancedBelgium, canada, english])
        let speech = FrenchPronunciation(automaticVoicePolicy: try francePolicy, driver: driver)
        #expect(speech.availableVoices.map(\.id) == [canada.id, enhancedBelgium.id, france.id])
        speech.pronounce("Bonjour")
        #expect(driver.requests.last?.voiceID == france.id)

        speech.selectVoice(identifier: france.id)
        speech.pronounce("Bonjour")
        #expect(driver.requests.last?.voiceID == france.id)
        speech.selectVoice(identifier: nil)
        #expect(speech.selectedVoiceID == france.id)

        driver.voices = [france, enhancedBelgium, english]
        speech.refreshVoices()
        speech.pronounce("Bonjour")
        #expect(driver.requests.last?.voiceID == france.id)
    }

    @Test func excludedAutomaticCatalogStillSupportsExplicitFrenchChoice() throws {
        let driver = FakeSpeechDriver(voices: [english, canada])
        let speech = FrenchPronunciation(automaticVoicePolicy: try francePolicy, driver: driver)
        speech.pronounce("Bonjour")
        #expect(speech.voiceAvailability == .noAutomaticFranceVoice)
        #expect(speech.playbackState == .failed(.automaticFranceVoiceUnavailable))
        #expect(driver.requests.isEmpty)
        speech.selectVoice(identifier: canada.id)
        speech.pronounce("Bonjour")
        #expect(driver.requests.last?.voiceID == canada.id)

        driver.voices = [english]
        speech.refreshVoices()
        #expect(speech.voiceAvailability == .selectedVoiceUnavailable(identifier: canada.id))
        #expect(speech.playbackState == .preparing)
        speech.pronounce("Bonjour")
        #expect(speech.playbackState == .failed(.voiceUnavailable(identifier: canada.id)))
        #expect(driver.requests.count == 1)
        #expect(speech.selectedVoiceID == canada.id)
        speech.selectVoice(identifier: nil)
        #expect(speech.voiceAvailability == .noFrenchVoices)
        speech.pronounce("Bonjour")
        #expect(speech.playbackState == .failed(.missingFrenchVoices))
    }

    @Test func rejectsMisleadingLanguageTagsAndInvalidPreferredLocale() {
        let misleading = FrenchVoice(id: "not-french", name: "French", language: "french", quality: .premium)
        let driver = FakeSpeechDriver(voices: [misleading, english, france])
        let speech = FrenchPronunciation(preferredLocale: "en-US", driver: driver)
        #expect(speech.availableVoices == [france])
        #expect(speech.voiceAvailability == .invalidPreferredLocale("en-US"))
        #expect(!speech.canPronounce("Bonjour"))
        speech.pronounce("Bonjour")
        #expect(speech.playbackState == .failed(.invalidFrenchLocale("en-US")))
        #expect(driver.requests.isEmpty)
    }

    @Test func retainsExplicitChoiceUntilUserRestoresAutomaticSelection() {
        let driver = FakeSpeechDriver(voices: [france, premiumFrance, canada])
        let speech = FrenchPronunciation(driver: driver)
        speech.selectVoice(identifier: canada.id)
        speech.pronounce("Bonjour")
        #expect(driver.requests.last?.voiceID == canada.id)

        driver.voices = [france, premiumFrance]
        speech.refreshVoices()
        #expect(speech.selectedVoiceID == canada.id)
        #expect(speech.voiceAvailability == .selectedVoiceUnavailable(identifier: canada.id))
        #expect(!speech.canPronounce("Bonjour"))
        speech.replay()
        #expect(speech.playbackState == .failed(.voiceUnavailable(identifier: canada.id)))
        #expect(driver.requests.count == 1)

        driver.voices.append(canada)
        speech.refreshVoices()
        #expect(speech.voiceAvailability == .ready(voiceID: canada.id))
        #expect(speech.selectedVoiceID == canada.id)
        driver.voices.removeAll { $0.id == canada.id }
        speech.selectVoice(identifier: nil)
        #expect(speech.voiceAvailability == .ready(voiceID: premiumFrance.id))
        speech.pronounce("Bonjour", speed: .verySlow)
        #expect(driver.requests.last?.voiceID == premiumFrance.id)
        #expect(driver.requests.last?.speed == .verySlow)
    }

    @Test func refusesExplicitNonFrenchVoiceAndRecoversAfterInstall() {
        let driver = FakeSpeechDriver(voices: [english])
        let speech = FrenchPronunciation(driver: driver)
        #expect(speech.voiceAvailability == .noFrenchVoices)
        #expect(speech.playbackState == .idle)
        driver.voices.append(france)
        speech.refreshVoices()
        #expect(speech.voiceAvailability == .ready(voiceID: france.id))
        speech.selectVoice(identifier: english.id)
        #expect(speech.voiceAvailability == .selectedVoiceUnavailable(identifier: english.id))
        speech.pronounce("Bonjour")
        #expect(driver.requests.isEmpty)
    }

    @Test func replacementStopAndTerminalEventsRejectStaleCallbacks() throws {
        let driver = FakeSpeechDriver(voices: [france])
        let speech = FrenchPronunciation(driver: driver)
        speech.pronounce("Un mot")
        let first = try #require(driver.requests.last?.id)
        #expect(speech.playbackState == .preparing)
        driver.emit(.started, id: first)
        #expect(speech.playbackState == .speaking)

        speech.pronounce("Un exemple.")
        let second = try #require(driver.requests.last?.id)
        #expect(first != second)
        for event: SpeechEvent in [.started, .finished, .cancelled] {
            driver.emit(event, id: first)
            #expect(speech.playbackState == .preparing)
        }
        driver.emit(.started, id: second)
        #expect(speech.playbackState == .speaking)
        driver.emit(.finished, id: second)
        #expect(speech.playbackState == .idle)
        driver.emit(.started, id: second)
        #expect(speech.playbackState == .idle)

        speech.replay()
        let third = try #require(driver.requests.last?.id)
        speech.stop()
        for event: SpeechEvent in [.started, .finished, .cancelled] {
            driver.emit(event, id: third)
            #expect(speech.playbackState == .idle)
        }
    }

    @Test func synchronousStopCancellationCannotOverwriteReplacementState() {
        let driver = FakeSpeechDriver(voices: [france])
        driver.cancelSynchronouslyOnStop = true
        let speech = FrenchPronunciation(driver: driver)
        speech.pronounce("Premier")
        speech.pronounce("Deuxième")
        #expect(speech.playbackState == .preparing)
        speech.stop()
        #expect(speech.playbackState == .idle)
    }

    @Test func unexpectedCancellationReportsFailureAndReplayRecovers() throws {
        let driver = FakeSpeechDriver(voices: [france])
        let speech = FrenchPronunciation(driver: driver)
        speech.pronounce("Une phrase.", speed: .slow)
        let id = try #require(driver.requests.last?.id)
        driver.emit(.cancelled, id: id)
        #expect(speech.playbackState == .failed(.interrupted))
        driver.emit(.finished, id: id)
        #expect(speech.playbackState == .failed(.interrupted))
        speech.replay()
        #expect(speech.playbackState == .preparing)
        #expect(driver.requests.last?.speed == .slow)
    }

    @Test func emptyInputDoesNotEraseReplayAndReplayUsesNewVoice() {
        let driver = FakeSpeechDriver(voices: [france, canada])
        let speech = FrenchPronunciation(driver: driver)
        speech.replay()
        #expect(speech.playbackState == .failed(.nothingToReplay))
        speech.pronounce(" \nUne première phrase.\nUne deuxième phrase. \n", speed: .slow)
        speech.pronounce(" \n\t")
        #expect(speech.playbackState == .failed(.emptyText))
        #expect(driver.requests.count == 1)
        speech.selectVoice(identifier: canada.id)
        speech.replay()
        #expect(driver.requests.last?.text == "Une première phrase.\nUne deuxième phrase.")
        #expect(driver.requests.last?.speed == .slow)
        #expect(driver.requests.last?.voiceID == canada.id)
        #expect(speech.playbackState == .preparing)
    }

    @Test func voiceDisappearingBetweenCatalogAndSpeakReportsError() {
        let driver = FakeSpeechDriver(voices: [france])
        driver.speakError = .voiceUnavailable(identifier: france.id)
        let speech = FrenchPronunciation(driver: driver)
        speech.pronounce("Bonjour", speed: .verySlow)
        #expect(speech.playbackState == .failed(.voiceUnavailable(identifier: france.id)))
        #expect(speech.voiceAvailability == .ready(voiceID: france.id))
        #expect(speech.canPronounce("Bonjour"))
        speech.refreshVoices()
        #expect(speech.playbackState == .failed(.voiceUnavailable(identifier: france.id)))
        driver.speakError = nil
        speech.replay()
        #expect(speech.playbackState == .preparing)
    }

    @Test func voiceRefreshDoesNotResetActivePlayback() throws {
        let driver = FakeSpeechDriver(voices: [france])
        let speech = FrenchPronunciation(driver: driver)
        speech.pronounce("Bonjour")
        let id = try #require(driver.requests.last?.id)
        driver.emit(.started, id: id)
        driver.voices.append(premiumFrance)
        speech.refreshVoices()
        #expect(speech.playbackState == .speaking)
        driver.emit(.finished, id: id)
        #expect(speech.playbackState == .idle)
    }

    @Test(arguments: PronunciationSpeed.allCases)
    func selectedSpeedReachesDriverAndNewNativeUtterance(speed: PronunciationSpeed) {
        let driver = FakeSpeechDriver(voices: [france])
        let speech = FrenchPronunciation(driver: driver)
        speech.pronounce("Bonjour", speed: speed)
        #expect(driver.requests.last?.speed == speed)
        #expect(speech.lastSpeed == speed)

        let utterance = NativeSpeechDriver.makeUtterance(text: "Bonjour", speed: speed)
        let expected = min(
            AVSpeechUtteranceMaximumSpeechRate,
            max(AVSpeechUtteranceMinimumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * Float(speed.rawValue))
        )
        #expect(abs(utterance.rate - expected) < 0.0001)
        #expect(utterance.rate >= AVSpeechUtteranceMinimumSpeechRate)
        #expect(utterance.rate <= AVSpeechUtteranceMaximumSpeechRate)
        if speed == .normal {
            #expect(utterance.rate == AVSpeechUtteranceDefaultSpeechRate)
        } else if speed.rawValue < 1 {
            #expect(utterance.rate < AVSpeechUtteranceDefaultSpeechRate)
        } else {
            #expect(utterance.rate > AVSpeechUtteranceDefaultSpeechRate)
        }
    }

    @Test(arguments: [
        ("com.apple.voice.compact.fr-FR.Thomas", true),
        ("com.apple.voice.enhanced.fr-FR.Thomas", false),
        ("com.apple.voice.compact.fr-FR.Amelie", false),
    ])
    func playbackVolumeOnlyTrimsMacCompactThomas(resolvedVoiceID: String, isCompactThomas: Bool) {
        let stock = NativeSpeechDriver.makeUtterance(text: "bonjour", speed: .slow)
        let utterance = NativeSpeechDriver.makeUtterance(text: "bonjour", speed: .slow)
        NativeSpeechDriver.applyPlaybackVolume(to: utterance, resolvedVoiceID: resolvedVoiceID)

        #if os(macOS)
        #expect(utterance.volume == (isCompactThomas ? 0.70 : stock.volume))
        #else
        #expect(utterance.volume == stock.volume)
        #endif
        #expect(utterance.rate == stock.rate)
        #expect(utterance.pitchMultiplier == stock.pitchMultiplier)
        #expect(utterance.preUtteranceDelay == stock.preUtteranceDelay)
        #expect(utterance.postUtteranceDelay == stock.postUtteranceDelay)
    }

    @Test func replayOverrideCreatesNewRequestAndPreservesExistingUtteranceRate() throws {
        let driver = FakeSpeechDriver(voices: [france])
        let speech = FrenchPronunciation(driver: driver)
        speech.replay(speed: .fast)
        #expect(speech.playbackState == .failed(.nothingToReplay))
        speech.pronounce("Une phrase.", speed: .slow)
        let firstID = try #require(driver.requests.last?.id)
        driver.emit(.started, id: firstID)
        let firstUtterance = NativeSpeechDriver.makeUtterance(text: "Une phrase.", speed: .slow)
        let originalRate = firstUtterance.rate

        let selectedSpeed: PronunciationSpeed = .fast
        #expect(driver.requests.count == 1)
        #expect(speech.playbackState == .speaking)
        speech.replay(speed: selectedSpeed)
        #expect(driver.requests.last?.id != firstID)
        #expect(driver.requests.last?.text == "Une phrase.")
        #expect(driver.requests.last?.speed == .fast)
        #expect(speech.lastSpeed == .fast)
        #expect(firstUtterance.rate == originalRate)
        driver.emit(.cancelled, id: firstID)
        #expect(speech.playbackState == .preparing)
        speech.replay()
        #expect(driver.requests.last?.speed == .fast)
    }
}

@MainActor
private final class FakeSpeechDriver: SpeechDriver {
    struct Request {
        let id: UUID
        let text: String
        let voiceID: String
        let speed: PronunciationSpeed
    }

    var onEvent: (@MainActor (UUID, SpeechEvent) -> Void)?
    var voices: [FrenchVoice]
    var requests: [Request] = []
    var speakError: PronunciationError?
    var cancelSynchronouslyOnStop = false
    private var activeID: UUID?

    init(voices: [FrenchVoice]) {
        self.voices = voices
    }

    func installedVoices() -> [FrenchVoice] { voices }

    func speak(text: String, voiceID: String, speed: PronunciationSpeed, requestID: UUID) throws(PronunciationError) {
        if let speakError { throw speakError }
        requests.append(Request(id: requestID, text: text, voiceID: voiceID, speed: speed))
        activeID = requestID
    }

    func stop() {
        let id = activeID
        activeID = nil
        if cancelSynchronouslyOnStop, let id { onEvent?(id, .cancelled) }
    }

    func emit(_ event: SpeechEvent, id: UUID) {
        onEvent?(id, event)
    }
}
