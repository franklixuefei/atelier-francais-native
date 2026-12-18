import Foundation

struct StudyResetReceipt: Codable, Equatable, Sendable {
    let previousEpoch: String
    let epoch: String
    let sequence: Int64
}

struct StudyResetState: Codable, Equatable {
    var pendingOrdinaryWrite = false
    var awaitingChoice: StudyResetReceipt?
    var attemptedReset: StudyResetReceipt?
    // An admitted Reset may still arrive after the learner stops checking.
    var dismissedReset: StudyResetReceipt?
}

struct StudyResetStateFile {
    let url: URL

    func load() throws -> StudyResetState {
        do { return try JSONDecoder().decode(StudyResetState.self, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return StudyResetState()
        }
    }

    func save(_ state: StudyResetState) throws {
        if state != StudyResetState() {
            try JSONEncoder().encode(state).write(to: url, options: .atomic)
        } else if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func clearAttempt(_ receipt: StudyResetReceipt) throws {
        var state = try load()
        guard state.attemptedReset == receipt else { return }
        state.attemptedReset = nil
        try save(state)
    }
}

struct LocalStudyReset: Codable {
    let localEpoch: String
    let precedingEpoch: String
}

enum StudyResetPolicy {
    static let epochKey = "progress/epoch"
    static let receiptKey = "progress/apple-reset"

    static func epoch(in wire: Replica) throws -> String {
        try wire.get(epochKey) ?? "initial"
    }

    static func receipt(in wire: Replica) throws -> StudyResetReceipt? {
        guard let entry = wire.entries[receiptKey] else { return nil }
        guard let receipt: StudyResetReceipt = try wire.get(receiptKey),
              let epochEntry = wire.entries[epochKey],
              try epoch(in: wire) == receipt.epoch,
              UUID(uuidString: receipt.epoch)?.uuidString == receipt.epoch,
              receipt.previousEpoch != receipt.epoch, receipt.sequence > 0,
              receipt.previousEpoch == "initial" || UUID(uuidString: receipt.previousEpoch)?.uuidString == receipt.previousEpoch,
              entry.stamp > epochEntry.stamp, entry.stamp.device == epochEntry.stamp.device
        else { throw ContentError.invalid }
        return receipt
    }

    static func canAdvance(from accepted: Replica, to remote: Replica) throws -> Bool {
        guard let next = try receipt(in: remote), let nextStamp = remote.entries[receiptKey]?.stamp else { return false }
        let previous = try receipt(in: accepted)
        let previousSequence = previous?.sequence ?? 0
        let earlierEpoch = try epoch(in: accepted)
        guard next.sequence > previousSequence,
              next.epoch != earlierEpoch,
              next.sequence != previousSequence + 1 || next.previousEpoch == earlierEpoch,
              accepted.entries.values.allSatisfy({ nextStamp > $0.stamp || retainsAcrossReset($0.key) })
        else { return false }
        return accepted.entries.values.filter { retainsAcrossReset($0.key) }.allSatisfy { old in
            guard let current = remote.entries[old.key] else { return false }
            return current.stamp > old.stamp || current == old
        }
    }

    static func makeReset(of remote: Replica, device: String) throws -> (wire: Replica, receipt: StudyResetReceipt) {
        let previous = try receipt(in: remote)
        let (sequence, overflow) = (previous?.sequence ?? 0).addingReportingOverflow(1)
        guard !overflow else { throw ContentError.invalid }
        let receipt = StudyResetReceipt(previousEpoch: try epoch(in: remote), epoch: UUID().uuidString, sequence: sequence)
        // Stamp against the full predecessor, before removing the retired study records.
        var wire = remote
        try wire.set(epochKey, receipt.epoch, device: device)
        try wire.set(receiptKey, receipt, device: device)
        if let entry = wire.entries[receiptKey] { wire.entries[receiptKey] = try CloudProjection.replacing(entry, with: receipt) }
        wire.entries = wire.entries.filter { retainsAcrossReset($0.key) || $0.key == epochKey || $0.key == receiptKey }
        return (wire, receipt)
    }

    static func retainsAcrossReset(_ key: String) -> Bool {
        key.hasPrefix("saved/") || key == CloudProjection.applePathPreference ||
            (CloudProjection.preferences.contains(key) && key != epochKey && key != "pref/path")
    }

    static func containsLocalOnlyWork(_ local: Replica, study: String) throws -> Bool {
        let prefix = study + "/"
        for entry in local.entries.values where entry.key.hasPrefix(prefix) && entry.value != nil {
            let key = entry.key
            let parts = key.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
            guard let kind = parts.first else { continue }
            switch kind {
            case "work" where parts.count >= 4:
                if parts[2] == "reading" { return true }
                if parts[2] == "verbs", parts[3] == "draft", parts.count == 5,
                   local.entries["\(prefix)work/\(parts[1])/verbs/\(parts[4])"]?.value == nil,
                   try hasText(key, in: local) { return true }
            case "drill":
                if key.contains("/answer/") { return true }
                if key.contains("/draft/"), try hasText(key, in: local) { return true }
            case "reader" where key.contains("/text/self/"):
                if try hasText(key, in: local) { return true }
            case "mistake", "reading", "readingSeed":
                return true
            default: break
            }
        }
        return false
    }

    private static func hasText(_ key: String, in local: Replica) throws -> Bool {
        guard let text: String = try local.get(key) else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
