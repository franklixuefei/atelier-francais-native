import AtelierCloud
import Foundation
import LocalAuthentication
import os
import Security

struct SyncRelaunchConsent: Codable, Equatable, Sendable {
    let membership: LearnerSyncMembership
    let profile: UUID
    let epoch: String
}

struct SyncRelaunchConsentStore: Sendable {
    struct SecureStorage: Sendable {
        let read: @Sendable () throws -> Data?
        let insert: @Sendable (Data) throws -> Void
        let remove: @Sendable () throws -> Void
    }

    final class WriteFence: Sendable {
        private let cancelled = OSAllocatedUnfairLock(initialState: false)

        func invalidate() { cancelled.withLock { $0 = true } }

        func check() throws {
            if cancelled.withLock({ $0 }) { throw CancellationError() }
        }
    }

    private struct Grant: Codable {
        let anchor: UUID
        let anchorFile: String
        let installation: String
        let consent: SyncRelaunchConsent
    }

    enum Failure: Error {
        case invalidGrant
        case revokedNeitherCopy
        case noInstallationIdentity
        case keychain(OSStatus)
    }

    let secure: SecureStorage
    let installationIdentity: @Sendable () throws -> String
    private static let queue = DispatchQueue(label: "Atelier.PrivateSync.ConsentStorage", qos: .userInitiated)

    func load(in studyDirectory: URL) -> Task<SyncRelaunchConsent?, any Error> {
        Self.submit { try loadGrant(in: studyDirectory) }
    }

    func save(_ consent: SyncRelaunchConsent, in studyDirectory: URL, fence: WriteFence) -> Task<Void, any Error> {
        Self.submit { try saveGrant(consent, in: studyDirectory, fence: fence) }
    }

    func revoke(in studyDirectory: URL) -> Task<Void, any Error> {
        Self.submit { try revokeGrant(in: studyDirectory) }
    }

    static func submit<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) -> Task<Value, any Error> {
        let (responses, reply) = AsyncStream<Result<Value, any Error>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // Enqueue now, not when an awaiting task happens to run. Withdrawal must follow every earlier save.
        queue.async {
            reply.yield(Result(catching: operation))
            reply.finish()
        }
        return Task {
            var iterator = responses.makeAsyncIterator()
            guard let result = await iterator.next() else { throw CancellationError() }
            return try result.get()
        }
    }

    private func loadGrant(in studyDirectory: URL) throws -> SyncRelaunchConsent? {
        let url = anchorURL(in: studyDirectory)
        guard let bytes = try readIfPresent(url) else { return nil }
        guard let anchor = try? JSONDecoder().decode(UUID.self, from: bytes) else { throw Failure.invalidGrant }
        guard let saved = try secure.read() else { return nil }
        guard let grant = try? JSONDecoder().decode(Grant.self, from: saved),
              grant.anchor == anchor, grant.anchorFile == (try Self.fileIdentity(url)),
              grant.installation == (try installationIdentity()) else { throw Failure.invalidGrant }
        return grant.consent
    }

    private func saveGrant(_ consent: SyncRelaunchConsent, in studyDirectory: URL, fence: WriteFence) throws {
        try fence.check()
        let installation = try installationIdentity()
        let url = anchorURL(in: studyDirectory)
        var directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try checkAnchorDirectory(directory)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        let anchor = UUID()
        // The new anchor cannot authorize the old item. Only a successful final insertion commits consent.
        #if os(iOS)
        try JSONEncoder().encode(anchor).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try JSONEncoder().encode(anchor).write(to: url, options: .atomic)
        #endif
        let grant = Grant(anchor: anchor, anchorFile: try Self.fileIdentity(url), installation: installation, consent: consent)
        try fence.check()
        try secure.remove()
        try fence.check()
        try secure.insert(JSONEncoder().encode(grant))
        try fence.check()
    }

    private func revokeGrant(in studyDirectory: URL) throws {
        let anchorRemoved: Bool
        do {
            let url = anchorURL(in: studyDirectory)
            try checkAnchorDirectory(url.deletingLastPathComponent())
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.invalidGrant }
            try FileManager.default.removeItem(at: url)
            anchorRemoved = true
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            anchorRemoved = true
        } catch {
            anchorRemoved = false
        }
        do {
            try secure.remove()
        } catch {
            // Either half is necessary to resume. A missing anchor also works while the keychain is locked.
            guard anchorRemoved else { throw Failure.revokedNeitherCopy }
        }
    }

    private func anchorURL(in directory: URL) -> URL {
        directory.appendingPathComponent("private-sync-relaunch-v1", isDirectory: true)
            .appendingPathComponent("anchor.json", isDirectory: false)
    }

    private func readIfPresent(_ url: URL) throws -> Data? {
        do {
            try checkAnchorDirectory(url.deletingLastPathComponent())
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.invalidGrant }
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func checkAnchorDirectory(_ directory: URL) throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw Failure.invalidGrant }
    }

    private static func fileIdentity(_ url: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let inode = attributes[.systemFileNumber] as? NSNumber else {
            throw Failure.noInstallationIdentity
        }
        let volume = try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return StudyStore.digest([url.path, volume ?? "", inode.stringValue].joined(separator: "\n"))
    }

    static var system: Self? {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        let service = "\(bundleID).private-sync-relaunch-v1"
        @Sendable func query() -> [String: Any] {
            let context = LAContext()
            context.interactionNotAllowed = true
            // Omitting kSecAttrSynchronizable selects only non-synchronizing items.
            return [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: "device-consent",
                kSecUseDataProtectionKeychain as String: true,
                kSecUseAuthenticationContext as String: context
            ]
        }
        return Self(secure: SecureStorage(read: {
            var attributes = query()
            attributes[kSecReturnData as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(attributes as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess else { throw Failure.keychain(status) }
            guard let data = result as? Data else { throw Failure.invalidGrant }
            return data
        }, insert: { data in
            var attributes = query()
            #if os(iOS)
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
            #else
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            #endif
            attributes[kSecValueData as String] = data
            let status = SecItemAdd(attributes as CFDictionary, nil)
            guard status == errSecSuccess else { throw Failure.keychain(status) }
        }, remove: {
            let status = SecItemDelete(query() as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain(status) }
        }), installationIdentity: {
            let root = Bundle.main.bundleURL.resolvingSymlinksInPath()
            guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
                throw Failure.noInstallationIdentity
            }
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
            return StudyStore.digest([try fileIdentity(root), try fileIdentity(executable), version, build].joined(separator: "\n"))
        })
    }
}
