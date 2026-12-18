import Foundation

struct EarlierShareEvidence: Codable {
    let id: UUID
    let proof: Data
}

struct EarlierShareEvidenceFile {
    let root: URL
    let name: String

    private var directory: URL { root.appendingPathComponent("private-share-v1", isDirectory: true) }
    private var file: URL { directory.appendingPathComponent(name + ".json") }
    var exists: Bool { FileManager.default.fileExists(atPath: file.path) }

    func load() throws -> EarlierShareEvidence? {
        do {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
            guard (1...1_200_000).contains(size) else { throw EarlierShareError.invalidConfirmation }
            return try JSONDecoder().decode(EarlierShareEvidence.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    func begin(_ pending: PendingEarlierShare) throws -> EarlierShareEvidence {
        guard !exists else { throw EarlierShareError.staleProposal }
        let evidence = EarlierShareEvidence(id: UUID(), proof: try JSONEncoder().encode(pending))
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let attributes = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard attributes.isDirectory == true, attributes.isSymbolicLink != true
        else { throw EarlierShareError.invalidConfirmation }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var directory = self.directory
        try directory.setResourceValues(excluded)
        #if os(iOS)
        try JSONEncoder().encode(evidence).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try JSONEncoder().encode(evidence).write(to: file, options: .atomic)
        #endif
        return evidence
    }

    func remove(matching id: UUID) throws {
        guard try load()?.id == id else { throw EarlierShareError.staleProposal }
        try FileManager.default.removeItem(at: file)
    }
}
