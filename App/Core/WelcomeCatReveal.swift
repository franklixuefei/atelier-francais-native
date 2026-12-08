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
        case waitingForFrame, ready, running(ContinuousClock.Instant), finished
    }
    private var state = State.waitingForFrame

    var started: Bool {
        if case .running = state { return true }
        return false
    }

    func frame(at now: ContinuousClock.Instant, animated: Bool) -> WelcomeCatReveal.Frame {
        guard animated else { return .settled }
        switch state {
        case .running(let start): return .init(elapsed: start.duration(to: now))
        case .waitingForFrame, .ready: return .init(elapsed: .zero)
        case .finished: return .init(elapsed: WelcomeCatReveal.duration)
        }
    }

    // Returns true only for the tick that hands off to the guide or study.
    mutating func displayTick(at now: ContinuousClock.Instant, active: Bool, animated: Bool) -> Bool {
        guard active else { return false }
        switch state {
        case .waitingForFrame: state = .ready
        case .ready:
            guard animated else { return finish() }
            state = .running(now)
        case .running(let start):
            if !animated || start.duration(to: now) >= WelcomeCatReveal.duration { return finish() }
        case .finished: break
        }
        return false
    }

    mutating func finish() -> Bool {
        if case .finished = state { return false }
        state = .finished
        return true
    }
}
