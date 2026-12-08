import Foundation

// Bundled availability is deliberately separate from Curriculum's legacy CloudKit allowlist.
struct BundledCourseCatalog {
    static let namespace = "official:"
    let defaultPathID: String
    private let packs: [CoursePack]
    var lessons: [Lesson] { packs.flatMap(\.lessons) }
    var paths: [LearningPath] { packs.flatMap(\.paths) }
    var credits: [PackCredit] { packs.map(\.credit) }

    static func owns(_ id: String) -> Bool { id.hasPrefix(namespace) }

    static func load(legacy: Curriculum, resource: (String) throws -> Data = readResource) throws -> Self {
        let manifest = try JSONDecoder().decode(Manifest.self, from: resource("bundled-course-catalog"))
        var knownLessons = legacy.lessons
        let verbIDs = Set(legacy.verbs.map(\.id))
        var packs: [CoursePack] = []
        for name in manifest.packs {
            guard CoursePack.isValidID(name) else { throw ContentError.invalid }
            let pack = try CoursePack(data: resource(name), origin: .bundled, existingLessons: knownLessons, verbIDs: verbIDs)
            guard pack.id == namespace + name else { throw ContentError.invalid }
            packs.append(pack)
            knownLessons += pack.lessons
        }
        let catalog = Self(defaultPathID: manifest.defaultPathID, packs: packs)
        guard catalog.paths.contains(where: { $0.id == catalog.defaultPathID }) else { throw ContentError.invalid }
        return catalog
    }

    private static func readResource(_ name: String) throws -> Data {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: name, withExtension: "json") else { throw CocoaError(.fileNoSuchFile) }
        return try Data(contentsOf: url)
    }

    private struct Manifest: Decodable {
        let defaultPathID: String
        let packs: [String]
    }
}
