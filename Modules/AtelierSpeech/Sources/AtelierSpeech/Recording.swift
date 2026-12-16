import CryptoKit
import Foundation

struct RecordingPlayback {
    let catalog: [Recording]
    let driver: any RecordingDriver
    let credits: (english: String, simplifiedChinese: String)

    func matching(_ text: String) -> Recording? {
        let key = Recording.key(text)
        return catalog.first { Recording.key($0.prompt) == key }
    }
}

struct Recording: Equatable, Sendable {
    let prompt: String
    let file: String
    let bytes: Int
    let sha256: String

    static func key(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "’", with: "'")
    }

    func verifiedData(in directory: URL) throws(PronunciationError) -> Data {
        guard directory.isFileURL else { throw .recordingUnavailable(prompt: prompt) }
        let data: Data
        do {
            data = try Data(contentsOf: directory.appendingPathComponent(file))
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
