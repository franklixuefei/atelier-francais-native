import Foundation

public struct FrenchVoice: Identifiable, Equatable, Sendable {
    public enum Quality: Int, Comparable, Sendable {
        case standard
        case enhanced
        case premium

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public let id: String
    public let name: String
    public let language: String
    public let quality: Quality

    public init(id: String, name: String, language: String, quality: Quality) {
        self.id = id
        self.name = name
        self.language = language
        self.quality = quality
    }
}

enum FrenchVoiceSelection {
    static func automatic(_ voices: [FrenchVoice]) -> FrenchVoice? {
        let france = installed(voices, preferredLocale: "fr-FR").filter {
            normalizedLocale($0.language) == "fr-fr" && !named($0, "Eddy") && !named($0, "Jacques")
        }
        return france.first { named($0, "Thomas") } ?? france.first
    }

    private static func named(_ voice: FrenchVoice, _ name: String) -> Bool {
        voice.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(name) == .orderedSame
    }

    static func normalizedLocale(_ language: String) -> String {
        language.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    static func isFrench(_ language: String) -> Bool {
        normalizedLocale(language).split(separator: "-").first == "fr"
    }

    static func installed(_ voices: [FrenchVoice], preferredLocale: String) -> [FrenchVoice] {
        let locale = normalizedLocale(preferredLocale)
        return voices.filter { isFrench($0.language) }.sorted { lhs, rhs in
            if lhs.quality != rhs.quality { return lhs.quality > rhs.quality }
            let lhsMatches = normalizedLocale(lhs.language) == locale
            let rhsMatches = normalizedLocale(rhs.language) == locale
            if lhsMatches != rhsMatches { return lhsMatches }
            if lhs.language != rhs.language { return lhs.language < rhs.language }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.id < rhs.id
        }
    }
}
