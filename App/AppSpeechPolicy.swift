import AtelierSpeech
import Foundation
import OSLog

enum AppSpeechPolicy {
    private struct Configuration: Decodable {
        let version: Int
        let locale: String
        let preferredNames: [String]
        let excludedNames: [String]
    }

    private enum LoadError: Error {
        case missingResource
        case unsupportedVersion(Int)
    }

    private static let logger = Logger(subsystem: "AtelierFrancais", category: "speech-policy")

    static func load() -> AutomaticVoicePolicy {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        return load(from: bundle.url(forResource: "automatic-voice-policy", withExtension: "json"))
    }

    static func load(from url: URL?) -> AutomaticVoicePolicy {
        do {
            guard let url else { throw LoadError.missingResource }
            let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url))
            guard config.version == 1 else { throw LoadError.unsupportedVersion(config.version) }
            return try AutomaticVoicePolicy(franceLocale: config.locale, preferredNames: config.preferredNames,
                                            excludedNames: config.excludedNames)
        } catch {
            logger.error("Cannot load bundled Automatic voice policy: \(String(describing: error), privacy: .public)")
            return .unavailable
        }
    }
}
