import AtelierCloud
import Foundation

enum PrivateCloudProfile {
    static let key = "learner"
    static let schema = 4

    case legacy(Replica, schema: Int)
    case active(UUID, Replica)
    case deleted

    init(record: VersionedRecord) throws {
        let decoder = JSONDecoder()
        if CloudProjection.readableSchemas.contains(record.schemaVersion) {
            self = .legacy(try decoder.decode(Replica.self, from: record.payload), schema: record.schemaVersion)
            return
        }
        guard record.schemaVersion == Self.schema else { throw PrivateCloudError.unsupported }
        let envelope = try decoder.decode(Envelope.self, from: record.payload)
        switch envelope.state {
        case .active:
            guard let generation = envelope.generation, let projection = envelope.projection else {
                throw PrivateCloudError.invalidRecord
            }
            self = .active(generation, projection)
        case .deleted:
            guard envelope.generation == nil, envelope.projection == nil else { throw PrivateCloudError.invalidRecord }
            self = .deleted
        }
    }

    func payload() throws -> Data {
        let envelope: Envelope
        switch self {
        case .active(let generation, let projection):
            envelope = Envelope(state: .active, generation: generation, projection: projection)
        case .deleted:
            envelope = Envelope(state: .deleted, generation: nil, projection: nil)
        case .legacy:
            throw PrivateCloudError.invalidRecord
        }
        return try JSONEncoder().encode(envelope)
    }

    private struct Envelope: Codable {
        enum State: String, Codable { case active, deleted }
        let state: State
        let generation: UUID?
        let projection: Replica?
    }
}

struct PrivateDeletionIntent: Codable, Equatable {
    enum Target: Codable, Equatable {
        case active(UUID)
        case legacy
        case missing
        case alreadyDeleted
    }

    enum Resolution: String, Codable {
        case deleted
        case superseded
    }

    let target: Target
    var resolution: Resolution?

    init(observed: PrivateCloudProfile?) {
        switch observed {
        case .active(let generation, _): target = .active(generation)
        case .legacy: target = .legacy
        case .deleted: target = .alreadyDeleted
        case nil: target = .missing
        }
    }

    init(generation: UUID) { target = .active(generation) }

    func permitsFence(of observed: PrivateCloudProfile?) -> Bool {
        switch (target, observed) {
        case (.active(let target), .active(let current, _)): target == current
        case (.legacy, .legacy), (.missing, nil): true
        default: false
        }
    }

    func observedResolution(_ observed: PrivateCloudProfile?) -> Resolution? {
        switch (target, observed) {
        case (_, .deleted): .deleted
        case (.active(let previous), .active(let current, _)) where previous != current: .superseded
        case (.alreadyDeleted, .active), (.legacy, .active), (.missing, .active),
             (.alreadyDeleted, .legacy), (.active, .legacy), (.missing, .legacy): .superseded
        default: nil
        }
    }
}

enum PrivateEnrollment: Equatable {
    case firstProfile, startAfterDeletion, join
}

enum PrivateDeletionStatus: Equatable {
    case idle, checking, pending, localCleanup, deleted, superseded, revocationCleanup, revoked, notStarted
}

enum PrivateCloudError: LocalizedError {
    case unsupported, invalidRecord, missingRecord, profileChanged, busy

    var errorDescription: String? {
        switch self {
        case .unsupported: "This iCloud profile uses an unsupported version. Nothing was overwritten."
        case .invalidRecord: "The iCloud profile could not be verified. Nothing was overwritten."
        case .missingRecord: "The iCloud record is missing. Atelier won’t recreate it or restore old work automatically."
        case .profileChanged: "The iCloud profile changed. This operation did not apply to the new profile."
        case .busy: "The iCloud profile is still changing. Try again."
        }
    }
}
