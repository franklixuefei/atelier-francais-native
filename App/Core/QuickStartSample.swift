enum QuickStartSample: Int {
    case first, next

    enum Transition: Equatable {
        case immediate, crossfade
    }

    var prompt: String { self == .first ? "bonjour" : "le prénom" }
    var reviewed: Int { rawValue }
    var cardNumber: Int { reviewed + 1 }

    mutating func review(reduceMotion: Bool) -> Transition? {
        guard self == .first else { return nil }
        self = .next
        return reduceMotion ? .immediate : .crossfade
    }
}
