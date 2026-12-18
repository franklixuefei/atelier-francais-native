import AtelierCloud
import Foundation
import zlib

enum CourseRecordPayload {
    // ATCR v1: big-endian JSON size and zlib stream. V2 inserts one 32-byte Share seal before the stream.
    private static let magic = Data("ATCR".utf8)
    private static let legacyVersion: UInt8 = 1
    private static let receiptVersion: UInt8 = 2
    private static let headerBytes = 9
    private static let sealBytes = 32
    private static let maximumDecodedBytes = 8 * 1_024 * 1_024

    struct Checked: Sendable {
        let replica: Replica
        let epoch: String
        var revision: CloudRevision { record.revision }
        fileprivate let record: VersionedRecord
        fileprivate let seal: Data?

        func belongs(to membership: LearnerSyncMembership) -> Bool { membership.covers(record) }
        func containsSeal(_ candidate: Data) -> Bool { seal == candidate }
    }

    struct Update: Sendable {
        let payload: Data
        let predecessor: CloudRevision
    }

    static func encode(_ replica: Replica) throws -> Data {
        try encode(replica, seal: nil)
    }

    static func encodeShare(_ replica: Replica, commitment: EarlierShareCommitment) throws -> Data {
        try encode(replica, seal: commitment.seal)
    }

    static func checked(_ record: VersionedRecord, membership: LearnerSyncMembership,
                        curriculum: Curriculum, apple: CloudProjection.AppleCatalog) throws -> Checked {
        guard membership.covers(record) else { throw CloudFailure.revisionMismatch }
        let (replica, seal) = try checkedPayload(record, curriculum: curriculum, apple: apple)
        return Checked(replica: replica, epoch: try replica.get("progress/epoch") ?? "initial", record: record, seal: seal)
    }

    static func checkedPayload(_ record: VersionedRecord, curriculum: Curriculum,
                               apple: CloudProjection.AppleCatalog, local: Replica = Replica()) throws -> (Replica, Data?) {
        guard record.revision.key == "learner" else { throw CloudFailure.revisionMismatch }
        guard record.schemaVersion == CloudProjection.appleCourseSchema else { throw CloudFailure.malformedRecord }
        let (replica, seal) = try decoded(record.payload, allowReceipt: true)
        _ = try CloudProjection.receive(replica, curriculum: curriculum, local: local, schemaVersion: record.schemaVersion, apple: apple)
        return (replica, seal)
    }

    static func encodeOrdinaryUpdate(_ replica: Replica, against checked: Checked, membership: LearnerSyncMembership,
                                     curriculum: Curriculum, apple: CloudProjection.AppleCatalog) throws -> Update {
        guard checked.belongs(to: membership), (try replica.get("progress/epoch", as: String.self) ?? "initial") == checked.epoch else {
            throw CloudFailure.revisionMismatch
        }
        guard checked.replica.entries.allSatisfy({ key, prior in
            guard let next = replica.entries[key] else { return false }
            return next == prior || next.stamp > prior.stamp
        }) else { throw CloudFailure.malformedRecord }
        _ = try CloudProjection.receive(replica, curriculum: curriculum, local: Replica(), schemaVersion: checked.record.schemaVersion, apple: apple)
        return Update(payload: try encode(replica, seal: checked.seal), predecessor: checked.revision)
    }

    private static func encode(_ replica: Replica, seal: Data?) throws -> Data {
        let json = try JSONEncoder().encode(replica)
        let limit = CloudProjection.appleCourseLimit
        guard json.count <= maximumDecodedBytes else { throw CloudFailure.payloadTooLarge }
        if seal == nil, json.count <= limit { return json }
        if let seal, seal.count != sealBytes || seal.allSatisfy({ $0 == 0 }) { throw CloudFailure.malformedRecord }

        var body = Data(count: limit - headerBytes - (seal?.count ?? 0))
        var written = uLongf(body.count)
        let status = body.withUnsafeMutableBytes { output in
            json.withUnsafeBytes { input in
                guard let destination = output.bindMemory(to: UInt8.self).baseAddress,
                      let source = input.bindMemory(to: UInt8.self).baseAddress else { return Z_STREAM_ERROR }
                return compress2(destination, &written, source, uLong(input.count), Z_DEFAULT_COMPRESSION)
            }
        }
        if status == Z_BUF_ERROR { throw CloudFailure.payloadTooLarge }
        guard status == Z_OK, written > 0 else { throw CloudFailure.malformedRecord }
        var frame = magic
        frame.append(seal == nil ? legacyVersion : receiptVersion)
        var count = UInt32(json.count).bigEndian
        withUnsafeBytes(of: &count) { frame.append(contentsOf: $0) }
        if let seal { frame.append(seal) }
        frame.append(contentsOf: body.prefix(Int(written)))
        return frame
    }

    // A replica-only reader must not discard a receipt and then write the record back.
    static func decode(_ payload: Data) throws -> Replica {
        try decoded(payload, allowReceipt: false).0
    }

    private static func decoded(_ payload: Data, allowReceipt: Bool) throws -> (Replica, Data?) {
        guard payload.count <= CloudProjection.appleCourseLimit else { throw CloudFailure.payloadTooLarge }
        let json: Data
        let seal: Data?
        if payload.starts(with: magic) {
            let version = payload.dropFirst(magic.count).first
            if version == legacyVersion {
                seal = nil
            } else if allowReceipt, version == receiptVersion, payload.count > headerBytes + sealBytes {
                let bytes = Data(payload.dropFirst(headerBytes).prefix(sealBytes))
                guard !bytes.allSatisfy({ $0 == 0 }) else { throw CloudFailure.malformedRecord }
                seal = bytes
            } else {
                throw CloudFailure.malformedRecord
            }
            json = try unframe(payload, bodyOffset: headerBytes + (seal?.count ?? 0))
        } else {
            json = payload
            seal = nil
        }
        do {
            return (try JSONDecoder().decode(Replica.self, from: json), seal)
        } catch is DecodingError {
            throw CloudFailure.malformedRecord
        }
    }

    private static func unframe(_ payload: Data, bodyOffset: Int) throws -> Data {
        guard payload.count > bodyOffset else { throw CloudFailure.malformedRecord }
        let count = payload.dropFirst(magic.count + 1).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard count > 0 else { throw CloudFailure.malformedRecord }
        guard count <= maximumDecodedBytes else { throw CloudFailure.payloadTooLarge }

        var json = Data(count: count)
        var produced = uLongf(count)
        let compressedBytes = payload.count - bodyOffset
        var consumed = uLong(compressedBytes)
        let status = json.withUnsafeMutableBytes { output in
            payload.withUnsafeBytes { input in
                guard let destination = output.bindMemory(to: UInt8.self).baseAddress,
                      let source = input.bindMemory(to: UInt8.self).baseAddress else { return Z_STREAM_ERROR }
                return uncompress2(destination, &produced, source.advanced(by: bodyOffset), &consumed)
            }
        }
        guard status == Z_OK, produced == count, consumed == compressedBytes else { throw CloudFailure.malformedRecord }
        return json
    }
}
