enum WelcomeCatReveal {
    private static let firstLetter = Duration.milliseconds(90)
    private static let letterSpacing = Duration.milliseconds(180)
    private static let letterFade = Duration.milliseconds(145)
    private static let earsStart = firstLetter + letterSpacing * 5 + letterFade + .milliseconds(275)
    private static let earsPeak = Duration.milliseconds(270)
    private static let earsDuration = Duration.milliseconds(470)
    private static let settledAt = earsStart + earsDuration
    private static let handoffAt = settledAt + .milliseconds(600)
    private static let handoffFade = Duration.milliseconds(150)
    static let duration = handoffAt + handoffFade

    struct Pose: Equatable {
        let opacity: Double
        var scale: Double = 1
    }

    struct Frame {
        let elapsed: Duration
        static let settled = Self(elapsed: settledAt)

        var artworkOpacity: Double { 1 - ease(elapsed - handoffAt, over: handoffFade) }

        func pose(for phase: Phase) -> Pose {
            switch phase {
            case .base:
                return Pose(opacity: 1)
            case .ears:
                let age = elapsed - earsStart
                let opacity = ease(age, over: .milliseconds(250))
                let scale = age <= earsPeak
                    ? 0.76 + 0.36 * ease(age, over: earsPeak)
                    : 1 + 0.12 * (1 - ease(age - earsPeak, over: earsDuration - earsPeak))
                return Pose(opacity: opacity, scale: scale)
            default:
                let start = firstLetter + letterSpacing * (phase.rawValue - 1)
                return Pose(opacity: ease(elapsed - start, over: letterFade))
            }
        }

        private func ease(_ offset: Duration, over span: Duration) -> Double {
            let t = min(1, max(0, offset / span))
            return t * t * (3 - 2 * t)
        }
    }

    enum Phase: Int, CaseIterable {
        case base, f, r, n, cedilla, i, s, ears

        var assets: [String] {
            switch self {
            case .base: ["WelcomeCatBase"]
            case .f: ["WelcomeCatF"]
            case .r: ["WelcomeCatR"]
            case .n: ["WelcomeCatN"]
            case .cedilla: ["WelcomeCatCedilla"]
            case .i: ["WelcomeCatI"]
            case .s: ["WelcomeCatS"]
            case .ears: ["WelcomeCatLeftEar", "WelcomeCatRightEar"]
            }
        }
    }
}

@MainActor
final class LaunchIntroClaim {
    private var claimed = false

    func claim() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

struct LaunchIntroPresentation {
    private enum State {
        case waitingForFrame, running(ContinuousClock.Instant), finished
    }
    private var state = State.waitingForFrame

    var isWaitingForFrame: Bool {
        if case .waitingForFrame = state { return true }
        return false
    }

    var deadline: ContinuousClock.Instant? {
        guard case .running(let start) = state else { return nil }
        return start.advanced(by: WelcomeCatReveal.duration)
    }

    func frame(at now: ContinuousClock.Instant, animated: Bool) -> WelcomeCatReveal.Frame {
        guard animated else { return .settled }
        switch state {
        case .running(let start): return .init(elapsed: start.duration(to: now))
        case .waitingForFrame: return .init(elapsed: .zero)
        case .finished: return .init(elapsed: WelcomeCatReveal.duration)
        }
    }

    mutating func activeFramePassed(at now: ContinuousClock.Instant, animated: Bool) -> Bool {
        guard isWaitingForFrame else { return false }
        guard animated else { return finish() }
        state = .running(now)
        return false
    }

    mutating func complete(at now: ContinuousClock.Instant) -> Bool {
        guard let deadline, now >= deadline else { return false }
        return finish()
    }

    mutating func finish() -> Bool {
        if case .finished = state { return false }
        state = .finished
        return true
    }
}
