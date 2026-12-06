import Foundation

struct ReadingText: Equatable {
    struct Link: Equatable {
        let wordID: String
        let range: NSRange
    }

    private static let markers = try? NSRegularExpression(pattern: #"\[\[([^|]+)\|([^\]]+)\]\]"#)
    private(set) var plain = ""
    private(set) var links: [Link] = []

    init(sentences: [String]) {
        for (index, sentence) in sentences.enumerated() {
            if index > 0 { plain += " " }
            let source = sentence as NSString
            var cursor = 0
            for match in Self.markers?.matches(in: sentence, range: NSRange(location: 0, length: source.length)) ?? [] {
                plain += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                let surface = match.range(at: 1)
                links.append(Link(wordID: source.substring(with: match.range(at: 2)),
                                  range: NSRange(location: plain.utf16.count, length: surface.length)))
                plain += source.substring(with: surface)
                cursor = NSMaxRange(match.range)
            }
            plain += source.substring(from: cursor)
        }
    }
}

struct ReadingPassage: Equatable {
    struct Highlight: Equatable {
        let excerpt: Int
        let range: NSRange
    }

    let excerpts: [ReadingText]
    let plain: String
    private let excerptRanges: [NSRange]

    init(paragraphs: [[String]], separator: String) {
        excerpts = paragraphs.map { ReadingText(sentences: $0) }
        plain = excerpts.map(\.plain).joined(separator: separator)
        var offset = 0
        excerptRanges = excerpts.map {
            let range = NSRange(location: offset, length: $0.plain.utf16.count)
            offset += range.length + separator.utf16.count
            return range
        }
    }

    func highlight(for range: NSRange, excerpt: Int?) -> Highlight? {
        if let excerpt {
            guard excerpts.indices.contains(excerpt),
                  let local = Self.composedRange(range, in: excerpts[excerpt].plain) else { return nil }
            return Highlight(excerpt: excerpt, range: local)
        }
        guard Self.isValid(range, length: plain.utf16.count) else { return nil }
        for (index, bounds) in excerptRanges.enumerated() {
            let overlap = NSIntersectionRange(bounds, range)
            guard overlap.length > 0 else { continue }
            let local = NSRange(location: overlap.location - bounds.location, length: overlap.length)
            if let composed = Self.composedRange(local, in: excerpts[index].plain) {
                return Highlight(excerpt: index, range: composed)
            }
        }
        return nil
    }

    static func composedRange(_ range: NSRange, in text: String) -> NSRange? {
        let source = text as NSString
        guard isValid(range, length: source.length) else { return nil }
        return source.rangeOfComposedCharacterSequences(for: range)
    }

    private static func isValid(_ range: NSRange, length: Int) -> Bool {
        range.location >= 0 && range.location < length && range.length > 0 && range.length <= length - range.location
    }
}
