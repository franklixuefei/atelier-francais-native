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
    static func automatic(in orderedCatalog: [FrenchVoice], policy: AutomaticVoicePolicy) -> FrenchVoice? {
        switch policy.rule {
        case .catalogOrder:
            return orderedCatalog.first
        case .unavailable:
            return nil
        case .france(let locale, let preferred, let excluded):
            let eligible = orderedCatalog.filter {
                normalizedLocale($0.language) == locale && !excluded.contains(AutomaticVoicePolicy.normalizedName($0.name))
            }
            return eligible.first { preferred.contains(AutomaticVoicePolicy.normalizedName($0.name)) } ?? eligible.first
        }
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
