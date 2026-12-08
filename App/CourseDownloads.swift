import CryptoKit
import Foundation

private enum CourseRepository {
    private static let api = URL(string: "https://api.github.com/repos/franklixuefei/atelier-francais-native")!
    private static let raw = URL(string: "https://raw.githubusercontent.com/franklixuefei/atelier-francais-native")!

    struct Folder: Decodable {
        let segments: [String]

        init(from decoder: Decoder) throws {
            let path = try decoder.singleValueContainer().decode(String.self)
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard (1...8).contains(components.count), components.allSatisfy({ component in
                let bytes = component.utf8
                return (1...48).contains(bytes.count) &&
                    bytes.first.map(Self.isAlphanumeric) == true &&
                    bytes.last.map(Self.isAlphanumeric) == true &&
                    bytes.allSatisfy { Self.isAlphanumeric($0) || $0 == 45 || $0 == 95 }
            }) else { throw CourseDownloadError.invalidCatalog }
            segments = components.map(String.init)
        }

        private static func isAlphanumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
    }

    static let mainRef = api.appendingPathComponent("git/ref/heads/main")
    static func commit(_ sha: String) -> URL { api.appendingPathComponent("git/commits").appendingPathComponent(sha) }
    static func tree(_ sha: String) -> URL { api.appendingPathComponent("git/trees").appendingPathComponent(sha) }
    static func discovery(at commit: String) -> URL {
        raw.appendingPathComponent(commit).appendingPathComponent("course-pack-discovery.json")
    }
    static func pack(_ filename: String, in folder: Folder, at commit: String) -> URL {
        folder.segments.reduce(raw.appendingPathComponent(commit)) { $0.appendingPathComponent($1) }
            .appendingPathComponent(filename)
    }

    static func isHex(_ value: String, count: Int = 40) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func isPackName(_ name: String) -> Bool {
        CoursePack.isValidID(name) && name.utf8.allSatisfy { $0 == 45 || (48...57).contains($0) || (97...122).contains($0) } &&
            !["original", "b1-starter", "companion"].contains(name)
    }

    static func isPackFilename(_ filename: String) -> Bool {
        filename.hasSuffix(".json") && isPackName(String(filename.dropLast(5)))
    }

    static func blobID(_ data: Data) -> String {
        // Git's SHA-1 object ID binds unknown bytes to the selected repository snapshot, not a publisher signature.
        var hash = Insecure.SHA1()
        hash.update(data: Data("blob \(data.count)\0".utf8))
        hash.update(data: data)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct CourseDownloadCatalog {
    struct Pack: Identifiable {
        fileprivate enum Evidence {
            case pin(Pin)
            case snapshot(blob: String, bytes: Int, pin: Pin?)
        }

        fileprivate let filename: String
        fileprivate let folder: CourseRepository.Folder
        let title: Translation?
        fileprivate let commit: String
        fileprivate let evidence: Evidence

        var id: String { String(filename.dropLast(5)) }

        func displayName(_ language: String) -> String {
            title?.text(language) ?? id.split(separator: "-").joined(separator: " ")
        }

        var knownPackID: String? {
            switch evidence {
            case .pin(let pin): pin.id
            case .snapshot(_, _, let pin): pin?.id
            }
        }

        fileprivate var url: URL { CourseRepository.pack(filename, in: folder, at: commit) }
    }

    fileprivate struct Pin: Decodable {
        let id: String
        let filename: String
        let title: Translation
        let revision: Int
        let commit: String
        let sha256: String
        let blob: String

        var isValid: Bool {
            CourseRepository.isPackName(id) && CourseRepository.isPackFilename(filename) &&
                !title.en.isEmpty && !title.zh.isEmpty && revision > 0 &&
                CourseRepository.isHex(commit) && CourseRepository.isHex(sha256, count: 64) && CourseRepository.isHex(blob)
        }
    }

    let packs: [Pack]

    init(data: Data) throws {
        guard data.count <= 64_000 else { throw CourseDownloadError.invalidCatalog }
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard manifest.formatVersion == 1, manifest.packs.count <= 60,
              manifest.packs.allSatisfy(\.isValid),
              Set(manifest.packs.map(\.id)).count == manifest.packs.count,
              Set(manifest.packs.map(\.filename)).count == manifest.packs.count else { throw CourseDownloadError.invalidCatalog }
        packs = manifest.packs.map { pin in
            Pack(filename: pin.filename, folder: manifest.directory, title: pin.title,
                 commit: pin.commit, evidence: .pin(pin))
        }
    }

    fileprivate init(packs: [Pack]) { self.packs = packs }

    fileprivate func pin(matching filename: String, blob: String) -> Pin? {
        for pack in packs {
            guard case .pin(let pin) = pack.evidence, pin.filename == filename, pin.blob == blob else { continue }
            return pin
        }
        return nil
    }

    static func load() throws -> Self {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: "course-download-catalog", withExtension: "json") else {
            throw CourseDownloadError.invalidCatalog
        }
        return try Self(data: Data(contentsOf: url))
    }

    private struct Manifest: Decodable {
        let formatVersion: Int
        let directory: CourseRepository.Folder
        let packs: [Pin]
    }
}

struct CourseDownloads {
    enum CatalogRefresh {
        case updated(CourseDownloadCatalog)
        case unavailable(previous: CourseDownloadCatalog?, rateLimited: Bool)
    }

