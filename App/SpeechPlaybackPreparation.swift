import AtelierSpeech
import Foundation
import Observation
#if os(iOS)
import AVFAudio
#endif

@MainActor
@Observable
final class SpeechPlaybackPreparation {
    struct Owner {
        let control: UUID
        let scope: UUID?
    }

    private struct Request {
        let id = UUID()
        let owner: Owner
        let ready: @MainActor () -> Void
        let failed: @MainActor (Error) -> Void
    }

    private let prepare: @MainActor () async throws -> Void
    private var pending: Request?
    @ObservationIgnored private var worker: Task<Void, Never>?

    init(prepare: @escaping @MainActor () async throws -> Void) {
        self.prepare = prepare
    }

    var pendingOwner: Owner? { pending?.owner }

    @discardableResult
    func submit(owner: Owner, ready: @escaping @MainActor () -> Void,
                failed: @escaping @MainActor (Error) -> Void) -> Task<Void, Never> {
        pending = Request(owner: owner, ready: ready, failed: failed)
        if let worker { return worker }
        let worker = Task { await drain() }
        self.worker = worker
        return worker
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
            guard pending?.id == request.id else { continue }
            pending = nil
            switch result {
            case .success: request.ready()
            case .failure(let error): request.failed(error)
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
