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

    public let preferredLocale: String
    @ObservationIgnored private let driver: any SpeechDriver
    @ObservationIgnored private var userVoiceID: String?
    @ObservationIgnored private var activeRequestID: UUID?

    public convenience init(preferredLocale: String = "fr-FR") {
        self.init(preferredLocale: preferredLocale, driver: NativeSpeechDriver())
    }

    init(preferredLocale: String = "fr-FR", driver: any SpeechDriver) {
        self.preferredLocale = preferredLocale
        self.driver = driver
        driver.onEvent = { [weak self] id, event in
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
        if let error = resolveVoice() {
            fail(error)
        } else if case .failed = playbackState {
            playbackState = .idle
        }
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
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            fail(.emptyText)
            return
        }
        refreshVoices()
        guard let voiceID = selectedVoiceID, !isFailed else { return }

        lastText = text
        lastSpeed = speed
        let requestID = UUID()
        activeRequestID = requestID
        playbackState = .preparing
        do {
            try driver.speak(text: text, voiceID: voiceID, speed: speed, requestID: requestID)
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
            fail(.interrupted)
        }
    }

    private func fail(_ error: PronunciationError) {
        activeRequestID = nil
        driver.stop()
        playbackState = .failed(error)
    }
}