    var fetch: @Sendable (URL, Int) async throws -> Data = { try await fetchFile($0, limit: $1) }

    func refreshCatalog(keeping previous: CourseDownloadCatalog?, known: CourseDownloadCatalog?) async throws -> CatalogRefresh {
        do {
            return .updated(try await discover(known: known))
        } catch {
            try Task.checkCancellation()
            return .unavailable(previous: previous ?? known, rateLimited: (error as? CourseDownloadError) == .rateLimited)
        }
    }

    private func discover(known: CourseDownloadCatalog?) async throws -> CourseDownloadCatalog {
        let ref = try await metadata(Ref.self, at: CourseRepository.mainRef)
        guard ref.ref == "refs/heads/main", ref.object.type == "commit", CourseRepository.isHex(ref.object.sha) else {
            throw CourseDownloadError.invalidCatalog
        }
        let config = try await metadata(Discovery.self, at: CourseRepository.discovery(at: ref.object.sha), limit: 4_096)
        guard config.formatVersion == 1 else { throw CourseDownloadError.invalidCatalog }
        let commit = try await metadata(Commit.self, at: CourseRepository.commit(ref.object.sha))
        guard commit.sha == ref.object.sha, CourseRepository.isHex(commit.tree.sha) else {
            throw CourseDownloadError.invalidCatalog
        }
        var sha = commit.tree.sha
        // Walk only the named subtree so symlinks and submodules cannot masquerade as regular files.
        for component in config.directory.segments {
            let tree = try await loadTree(sha)
            guard let entry = tree.first(where: { $0.path == component }), entry.type == "tree",
                  entry.mode == "040000", CourseRepository.isHex(entry.sha) else { throw CourseDownloadError.invalidCatalog }
            sha = entry.sha
        }
        var packs: [CourseDownloadCatalog.Pack] = []
        for entry in try await loadTree(sha) {
            guard entry.type == "blob", ["100644", "100755"].contains(entry.mode), CourseRepository.isPackFilename(entry.path),
                  let bytes = entry.size, (1...CoursePack.maximumBytes).contains(bytes), CourseRepository.isHex(entry.sha) else { continue }
            let pin = known?.pin(matching: entry.path, blob: entry.sha)
            packs.append(.init(filename: entry.path, folder: config.directory, title: pin?.title,
                               commit: commit.sha, evidence: .snapshot(blob: entry.sha, bytes: bytes, pin: pin)))
        }
        guard packs.count <= 60 else { throw CourseDownloadError.invalidCatalog }
        return CourseDownloadCatalog(packs: packs.sorted { $0.id < $1.id })
    }

    private func loadTree(_ sha: String) async throws -> [Tree.Entry] {
        let tree = try await metadata(Tree.self, at: CourseRepository.tree(sha))
        guard tree.sha == sha, !tree.truncated, tree.tree.count <= 512,
              Set(tree.tree.map(\.path)).count == tree.tree.count else { throw CourseDownloadError.invalidCatalog }
        return tree.tree
    }

