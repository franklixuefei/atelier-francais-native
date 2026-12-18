import AtelierSpeech
import Foundation
import Observation
#if os(iOS)
import AVFAudio
#endif

@MainActor
@Observable
final class SpeechPlaybackPreparation {
    enum RateFeedback: Equatable {
        case preparing(PronunciationSpeed)
        case playing(PronunciationSpeed)
    }

    struct Owner {
        let control: UUID
        let scope: UUID?
    }

    struct Command {
        enum Action { case listen, replay }
        let action: Action
        let text: String
        let target: PronunciationTarget?
        let control: UUID
        let profile: UUID
    }

    private struct Request {
        let id = UUID()
        let owner: Owner
        var speed: PronunciationSpeedChoice
        let ready: @MainActor (PronunciationSpeedChoice) -> Void
        let failed: @MainActor (Error) -> Void
    }

    private let prepare: @MainActor () async throws -> Void
    private var pending: Request?
    @ObservationIgnored private var worker: Task<Void, Never>?

    init(prepare: @escaping @MainActor () async throws -> Void) {
        self.prepare = prepare
    }

    var pendingOwner: Owner? { pending?.owner }
    var pendingUsesRequestedSpeed: Bool {
        if case .requested? = pending?.speed { return true }
        return false
    }

    func matchesLast(_ command: Command, in store: StudyStore, using speech: FrenchPronunciation) -> Bool {
        command.profile == store.generation &&
            speech.lastTarget == command.target &&
            speech.lastText?.utf8.elementsEqual(command.text.utf8) == true &&
            speech.playbackSource == speech.source(for: command.text)
    }

    func rateFeedback(for command: Command, narrating passage: PronunciationTarget? = nil,
                      in store: StudyStore, using speech: FrenchPronunciation) -> RateFeedback? {
        guard command.profile == store.generation else { return nil }
        if let pending, pending.owner.control == command.control {
            return .preparing(pending.speed.value)
        }
        guard matchesLast(command, in: store, using: speech) ||
                passage.map({ speech.lastTarget == $0 }) == true else { return nil }
        switch speech.playbackState {
        case .preparing: return .preparing(speech.lastSpeed)
        case .speaking: return .playing(speech.lastSpeed)
        case .idle, .failed: return nil
        }
    }

    func lockedDeviceRate(using speech: FrenchPronunciation) -> PronunciationSpeed? {
        guard speech.playbackSource == .deviceVoice, !speech.canChangePlaybackSpeed else { return nil }
        return speech.lastSpeed
    }

    @discardableResult
    func play(_ command: Command, speed: PronunciationSpeedChoice, in store: StudyStore, using speech: FrenchPronunciation,
              afterActivationIf foreground: (@MainActor () -> Bool)? = nil) -> Task<Void, Never>? {
        guard command.profile == store.generation else { return nil }
        if command.action == .replay, !matchesLast(command, in: store, using: speech) { return nil }
        let play: @MainActor (PronunciationSpeedChoice) -> Void = { [weak self, weak store] choice in
            guard let self, let store, command.profile == store.generation else { return }
            switch command.action {
            case .listen: speech.pronounce(command.text, speedChoice: choice, target: command.target)
            case .replay:
                guard matchesLast(command, in: store, using: speech) else { return }
                speech.replay(speedChoice: choice)
            }
        }
        guard let foreground else {
            play(speed)
            return nil
        }
        return submit(owner: .init(control: command.control, scope: command.target?.scope), speed: speed) { speed in
            guard foreground() else { return }
            play(speed)
        } failed: { [weak store] error in
            guard foreground(), let store, command.profile == store.generation else { return }
            store.error = store.t("Audio output could not start. ", "音频输出无法启动。") + error.localizedDescription
        }
    }

    @discardableResult
    func submit(owner: Owner, speed: PronunciationSpeedChoice, ready: @escaping @MainActor (PronunciationSpeedChoice) -> Void,
                failed: @escaping @MainActor (Error) -> Void) -> Task<Void, Never> {
        pending = Request(owner: owner, speed: speed, ready: ready, failed: failed)
        if let worker { return worker }
        let worker = Task { await drain() }
        self.worker = worker
        return worker
    }

    func updatePendingRequestedSpeed(_ speed: PronunciationSpeed) {
        guard pendingUsesRequestedSpeed else { return }
        pending?.speed = .requested(speed)
    }

    @discardableResult
    func selectRequestedSpeed(_ speed: PronunciationSpeed, in store: StudyStore, speech: FrenchPronunciation) -> Bool {
        guard speech.canChangePlaybackSpeed, store.setRequestedSpeed(speed) else { return false }
        if pendingOwner != nil {
            updatePendingRequestedSpeed(speed)
            speech.updateRecordingSpeed(speed)
        } else {
            speech.updateRequestedPlaybackSpeed(speed)
        }
        return true
    }

    func cancel() { pending = nil }

    func cancel(control: UUID) {
        if pendingOwner?.control == control { cancel() }
    }

    func cancel(scope: UUID) {
        if pendingOwner?.scope == scope { cancel() }
    }

    func stop(_ speech: FrenchPronunciation) {
        cancel()
        speech.stop()
    }

    func profileChanged(_ speech: FrenchPronunciation) {
        cancel()
        speech.stopAndClearHistory()
    }

    private func drain() async {
        defer { worker = nil }
        while let request = pending {
            let result: Result<Void, Error>
            do {
                try await prepare()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            // Keep activation serialized even if the system operation outlives its playback request.
            guard let current = pending, current.id == request.id else { continue }
            pending = nil
            switch result {
            case .success: current.ready(current.speed)
            case .failure(let error): current.failed(error)
            }
        }
    }
}

#if os(iOS)
enum AppSpeechAudioSession {
    private static let queue = DispatchQueue(label: "AtelierFrancais.speech-audio-session", qos: .userInitiated)

    private struct NotActivated: LocalizedError {
        var errorDescription: String? { "The audio session did not activate." }
    }

    static func prepare() async throws {
        let session = AVAudioSession.sharedInstance()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
                    if #unavailable(iOS 27.0) { try session.setActive(true) }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        if #available(iOS 27.0, *) {
            guard try await session.activate(options: []) else { throw NotActivated() }
        }
    }

    static var interruptionNotification: Notification.Name {
        if #available(iOS 27.0, *) { return AVAudioSession.didBecomeInactiveNotification }
        return AVAudioSession.interruptionNotification
    }
}
#endif
