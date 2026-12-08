import CryptoKit
import XCTest
@testable import AtelierCore

final class CourseDownloadTests: XCTestCase {
    private let id = "qa-course-pack"
    private let commit = String(repeating: "a", count: 40)
    private let fallbackDirectory = "App/Core/Resources/course-packs"

    @MainActor func testConfiguredDirectoryListsRegularPacksAndFetchesTheSelectedSnapshot() async throws {
        try await withProfile { store, _ in
            let bundled = try CourseDownloadCatalog.load()
            XCTAssertFalse(bundled.packs.contains { $0.id == id })
            let pack = try packData()
            let blob = gitBlob(pack)
            let movedFolder = "content_v2/approved-packs"
            let movedCommit = String(repeating: "9", count: 40)
            let responses = try snapshot(entries: [
                regular("\(id).json", blob, pack.count),
                regular("atelier-a1-extended.json", "8bbbe703385ab139ca4f9712986efd21ae691c83", 22711),
                ["path": "symlink.json", "type": "blob", "mode": "120000", "sha": blob, "size": 10],
                ["path": "submodule.json", "type": "commit", "mode": "160000", "sha": blob],
                ["path": "nested.json", "type": "tree", "mode": "040000", "sha": blob],
                regular("readme.md", blob, 10),
                regular("invalid/path.json", blob, 10),
                regular("large-pack.json", blob, 2_000_001),
            ], directory: movedFolder, snapshotCommit: movedCommit)
            let expectedPack = "https://raw.githubusercontent.com/franklixuefei/atelier-francais-native/\(movedCommit)/\(movedFolder)/\(id).json"
            let downloader = CourseDownloads { url, limit in
                if let data = responses[url.absoluteString] {
                    XCTAssertEqual(limit, url.lastPathComponent == "course-pack-discovery.json" ? 4_096 : 128_000)
                    return data
                }
                XCTFail("Listing must not fetch a pack or follow payload URLs: \(url)")
                throw URLError(.unsupportedURL)
            }
            let selected = CourseDownloads { url, limit in
                XCTAssertEqual(url.absoluteString, expectedPack)
                XCTAssertEqual(limit, 2_000_000)
                return pack
            }
            let before = store.replica.entries
            guard case .updated(let updated) = try await downloader.refreshCatalog(keeping: bundled, known: bundled) else {
                return XCTFail("The validated main snapshot should refresh the list")
            }
            XCTAssertEqual(updated.packs.map(\.id), ["atelier-a1-extended", id])
            XCTAssertEqual(updated.packs.first?.knownPackID, "atelier-a1-extended")
            XCTAssertEqual(updated.packs.first?.displayName("en"), "A1 Extended")
            let entry = try XCTUnwrap(updated.packs.last)
            XCTAssertNil(entry.knownPackID)
            XCTAssertEqual(entry.displayName("en"), "qa course pack")
            XCTAssertEqual(store.replica.entries, before)
            let preview = try await selected.preview(entry, in: store)
            XCTAssertEqual(preview.id, id)
            XCTAssertEqual(store.replica.entries, before, "Refreshing and previewing do not install anything")
            let mismatched = CourseDownloads { _, _ in Data(repeating: 0, count: pack.count) }
            do { _ = try await mismatched.preview(entry, in: store); XCTFail("Wrong blob at selected path") }
            catch CourseDownloadError.packChanged {}
            XCTAssertEqual(store.replica.entries, before)
        }
    }