    private func metadata<T: Decodable>(_ type: T.Type, at url: URL, limit: Int = 128_000) async throws -> T {
        try Task.checkCancellation()
        let data = try await fetch(url, limit)
        try Task.checkCancellation()
        guard data.count <= limit else { throw CourseDownloadError.invalidCatalog }
        return try JSONDecoder().decode(type, from: data)
    }

    @MainActor func preview(_ entry: CourseDownloadCatalog.Pack, in store: StudyStore) async throws -> CoursePack {
        if let id = entry.knownPackID, let blocker = CoursePack.importBlocker(for: id, store: store) { throw blocker }
        let generation = store.generation
        try Task.checkCancellation()
        let data = try await fetch(entry.url, CoursePack.maximumBytes)
        try Task.checkCancellation()
        guard store.generation == generation else { throw CourseImportError.profileChanged }
        guard data.count <= CoursePack.maximumBytes else { throw CourseImportError.tooLarge }
        let pinnedDigest: String?
        let pinnedRevision: Int?
        switch entry.evidence {
        case .pin(let pin):
            pinnedDigest = pin.sha256
            pinnedRevision = pin.revision
        case .snapshot(let blob, let bytes, let pin):
            guard data.count == bytes, CourseRepository.blobID(data) == blob else { throw CourseDownloadError.packChanged }
            pinnedDigest = pin?.sha256
            pinnedRevision = pin?.revision
        }
        if let pinnedDigest {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == pinnedDigest else { throw CourseDownloadError.packChanged }
        }
        let pack = try CoursePack(data: data, store: store)
        if let pinnedRevision {
            guard pack.revision == pinnedRevision, pack.id == entry.knownPackID else { throw CourseDownloadError.packChanged }
        }
        return pack
    }

    private struct Discovery: Decodable {
        let formatVersion: Int
        let directory: CourseRepository.Folder
    }

    private struct Ref: Decodable {
        let ref: String
        let object: Object
        struct Object: Decodable {
            let type: String
            let sha: String
        }
    }

    private struct Commit: Decodable {
        let sha: String
        let tree: TreeID
        struct TreeID: Decodable { let sha: String }
    }

    private struct Tree: Decodable {
        let sha: String
        let truncated: Bool
        let tree: [Entry]
        struct Entry: Decodable {
            let path: String
            let mode: String
            let type: String
            let sha: String
            let size: Int?
        }
    }

    private static func fetchFile(_ url: URL, limit: Int) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 35
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        if url.host == "api.github.com" {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        }
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == url else { throw CourseDownloadError.responseRejected }
        if http.statusCode == 429 || (http.statusCode == 403 &&
            (http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" || http.value(forHTTPHeaderField: "Retry-After") != nil)) {
            throw CourseDownloadError.rateLimited
        }
        guard http.statusCode == 200 else { throw CourseDownloadError.responseRejected }
        guard response.expectedContentLength <= limit else { throw CourseImportError.tooLarge }
        var data = Data()
        for try await byte in stream {
            guard data.count < limit else { throw CourseImportError.tooLarge }
            data.append(byte)
        }
        return data
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

enum CourseDownloadError: LocalizedError, Equatable {
    case invalidCatalog, responseRejected, rateLimited, packChanged

    func message(_ language: String) -> String {
        let zh = language == "zh"
        switch self {
        case .invalidCatalog: return zh ? "GitHub 课程列表无效，未下载课程。" :
            "The GitHub course list is invalid. No course was downloaded."
        case .responseRejected: return zh ? "GitHub 未返回指定的文件，未安装课程。" :
            "GitHub did not return the requested file. No course was installed."
        case .rateLimited: return zh ? "GitHub 暂时限制了请求，请稍后重试。" :
            "GitHub is limiting requests. Try again later."
        case .packChanged: return zh ? "下载的文件与选定版本不符，未安装课程。" :
            "The downloaded file did not match the selected version. Nothing was installed."
        }
    }
    var errorDescription: String? { message("en") }
}
