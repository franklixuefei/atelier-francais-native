import CryptoKit
import Foundation

struct Recording: Equatable, Sendable {
    let prompt: String
    let file: String
    let bytes: Int
    let sha256: String

    static func key(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "’", with: "'")
    }

    static func matching(_ text: String) -> Recording? {
        let key = key(text)
        return RecordingIndex.entries.first { Self.key($0.prompt) == key }
    }

    func verifiedData() throws(PronunciationError) -> Data {
        guard let url = Bundle.module.url(
            forResource: file, withExtension: nil, subdirectory: "Recordings"
        ) else { throw .recordingUnavailable(prompt: prompt) }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw .recordingUnavailable(prompt: prompt)
        }
        guard validates(data) else { throw .recordingUnavailable(prompt: prompt) }
        return data
    }

    func validates(_ data: Data) -> Bool {
        data.count == bytes && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == sha256
    }
}
