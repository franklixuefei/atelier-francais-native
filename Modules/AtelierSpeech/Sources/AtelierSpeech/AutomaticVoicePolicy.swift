import Foundation

/// A host-supplied Automatic policy. It never filters the manual voice catalog.
public struct AutomaticVoicePolicy: Sendable {
    public enum ValidationError: Error, Equatable {
        case invalidFranceLocale
        case invalidNames
    }

    enum Rule: Sendable {
        case catalogOrder
        case france(locale: String, preferred: Set<String>, excluded: Set<String>)
        case unavailable
    }

    let rule: Rule

    /// The package's original default for hosts that do not configure Automatic.
    public static let catalogOrder = Self(rule: .catalogOrder)
    /// Use when a host's required configuration could not be loaded or validated.
    public static let unavailable = Self(rule: .unavailable)

    private init(rule: Rule) {
        self.rule = rule
    }

    public init(franceLocale: String, preferredNames: [String], excludedNames: [String]) throws(ValidationError) {
        let locale = FrenchVoiceSelection.normalizedLocale(franceLocale)
        guard locale == "fr-fr" else { throw .invalidFranceLocale }
        let preferred = Set(preferredNames.map(Self.normalizedName))
        let excluded = Set(excludedNames.map(Self.normalizedName))
        guard !preferred.isEmpty, !preferred.contains(""), !excluded.contains(""),
              preferred.count == preferredNames.count, excluded.count == excludedNames.count,
              preferred.isDisjoint(with: excluded) else { throw .invalidNames }
        rule = .france(locale: locale, preferred: preferred, excluded: excluded)
    }

    static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
