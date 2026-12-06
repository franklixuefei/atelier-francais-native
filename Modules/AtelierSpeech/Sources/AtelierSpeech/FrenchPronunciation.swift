import Foundation
import Observation

/// On-device French speech for a word, example sentence, or complete passage.
@MainActor
@Observable
public final class FrenchPronunciation {
    public private(set) var availableVoices: [FrenchVoice] = []
    public private(set) var selectedVoiceID: String?
    public private(set) var playbackState: PronunciationState = .idle
    public private(set) var lastText: String?
    public private(set) var lastSpeed: PronunciationSpeed = .normal
    public private(set) var playbackSource: PronunciationSource?

    public static let recordingCredits = """
    Human recordings: Nicolas Vion (2006–2007), Base Audio Libre de Mots Français \
    (fra-balm-voc), Shtooka Project. Source: http://shtooka.net/audio-base/fra/
    Licensed under CC BY 2.0 FR: https://creativecommons.org/licenses/by/2.0/fr/
    Edits: FLAC converted to 64 kb/s mono MP3; leading and trailing silence trimmed; \
    level normalized. No endorsement implied.
    """

    public let preferredLocale: String
    @ObservationIgnored private let driver: any SpeechDriver
    @ObservationIgnored private let recordingDriver: any RecordingDriver
    @ObservationIgnored private var userVoiceID: String?
    @ObservationIgnored private var activeRequestID: UUID?

    public convenience init(preferredLocale: String = "fr-FR") {
        self.init(preferredLocale: preferredLocale, driver: NativeSpeechDriver())
    }

    init(
        preferredLocale: String = "fr-FR",
        driver: any SpeechDriver,
        recordingDriver: any RecordingDriver = NativeRecordingDriver()
    ) {
        self.preferredLocale = preferredLocale
        self.driver = driver
        self.recordingDriver = recordingDriver
        driver.onEvent = { [weak self] id, event in
            self?.receive(event, requestID: id)
        }
        recordingDriver.onEvent = { [weak self] id, event in
            self?.receive(event, requestID: id)
        }
        refreshVoices()
    }

    /// Re-read the installed catalog after returning from device voice settings.
    /// An explicit selection is never silently replaced by another voice.
    public func refreshVoices() {
        availableVoices = FrenchVoiceSelection.installed(
            driver.installedVoices(), preferredLocale: preferredLocale
        )
        let error = resolveVoice()
        if activeRequestID != nil, playbackSource == .humanRecording { return }
        if let error {
            fail(error)
        } else if case .failed = playbackState {
            playbackState = .idle
        }
    }

    /// Exact written-prompt routing; articles, accents, case, and spacing are significant.
    public func source(for text: String) -> PronunciationSource {
        Recording.matching(text) == nil ? .deviceVoice : .humanRecording
    }

    /// Pass nil to resume automatic quality-first selection, with locale as a tie-break.
    /// The host may persist the chosen identifier and restore it with this method.
    public func selectVoice(identifier: String?) {
        stop()
        userVoiceID = identifier
        refreshVoices()
    }

    /// Replaces any active pronunciation; errors are observable in playbackState.
    public func pronounce(_ text: String, speed: PronunciationSpeed = .normal) {
        stop()
        playbackSource = source(for: text)
        let spokenText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spokenText.isEmpty else {
            fail(.emptyText)
            return
        }
        let recording = Recording.matching(text)
        if recording == nil {
            refreshVoices()
            guard selectedVoiceID != nil, !isFailed else { return }
        }

        lastText = text
        lastSpeed = speed
        let requestID = UUID()
        activeRequestID = requestID
        playbackState = .preparing
        do {
            if let recording {
                try recordingDriver.play(recording, speed: speed, requestID: requestID)
            } else if let voiceID = selectedVoiceID {
                try driver.speak(text: spokenText, voiceID: voiceID, speed: speed, requestID: requestID)
            }
        } catch {
            fail(error)
        }
    }

    /// Uses the last accepted text/speed and the currently selected voice.
    public func replay() {
        replay(speed: lastSpeed)
    }

    /// Starts a new replay at the requested speed; does not modify an existing utterance.
    public func replay(speed: PronunciationSpeed) {
        guard let lastText else {
            fail(.nothingToReplay)
            return
        }
        pronounce(lastText, speed: speed)
    }

    public func stop() {
        activeRequestID = nil
        driver.stop()
        recordingDriver.stop()
        playbackState = .idle
    }

    private var isFailed: Bool {
        if case .failed = playbackState { return true }
        return false
    }

    private func resolveVoice() -> PronunciationError? {
        selectedVoiceID = userVoiceID
        guard FrenchVoiceSelection.isFrench(preferredLocale) else {
            return .invalidFrenchLocale(preferredLocale)
        }
        guard !availableVoices.isEmpty else { return .missingFrenchVoices }
        if let userVoiceID {
            guard availableVoices.contains(where: { $0.id == userVoiceID }) else {
                return .voiceUnavailable(identifier: userVoiceID)
            }
        } else {
            selectedVoiceID = availableVoices.first?.id
        }
        return nil
    }

    private func receive(_ event: SpeechEvent, requestID: UUID) {
        guard activeRequestID == requestID else { return }
        switch event {
        case .started:
            playbackState = .speaking
        case .finished:
            activeRequestID = nil
            playbackState = .idle
        case .cancelled:
            if playbackSource == .humanRecording, let lastText {
                fail(.recordingUnavailable(prompt: lastText))
            } else {
                fail(.interrupted)
            }
        }
    }

    private func fail(_ error: PronunciationError) {
        activeRequestID = nil
        driver.stop()
        recordingDriver.stop()
        playbackState = .failed(error)
    }
}
