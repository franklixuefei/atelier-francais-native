import Foundation

public enum PronunciationSpeed: Double, CaseIterable, Sendable {
    case verySlow = 0.5
    case slow = 0.75
    case normal = 1
    case moderatelyFast = 1.25
    case fast = 1.5
    case veryFast = 2

    /// The next lower preset, or nil when already at the minimum.
    public var nextSlower: Self? {
        Self.allCases.filter { $0.rawValue < rawValue }.max { $0.rawValue < $1.rawValue }
    }
}

public enum PronunciationSpeedChoice: Equatable, Sendable {
    /// Follows an explicit local speed change until this request is handed off for playback.
    case requested(PronunciationSpeed)
    /// Keeps the selected speed during preparation.
    case oneShot(PronunciationSpeed)

    public var value: PronunciationSpeed {
        switch self {
        case .requested(let speed), .oneShot(let speed): speed
        }
    }

    mutating func updateRequested(_ speed: PronunciationSpeed) {
        if case .requested = self { self = .requested(speed) }
    }
}

public enum PronunciationState: Equatable, Sendable {
    case idle
    case preparing
    case speaking
    case failed(PronunciationError)
}

public enum PronunciationSource: Equatable, Sendable {
    case humanRecording
    case deviceVoice
}

/// Identifies a playback control independently of its text.
public struct PronunciationTarget: Equatable, Sendable {
    public let scope: UUID
    public let excerpt: Int?

    public init(scope: UUID, excerpt: Int? = nil) {
        self.scope = scope
        self.excerpt = excerpt
    }
}

public enum DeviceVoiceAvailability: Equatable, Sendable {
    case ready(voiceID: String)
    case noFrenchVoices
    case noAutomaticFranceVoice
    case automaticVoicePolicyUnavailable
    case selectedVoiceUnavailable(identifier: String)
    case invalidPreferredLocale(String)

    var error: PronunciationError? {
        switch self {
        case .ready: nil
        case .noFrenchVoices: .missingFrenchVoices
        case .noAutomaticFranceVoice: .automaticFranceVoiceUnavailable
        case .automaticVoicePolicyUnavailable: .automaticVoicePolicyUnavailable
        case .selectedVoiceUnavailable(let identifier): .voiceUnavailable(identifier: identifier)
        case .invalidPreferredLocale(let locale): .invalidFrenchLocale(locale)
        }
    }
}

public enum PronunciationError: Error, Equatable, Sendable, LocalizedError {
    case missingFrenchVoices
    case automaticFranceVoiceUnavailable
    case automaticVoicePolicyUnavailable
    case voiceUnavailable(identifier: String)
    case invalidFrenchLocale(String)
    case emptyText
    case nothingToReplay
    case interrupted
    case recordingUnavailable(prompt: String)

    public var errorDescription: String? {
        switch self {
        case .missingFrenchVoices:
            "Aucune voix française n'est installée. Ajoutez une voix française dans les réglages de votre appareil."
        case .automaticFranceVoiceUnavailable:
            "Le choix automatique nécessite une voix compatible de France. Installez-en une ou choisissez explicitement une voix française installée."
        case .automaticVoicePolicyUnavailable:
            "La configuration du choix automatique est indisponible. Choisissez une voix installée ou mettez Atelier à jour."
        case .voiceUnavailable:
            "La voix française choisie n'est plus disponible. Installez-la ou choisissez une autre voix."
        case .invalidFrenchLocale:
            "Choisissez une variante de langue française, par exemple fr-FR ou fr-CA."
        case .emptyText:
            "Aucun texte à prononcer."
        case .nothingToReplay:
            "Aucune prononciation à réécouter."
        case .interrupted:
            "La prononciation a été interrompue. Réessayez."
        case .recordingUnavailable:
            "L'enregistrement humain n'a pas pu être lu. Réessayez ; aucune voix de remplacement n'a été utilisée."
        }
    }
}
