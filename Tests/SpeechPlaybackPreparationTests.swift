import AtelierSpeech
import Foundation
import XCTest
@testable import AtelierCore

final class SpeechPlaybackPreparationTests: XCTestCase {
    @MainActor func testHeldListenUsesLatestLocalChoiceAndIgnoresReplicaMerge() async throws {
        let suite = "AtelierPendingSpeed-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = StudyStore(directory: directory, defaults: defaults)
        let gate = PreparationGate()
        var starts = gate.starts.makeAsyncIterator()
        let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
        var applied: [PronunciationSpeedChoice] = []
        let drain = preparation.submit(owner: makeOwner(), speed: .requested(store.requestedSpeed)) { choice in
            applied.append(choice)
        } failed: { _ in
            XCTFail("Preparation should succeed")
        }
        _ = await starts.next()
        XCTAssertTrue(preparation.pendingUsesRequestedSpeed)
        XCTAssertTrue(store.setRequestedSpeed(.slow))
        preparation.updatePendingRequestedSpeed(.slow)
        XCTAssertTrue(store.setRequestedSpeed(.fast))
        preparation.updatePendingRequestedSpeed(.fast)
        var remote = store.replica
        XCTAssertNoThrow(try remote.set("pref/rate", PronunciationSpeed.veryFast.rawValue, device: "test-remote",
                                       now: Date().addingTimeInterval(60)))
        XCTAssertNoThrow(try store.merge(remote, expectedGeneration: store.generation))
        XCTAssertEqual(store.requestedSpeed, .veryFast)
        XCTAssertEqual(gate.attempts, 1)
        XCTAssertEqual(applied, [])
        gate.complete(.success(()))
        await drain.value
        XCTAssertEqual(applied, [.requested(.fast)])
        XCTAssertFalse(preparation.pendingUsesRequestedSpeed)
    }

    @MainActor func testHeldSlowerKeepsOneShotSpeedWhenPickerChanges() async {
        let gate = PreparationGate()
        var starts = gate.starts.makeAsyncIterator()
        let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
        var applied: [PronunciationSpeedChoice] = []
        let drain = preparation.submit(owner: makeOwner(), speed: .oneShot(.slow)) { choice in
            applied.append(choice)
        } failed: { _ in
            XCTFail("Preparation should succeed")
        }
        _ = await starts.next()
        XCTAssertFalse(preparation.pendingUsesRequestedSpeed)
        preparation.updatePendingRequestedSpeed(.fast)
        gate.complete(.success(()))
        await drain.value
        XCTAssertEqual(applied, [.oneShot(.slow)])
    }

    @MainActor func testRapidReplacementSerializesPreparationAndOnlyStartsLatestRequest() async {
        let gate = PreparationGate()
        var starts = gate.starts.makeAsyncIterator()
        let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
        var events: [String] = []
        var latestSpeed: PronunciationSpeed?
        let owner = makeOwner()
        let drain = preparation.submit(owner: owner, speed: .requested(.normal)) { _ in
            events.append("obsolete start")
        } failed: { _ in
            events.append("obsolete error")
        }
        _ = await starts.next()
        preparation.updatePendingRequestedSpeed(.veryFast)

        preparation.submit(owner: makeOwner(), speed: .requested(.fast)) { _ in
            events.append("intermediate start")
        } failed: { _ in
            events.append("intermediate error")
        }
        preparation.submit(owner: owner, speed: .requested(.slow)) { speed in
            latestSpeed = speed.value
            events.append("latest start")
        } failed: { _ in
            events.append("latest error")
        }
        XCTAssertEqual(gate.attempts, 1)
        gate.complete(.failure(TestError.activation))
        _ = await starts.next()
        XCTAssertEqual(gate.attempts, 2)
        XCTAssertEqual(events, [])

        gate.complete(.success(()))
        await drain.value
        XCTAssertEqual(events, ["latest start"])
        XCTAssertEqual(latestSpeed, .slow)
        XCTAssertNil(preparation.pendingOwner)
    }

    @MainActor func testControlExitScopeChangeAndStopDiscardAnInFlightResult() async {
        let gate = PreparationGate()
        var starts = gate.starts.makeAsyncIterator()
        let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
        let scope = UUID()
        let owner = SpeechPlaybackPreparation.Owner(control: UUID(), scope: scope)
        let cancellations: [() -> Void] = [
            { preparation.cancel(control: owner.control) },
            { preparation.cancel(scope: scope) },
            { preparation.cancel() },
        ]

        for (index, cancel) in cancellations.enumerated() {
            let drain = preparation.submit(owner: owner, speed: .requested(.normal)) { _ in
                XCTFail("Cancelled preparation must not start playback")
            } failed: { _ in
                XCTFail("Cancelled preparation must not present an error")
            }
            _ = await starts.next()
            preparation.cancel(control: UUID())
            preparation.cancel(scope: UUID())
            XCTAssertNotNil(preparation.pendingOwner)
            preparation.updatePendingRequestedSpeed(.fast)
            cancel()
            preparation.updatePendingRequestedSpeed(.veryFast)
            XCTAssertNil(preparation.pendingOwner)
            gate.complete(index == 1 ? .failure(TestError.activation) : .success(()))
            await drain.value
        }
        XCTAssertEqual(gate.attempts, cancellations.count)
    }

    @MainActor func testCurrentFailureIsReportedAndNextRequestCanRetry() async {
        let gate = PreparationGate()
        var starts = gate.starts.makeAsyncIterator()
        let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
        let owner = makeOwner()
        var error: TestError?
        let failed = preparation.submit(owner: owner, speed: .requested(.normal)) { _ in
            XCTFail("Failed preparation must not start playback")
        } failed: {
            error = $0 as? TestError
        }
        _ = await starts.next()
        preparation.updatePendingRequestedSpeed(.fast)
        gate.complete(.failure(TestError.activation))
        await failed.value
        XCTAssertEqual(error, .activation)
        XCTAssertNil(preparation.pendingOwner)

        var played: PronunciationSpeed?
        let retry = preparation.submit(owner: owner, speed: .requested(.normal)) { speed in
            played = speed.value
        } failed: { _ in
            XCTFail("Successful preparation must not present an error")
        }
        _ = await starts.next()
        XCTAssertNil(played)
        gate.complete(.success(()))
        await retry.value
        XCTAssertEqual(played, .normal)
    }

    private func makeOwner() -> SpeechPlaybackPreparation.Owner {
        .init(control: UUID(), scope: UUID())
    }

    private enum TestError: Error {
        case activation
    }
}

@MainActor
private final class PreparationGate {
    let starts: AsyncStream<Void>
    private let started: AsyncStream<Void>.Continuation
    private var inFlight: [CheckedContinuation<Void, Error>] = []
    private(set) var attempts = 0

    init() {
        (starts, started) = AsyncStream.makeStream()
    }

    func prepare() async throws {
        try await withCheckedThrowingContinuation {
            XCTAssertTrue(inFlight.isEmpty, "Audio preparation must not overlap")
            inFlight.append($0)
            attempts += 1
            started.yield(())
        }
    }

    func complete(_ result: Result<Void, Error>) {
        inFlight.removeFirst().resume(with: result)
    }
}