    @MainActor func testUnsafeBootstrapStopsBeforeTreeRequestsAndRetainsPinnedFallback() async throws {
        try await withProfile { store, _ in
            let bytes = try packData()
            let previous = try catalog(for: bytes)
            let before = store.replica.entries
            let bootstrap = "https://raw.githubusercontent.com/franklixuefei/atelier-francais-native/\(commit)/course-pack-discovery.json"
            let ref = "https://api.github.com/repos/franklixuefei/atelier-francais-native/git/ref/heads/main"
            let responses = try snapshot(entries: [])
            let refBytes = try XCTUnwrap(responses[ref])
            let badPaths = ["../packs", "/packs", "a//packs", "a/packs/", "a/%2e%2e", "a/q?x", "a/f#x", "a\\packs",
                            "https://example.net/packs", "a/b/c/d/e/f/g/h/i", "a/" + String(repeating: "a", count: 49)]
            let invalid: [Data?] = try badPaths.map { try discovery(directory: $0) } +
                [Data("{}".utf8), try discovery(directory: "valid/packs", version: 2),
                 Data(repeating: 120, count: 4_097), nil]
            let expectedPack = "https://raw.githubusercontent.com/franklixuefei/atelier-francais-native/\(commit)/\(fallbackDirectory)/\(id).json"
            for config in invalid {
                let download = CourseDownloads { url, limit in
                    switch url.absoluteString {
                    case ref: return refBytes
                    case bootstrap:
                        XCTAssertEqual(limit, 4_096)
                        guard let config else { throw CourseDownloadError.responseRejected }
                        return config
                    default:
                        XCTFail("Unexpected request after an invalid bootstrap: \(url)")
                        throw URLError(.unsupportedURL)
                    }
                }
                guard case .unavailable(let fallback, _) = try await download.refreshCatalog(keeping: nil, known: previous) else {
                    return XCTFail("Invalid bootstrap must use the known fallback")
                }
                let entry = try XCTUnwrap(fallback?.packs.first)
                let pinnedDownload = CourseDownloads { url, _ in
                    XCTAssertEqual(url.absoluteString, expectedPack)
                    return bytes
                }
                let preview = try await pinnedDownload.preview(entry, in: store)
                XCTAssertEqual(preview.id, id)
                XCTAssertEqual(store.replica.entries, before)
            }
        }
    }

    @MainActor func testFailedSnapshotKeepsThePreviousListAndProfile() async throws {
        try await withProfile { store, _ in
            let previous = try catalog(for: packData())
            let before = store.replica.entries
            let truncated = try snapshot(entries: [], truncated: true)
            let failures = [
                CourseDownloads { _, _ in throw URLError(.notConnectedToInternet) },
                CourseDownloads { _, _ in Data("{}".utf8) },
                CourseDownloads { _, limit in Data(repeating: 0, count: limit + 1) },
                CourseDownloads { url, _ in try XCTUnwrap(truncated[url.absoluteString]) },
                CourseDownloads { _, _ in throw CourseDownloadError.rateLimited },
            ]
            for (index, attempt) in failures.enumerated() {
                guard case .unavailable(let retained, let rateLimited) = try await attempt.refreshCatalog(keeping: previous, known: nil) else {
                    return XCTFail("An unavailable or invalid snapshot must not replace the previous list")
                }
                XCTAssertEqual(retained?.packs.map(\.id), [id])
                XCTAssertEqual(rateLimited, index == failures.count - 1)
                XCTAssertEqual(store.replica.entries, before)
                XCTAssertEqual(store.pathID, "official:atelier-a1-extended/a1")
            }
        }
    }

    @MainActor func testSimilarFilenameDoesNotClaimInstallationOrOverrideAPin() async throws {
        try await withProfile { store, _ in
            let bundled = try CourseDownloadCatalog.load()
            let pack = try packData()
            let file = "atelier-a1-extended"
            let responses = try snapshot(entries: [regular(file + ".json", gitBlob(pack), pack.count)])
            let listing = CourseDownloads { url, _ in try XCTUnwrap(responses[url.absoluteString]) }
            guard case .updated(let updated) = try await listing.refreshCatalog(keeping: nil, known: bundled) else {
                return XCTFail("The changed filename should appear without inherited metadata")
            }
            let row = try XCTUnwrap(updated.packs.first)
            XCTAssertEqual(row.id, file)
            XCTAssertNil(row.knownPackID)
            let download = CourseDownloads { _, _ in pack }
            let before = store.replica.entries
            let preview = try await download.preview(row, in: store)
            XCTAssertEqual(preview.id, id)
            XCTAssertEqual(store.replica.entries, before)
        }
    }

    @MainActor func testPinnedDownloadPreviewsThenInstallsAsAnOrdinaryLocalPack() async throws {
        try await withProfile { store, _ in
            let data = try packData()
            let entry = try XCTUnwrap(try catalog(for: data).packs.first)
            let expectedURL = "https://raw.githubusercontent.com/franklixuefei/atelier-francais-native/\(commit)/App/Core/Resources/course-packs/\(id).json"
            let downloader = CourseDownloads { url, limit in
                XCTAssertEqual(url.absoluteString, expectedURL)
                XCTAssertEqual(limit, 2_000_000)
                return data
            }
            let before = store.replica.entries
            let preview = try await downloader.preview(entry, in: store)
            XCTAssertEqual(store.replica.entries, before)
            XCTAssertEqual(preview.id, id)
            try preview.install(in: store)
            let after = store.replica.entries
            XCTAssertTrue(store.availablePaths.contains { $0.id == "\(id)/qa" })
            XCTAssertEqual(store.pathID, "official:atelier-a1-extended/a1")
            XCTAssertEqual(try CloudProjection.export(store.replica, curriculum: XCTUnwrap(store.curriculum)).entries,
                           try CloudProjection.export(Replica(entries: before), curriculum: XCTUnwrap(store.curriculum)).entries)
            XCTAssertThrowsError(try preview.install(in: store))
            let mustNotFetch = CourseDownloads { _, _ in XCTFail("Installed ID fetched"); throw URLError(.notConnectedToInternet) }
            do { _ = try await mustNotFetch.preview(entry, in: store); XCTFail("Already installed") }
            catch CourseImportError.alreadyInstalled {}
            XCTAssertEqual(store.replica.entries, after)
        }
    }

