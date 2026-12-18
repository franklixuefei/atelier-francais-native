import AtelierSpeech
import Foundation
import OSLog

struct SpokenContent: Equatable {
    let target: PronunciationTarget
    let text: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.target == rhs.target && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

struct SpeechHighlight {
    private let content: SpokenContent
    private let callback: NSRange?

    init?(state: PronunciationState, target: PronunciationTarget?, text: String?, range: NSRange?) {
        guard state == .speaking, let target, let text, !text.isEmpty else { return nil }
        content = SpokenContent(target: target, text: text)
        callback = range.flatMap { ReadingPassage.composedRange($0, in: text) }
    }

    func range(for owner: SpokenContent) -> NSRange? {
        guard content == owner else { return nil }
        return callback ?? NSRange(location: 0, length: owner.text.utf16.count)
    }

    func range(in passage: ReadingPassage, excerpt index: Int, scope: UUID) -> NSRange? {
        guard passage.excerpts.indices.contains(index) else { return nil }
        let excerpt = passage.excerpts[index]
        if content == SpokenContent(target: PronunciationTarget(scope: scope), text: passage.plain) {
            guard let callback else { return NSRange(location: 0, length: excerpt.plain.utf16.count) }
            guard let highlight = passage.highlight(for: callback, excerpt: nil), highlight.excerpt == index else { return nil }
            return highlight.range
        }
        return range(for: SpokenContent(target: PronunciationTarget(scope: scope, excerpt: index), text: excerpt.plain))
    }
}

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