    @MainActor func testPublicPacksAreAlreadyBundledAndCannotBeDownloadedAgain() async throws {
        try await withProfile { store, _ in
            let pinned = try CourseDownloadCatalog.load()
            XCTAssertEqual(Set(pinned.packs.map(\.id)), ["atelier-a1-extended", "atelier-a2-b1-extended"])
            XCTAssertEqual(Set(store.bundledCourses?.credits.map(\.id) ?? []),
                           ["official:atelier-a1-extended", "official:atelier-a2-b1-extended"])
            let snapshot = store.replica.entries
            let offline = CourseDownloads { _, _ in XCTFail("Bundled pack fetched"); throw URLError(.notConnectedToInternet) }
            for entry in pinned.packs {
                do { _ = try await offline.preview(entry, in: store); XCTFail("Already bundled") }
                catch CourseImportError.alreadyBundled {}
            }
            XCTAssertEqual(store.pathID, "official:atelier-a1-extended/a1")
            XCTAssertEqual(store.availablePaths.first?.lessons.count, 8)
            XCTAssertEqual(store.replica.entries, snapshot)
        }
    }

    @MainActor func testNetworkDigestAndInvalidV1FailuresLeaveTheProfileUntouched() async throws {
        try await withProfile { store, _ in
            let data = try packData()
            let entry = try XCTUnwrap(try catalog(for: data).packs.first)
            let before = store.replica.entries
            let offline = CourseDownloads { _, _ in throw URLError(.notConnectedToInternet) }
            do { _ = try await offline.preview(entry, in: store); XCTFail("Unavailable network") }
            catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
            let oversized = CourseDownloads { _, limit in Data(repeating: 0, count: limit + 1) }
            do { _ = try await oversized.preview(entry, in: store); XCTFail("Oversized download") }
            catch CourseImportError.tooLarge {}
            let mismatched = CourseDownloads { _, _ in data + Data([0]) }
            do { _ = try await mismatched.preview(entry, in: store); XCTFail("Mismatched digest") }
            catch CourseDownloadError.packChanged {}
            let wrongVersion = try packData(version: 2)
            let unsupported = try XCTUnwrap(try catalog(for: wrongVersion).packs.first)
            do {
                _ = try await CourseDownloads { _, _ in wrongVersion }.preview(unsupported, in: store)
                XCTFail("Unsupported v1 file must fail shared validation even with a matching digest")
            } catch ContentError.invalid {}
            let differentRevision = try XCTUnwrap(try catalog(for: data, revision: 2).packs.first)
            do { _ = try await CourseDownloads { _, _ in data }.preview(differentRevision, in: store); XCTFail("Wrong revision") }
            catch CourseDownloadError.packChanged {}
            XCTAssertEqual(store.replica.entries, before)
        }
    }

    @MainActor func testFilesUseSamePreviewAndRejectInstallationAfterProfileSwitch() async throws {
        try await withProfile { store, directory in
            let url = directory.appendingPathComponent("qa.json")
            try packData().write(to: url)
            let before = store.replica.entries
            let preview = try CoursePack(data: CoursePack.readFile(url), store: store)
            XCTAssertEqual(store.replica.entries, before)
            try store.activate("other-offline-profile")
            XCTAssertThrowsError(try preview.install(in: store))
            XCTAssertFalse(store.availablePaths.contains { $0.id == "\(id)/qa" })
            try store.activate("guest")
            XCTAssertEqual(store.replica.entries, before)
            let refreshed = try CoursePack(data: CoursePack.readFile(url), store: store)
            try refreshed.install(in: store)
            XCTAssertTrue(store.availablePaths.contains { $0.id == "\(id)/qa" })

            try Data(repeating: 0, count: CoursePack.maximumBytes + 20).write(to: url)
            let bounded = try CoursePack.readFile(url)
            XCTAssertEqual(bounded.count, CoursePack.maximumBytes + 1)
            XCTAssertThrowsError(try CoursePack(data: bounded, store: store))
        }
    }

    func testInvalidCatalogCannotSupplyMutableOrArbitraryURLs() throws {
        let data = try packData()
        XCTAssertThrowsError(try catalog(for: data, ref: "main"))
        XCTAssertThrowsError(try catalog(for: data, ref: "https://example.net"))
        XCTAssertThrowsError(try catalog(for: data, packID: "../another-repo"))
        XCTAssertThrowsError(try catalog(for: data, formatVersion: 2))
        XCTAssertThrowsError(try CourseDownloadCatalog(data: Data("{}".utf8)))
    }

    private func packData(version: Int = 1) throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let resource = try Data(contentsOf: root.appendingPathComponent("App/Core/Resources/course-packs/atelier-a1-extended.json"))
        var fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: resource) as? [String: Any])
        fixture["id"] = id
        fixture["formatVersion"] = version
        let lesson = try XCTUnwrap((fixture["lessons"] as? [[String: Any]])?.first)
        fixture["lessons"] = [lesson]
        fixture["paths"] = [["id": "qa", "label": ["en": "QA course", "zh": "测试课程"], "lessons": [try XCTUnwrap(lesson["id"] as? String)]]]
        return try JSONSerialization.data(withJSONObject: fixture, options: .sortedKeys)
    }

    private func catalog(for data: Data, ref: String? = nil, packID: String? = nil,
                         revision: Int = 1, formatVersion: Int = 1) throws -> CourseDownloadCatalog {
        try CourseDownloadCatalog(data: catalogData(for: data, ref: ref, packID: packID,
                                                    revision: revision, formatVersion: formatVersion))
    }

    private func catalogData(for data: Data, ref: String? = nil, packID: String? = nil,
                             revision: Int = 1, formatVersion: Int = 1) throws -> Data {
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let row: [String: Any] = ["id": packID ?? id, "filename": "\(id).json", "title": ["en": "QA course", "zh": "测试课程"],
                                  "revision": revision, "commit": ref ?? commit, "sha256": sha, "blob": gitBlob(data)]
        return try JSONSerialization.data(withJSONObject: ["formatVersion": formatVersion, "directory": fallbackDirectory, "packs": [row]])
    }

    private func gitBlob(_ data: Data) -> String {
        Insecure.SHA1.hash(data: Data("blob \(data.count)\0".utf8) + data)
            .map { String(format: "%02x", $0) }.joined()
    }

    private func regular(_ path: String, _ blob: String, _ bytes: Int) -> [String: Any] {
        ["path": path, "type": "blob", "mode": "100644", "sha": blob, "size": bytes, "download_url": "https://example.net/ignored"]
    }

    private func discovery(directory: String, version: Int = 1) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["formatVersion": version, "directory": directory])
    }

    private func snapshot(entries: [[String: Any]], truncated: Bool = false, directory: String? = nil,
                          snapshotCommit: String? = nil) throws -> [String: Data] {
        let repo = "https://api.github.com/repos/franklixuefei/atelier-francais-native/"
        let raw = "https://raw.githubusercontent.com/franklixuefei/atelier-francais-native/"
        let directory = directory ?? fallbackDirectory
        let sha = snapshotCommit ?? commit
        let components = directory.split(separator: "/").map(String.init)
        let shas = (0...components.count).map { String(repeating: String($0 + 1, radix: 16), count: 40) }
        var responses = [
            repo + "git/ref/heads/main": try JSONSerialization.data(withJSONObject: [
                "ref": "refs/heads/main", "object": ["type": "commit", "sha": sha],
            ]),
            repo + "git/commits/" + sha: try JSONSerialization.data(withJSONObject: [
                "sha": sha, "tree": ["sha": shas[0]],
            ]),
            raw + sha + "/course-pack-discovery.json": try discovery(directory: directory),
        ]
        for (index, sha) in shas.enumerated() {
            let children = index < components.count
                ? [["path": components[index], "type": "tree", "mode": "040000", "sha": shas[index + 1]]]
                : entries
            responses[repo + "git/trees/" + sha] = try JSONSerialization.data(withJSONObject: [
                "sha": sha, "truncated": truncated && index == shas.count - 1, "tree": children,
            ])
        }
        return responses
    }

    @MainActor private func withProfile(_ body: (StudyStore, URL) async throws -> Void) async throws {
        let suite = "AtelierCourseDownloadTest-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        try await body(StudyStore(directory: directory, defaults: defaults), directory)
    }
}
