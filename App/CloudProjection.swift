import AtelierCloud
import CryptoKit
import Foundation
import AtelierSpeech

// Adapter between the study replica and the private-cloud wire schema.
// Course text, personal material, answer strings and generated readings never cross it.
struct CloudPlan: Codable {
    var id: String
    var date: String
    var pathID: String
    var lessonID: String
    var revision: Int
    var wordIDs: [String]
    var prompts: [VerbPrompt]
    var vocabGoal: Int
    var verbGoal: Int
    var lessonFingerprint: String? = nil
}
struct CheckedOutcome: Codable { var correct: Bool }
struct EarlierShareContext: Equatable, Sendable {
    let verification: UUID
    let consent: UUID
    let profile: UUID
    let memberProfileID: String
    let epoch: String
    let revision: CloudRevision
    let membership: LearnerSyncMembership

    init(verification: UUID, consent: UUID, profile: UUID, memberProfileID: String, epoch: String,
         revision: CloudRevision, membership: LearnerSyncMembership,
         profileIDFor: (LearnerSyncMembership) -> String) throws {
        guard memberProfileID.hasPrefix("icloud-member-v1/"), memberProfileID != membership.scopeID,
              profileIDFor(membership) == memberProfileID, revision.identity != nil else { throw EarlierShareError.wrongContext }
        self.verification = verification
        self.consent = consent
        self.profile = profile
        self.memberProfileID = memberProfileID
        self.epoch = epoch
        self.revision = revision
        self.membership = membership
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.verification == rhs.verification && lhs.consent == rhs.consent && lhs.profile == rhs.profile &&
            lhs.memberProfileID == rhs.memberProfileID && lhs.epoch == rhs.epoch && lhs.membership == rhs.membership &&
            lhs.revision.isSameVersion(as: rhs.revision)
    }
}

enum EarlierShareDecision { case decline, confirm }

enum EarlierShareError: LocalizedError, Equatable {
    case wrongContext
    case staleProposal
    case invalidConfirmation

    var errorDescription: String? {
        switch self {
        case .wrongContext: "The iCloud study profile no longer matches. Earlier work is still kept on this device."
        case .staleProposal: "The study record or your selected work changed. Review it again before sharing."
        case .invalidConfirmation: "iCloud did not confirm the exact share. Earlier work is still kept on this device."
        }
    }
}

struct EarlierShareChange: Equatable, Sendable {
    enum Kind: Sendable { case preference, bookmark, assignment, assignmentChange, review, activity, outcome, todayActivity, nextLesson }

    let kind: Kind
    let before: Entry?
    let after: Entry
}

struct EarlierShareProposal: Sendable {
    let changes: [EarlierShareChange]
    let unavailableKeys: [String]
    fileprivate let context: EarlierShareContext
    fileprivate let predecessor: Replica
    fileprivate let outgoing: Replica
}

struct EarlierShareWrite: Sendable {
    let payload: Data
    let pending: PendingEarlierShare
    var predecessorRevision: CloudRevision { proposal.context.revision }
    fileprivate let proposal: EarlierShareProposal
}

struct EarlierShareCommitment: Sendable {
    fileprivate let bytes: Data
    var seal: Data { bytes }
}

struct PendingEarlierShare: Codable, Sendable {
    private static let digestBytes = 32
    private static let maximumEntries = 20_000
    fileprivate let format: UInt8
    fileprivate let binding: Data
    fileprivate let predecessor: Data
    fileprivate let entryTags: Data
    fileprivate let secret: Data

    static func restore(_ encoded: Data) throws -> Self {
        let tagBytes = digestBytes * maximumEntries
        guard encoded.count <= (tagBytes + 2) / 3 * 4 + 1024 else { throw EarlierShareError.invalidConfirmation }
        let pending = try JSONDecoder().decode(Self.self, from: encoded)
        _ = try pending.checkedTags()
        return pending
    }

    fileprivate func checkedTags() throws -> Set<Data> {
        let width = Self.digestBytes
        guard format == 1 || format == 2, binding.count == width, predecessor.count == width, secret.count == width,
              !entryTags.isEmpty, entryTags.count.isMultiple(of: width), entryTags.count <= width * Self.maximumEntries
        else { throw EarlierShareError.invalidConfirmation }
        var tags: Set<Data> = []
        var previous: Data?
        for offset in stride(from: 0, to: entryTags.count, by: width) {
            let tag = entryTags.subdata(in: offset ..< offset + width)
            if let previous, !previous.lexicographicallyPrecedes(tag) { throw EarlierShareError.invalidConfirmation }
            tags.insert(tag)
            previous = tag
        }
        return tags
    }

    fileprivate func commitment() -> EarlierShareCommitment {
        EarlierShareCommitment(bytes: authenticate(Data("atelier-explicit-share-receipt-v2".utf8) + binding + predecessor + entryTags))
    }

    fileprivate func tag(_ entry: Entry) throws -> Data {
        try authenticate(Data("atelier-explicit-share-entry-v1".utf8) + CloudProjection.canonicalJSON(entry))
    }

    private func authenticate(_ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: secret)))
    }
}

struct AppleRejoinHold: Codable, Equatable, Sendable {
    let scope: String
    let epoch: String
    let schemaVersion: Int
    let stamps: [String: Stamp]

    func matching(_ local: Replica) -> Set<String> {
        Set(stamps.keys.filter { local.entries[$0]?.stamp == stamps[$0] })
    }

    func keepingLocal(_ local: Replica, outOf incoming: Replica, additionally localOnlyKeys: Set<String> = []) -> Replica {
        let held = matching(local).union(localOnlyKeys)
        var projected = Replica(entries: incoming.entries.filter { key, _ in
            if key.hasPrefix("saved-origin/") {
                return !held.contains("saved/" + key.dropFirst("saved-origin/".count))
            }
            return !held.contains(key)
        })
        if projected.entries.count != incoming.entries.count, let stamp = incoming.entries.values.map(\.stamp).max() {
            let key = "apple-sync/observed-clock"
            projected.entries[key] = Entry(key: key, stamp: stamp, value: nil)
        }
        return projected
    }
}

enum CloudProjection {
    static let schema = 3
    static let readableSchemas = [2, schema]
    static let appleCourseSchema = 4
    static let appleCourseLimit = 512 * 1_024
    static let applePathPreference = "pref/appleCoursePath"
    private static let epochKey = "progress/epoch"
    static let preferences = Set(["pref/language", "pref/theme", DailyGoal.vocabulary.rawValue, DailyGoal.conjugation.rawValue, "pref/path", "pref/rate", epochKey])

    struct AppleCatalog: Sendable {
        let lessons: [String: Lesson]
        let paths: [String: LearningPath]
        let words: [String: Word]

        init(curriculum: Curriculum, bundled: BundledCourseCatalog) throws {
            lessons = Dictionary(uniqueKeysWithValues: (curriculum.lessons + bundled.lessons).map { ($0.id, $0) })
            paths = Dictionary(uniqueKeysWithValues: (curriculum.paths + bundled.paths).map { ($0.id, $0) })
            var wordsByID: [String: Word] = [:]
            for word in curriculum.words + bundled.lessons.flatMap(\.words) {
                if let previous = wordsByID.updateValue(word, forKey: word.id), previous != word {
                    throw ContentError.invalid
                }
            }
            words = wordsByID
        }
    }

    struct AppleNextLesson: Codable, Hashable {
        let pathID: String
        let lessonID: String
        let revision: Int
        let lessonFingerprint: String
    }

    struct AppleNextDecision: Codable {
        static let maximumObserved = 256
        let destination: AppleNextLesson
        let supersedes: [String]
        var notBefore: String? = nil
    }

    private struct AppleNextIdentity: Encodable {
        let key: String
        let stamp: Stamp
        let decision: AppleNextDecision
    }

    static func appleNextHeads(on date: String, study: String, in state: Replica) throws -> [String: AppleNextDecision] {
        let prefix = "\(study)/apple-next/"
        var choices: [String: AppleNextDecision] = [:]
        var observed: Set<String> = []
        for entry in state.entries.values where entry.key.hasPrefix(prefix + date + "/") {
            let (identity, _) = try checkedAppleNext(entry, prefix: prefix, in: state)
            let id = try publicFingerprint(identity)
            choices[id] = identity.decision
            observed.formUnion(identity.decision.supersedes)
        }
        return choices.filter { !observed.contains($0.key) }
    }

    private static func checkedAppleNext(_ entry: Entry, prefix: String, in state: Replica)
        throws -> (AppleNextIdentity, canonical: Entry) {
        let parts = entry.key.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), validDate(String(parts[0])), parts[1] == entry.stamp.device
        else { throw ContentError.invalid }
        let decision: AppleNextDecision
        let canonical: Entry
        if parts.count == 2 {
            guard let legacy: AppleNextLesson = try state.get(entry.key) else { throw ContentError.invalid }
            decision = AppleNextDecision(destination: legacy, supersedes: [])
            canonical = try replacing(entry, with: legacy)
        } else {
            guard UUID(uuidString: String(parts[2]))?.uuidString == String(parts[2]),
                  let choice: AppleNextDecision = try state.get(entry.key),
                  choice.supersedes.count <= AppleNextDecision.maximumObserved,
                  choice.supersedes == Set(choice.supersedes).sorted(),
                  choice.supersedes.allSatisfy({ id in
                      id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                  }) else { throw ContentError.invalid }
            decision = choice
            canonical = try replacing(entry, with: choice)
        }
        if let notBefore = decision.notBefore {
            guard !decision.supersedes.isEmpty, validDate(notBefore), notBefore > parts[0] else { throw ContentError.invalid }
        }
        // Include the exact key and stamp so a legacy slot overwritten concurrently is not superseded.
        return (AppleNextIdentity(key: entry.key, stamp: entry.stamp, decision: decision), canonical)
    }

    struct AppleBookmark: Codable, Equatable {
        let identity: String
        let saved: Bool
    }

    enum AppleTodayActivity: String, Codable {
        case vocab, text, verbs

        var activity: Activity {
            switch self {
            case .vocab: .vocab
            case .text: .text
            case .verbs: .verbs
            }
        }

        static func key(study: String, planID: String) -> String {
            "\(study)/apple-today-activity/\(planID)"
        }

        func applies(to plan: DayPlan) -> Bool {
            switch self {
            case .vocab: !plan.words.isEmpty
            case .text: true
            case .verbs: !plan.prompts.isEmpty
            }
        }
    }

    struct AppleActivity: Codable, Equatable {
        enum Item: Codable, Hashable {
            case verb(String)
            case lessonText

            var sortKey: String {
                switch self {
                case .verb(let prompt): "verb/\(prompt)"
                case .lessonText: "text"
                }
            }
        }

        static let maximumParents = 64
        let item: Item
        let positive: Bool
        let parents: [String]
    }

    struct AppleActivityRecord {
        let planID: String
        let id: String
        let activity: AppleActivity

        static func heads(_ records: [Self]) -> [Self] {
            let observed = Set(records.flatMap(\.activity.parents))
            return records.filter { !observed.contains($0.id) }
        }
    }

    private static func appleActivityRecord(_ key: String, prefix: String, in replica: Replica) throws -> AppleActivityRecord {
        let parts = key.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty,
              UUID(uuidString: String(parts[1]))?.uuidString == String(parts[1]),
              let activity: AppleActivity = try replica.get(key), activity.parents.count <= AppleActivity.maximumParents,
              activity.parents == Set(activity.parents).sorted() else { throw ContentError.invalid }
        return AppleActivityRecord(planID: String(parts[0]), id: String(parts[1]), activity: activity)
    }

    static func appleActivities(for planID: String, study: String, in replica: Replica) throws -> [AppleActivityRecord] {
        let prefix = "\(study)/apple-activity/"
        return try replica.entries.keys.filter { $0.hasPrefix(prefix + planID + "/") }.map {
            try appleActivityRecord($0, prefix: prefix, in: replica)
        }
    }

    private static func validateAppleActivities(_ events: [AppleActivityRecord]) throws {
        guard events.count <= 4_096 else { throw ContentError.invalid }
        var known: [String: AppleActivityRecord] = [:]
        var parentsNeeded: [String: Int] = [:]
        var children: [String: [String]] = [:]
        var roots: [String] = []
        for event in events {
            guard known.updateValue(event, forKey: event.id) == nil else { throw ContentError.invalid }
        }
        for event in events {
            let parents = event.activity.parents
            parentsNeeded[event.id] = parents.count
            if parents.isEmpty { roots.append(event.id) }
            for id in parents {
                guard let parent = known[id], parent.planID == event.planID, parent.activity.item == event.activity.item
                else { throw ContentError.invalid }
                children[id, default: []].append(event.id)
            }
        }
        var visited = 0
        while let id = roots.popLast() {
            visited += 1
            for child in children[id, default: []] {
                parentsNeeded[child, default: 0] -= 1
                if parentsNeeded[child] == 0 { roots.append(child) }
            }
        }
        guard visited == events.count else { throw ContentError.invalid }
    }

    fileprivate static func canonicalJSON<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func publicFingerprint<Value: Encodable>(_ value: Value) throws -> String {
        try SHA256.hash(data: canonicalJSON(value)).map { String(format: "%02x", $0) }.joined()
    }

    static func appleBookmarkOrigin(for entry: Entry, word: Word, saved: Bool) throws -> Entry {
        let key = "saved-origin/\(word.id)"
        return try replacing(Entry(key: key, stamp: entry.stamp, value: nil),
                             with: AppleBookmark(identity: publicFingerprint(word), saved: saved))
    }

    static func rejoinStamps(in local: Replica, exported: Replica, against accepted: Replica?,
                             retaining prior: AppleRejoinHold?, schemaVersion: Int) throws -> [String: Stamp] {
        let retained = prior?.matching(exported) ?? []
        var stamps = exported.entries.compactMapValues { entry -> Stamp? in
            retained.contains(entry.key) || accepted?.entries[entry.key] != entry ? entry.stamp : nil
        }
        if schemaVersion == appleCourseSchema {
            let study = try validatedStudyPrefix(in: local)
            let prefix = study + "apple-today-activity/"
            for entry in local.entries.values where entry.key.hasPrefix(prefix) && exported.entries[entry.key] == nil {
                let id = String(entry.key.dropFirst(prefix.count))
                if id.hasPrefix(DayPlan.appleCourseIDPrefix), local.entries[study + "plan/" + id] != nil {
                    // A hint without an offer is absent from export, but still predates the new opt-in.
                    stamps[entry.key] = entry.stamp
                }
            }
        }
        guard stamps.count <= 20_000 else { throw ContentError.invalid }
        return stamps
    }

    private enum AppleOutboundIdentity: Hashable {
        case activity(plan: String, item: AppleActivity.Item, id: String)
        case next(day: String, fingerprint: String)
    }

    private struct AppleOutboundNode {
        let key: String
        let identity: AppleOutboundIdentity
        let parents: [AppleOutboundIdentity]
        let scalarKey: String?
    }

    private static func appleOutboundNodes(_ wire: Replica, study: String) throws -> [AppleOutboundNode] {
        let activityPrefix = study + "apple-activity/"
        let nextPrefix = study + "apple-next/"
        return try wire.entries.values.compactMap { entry in
            if entry.key.hasPrefix(activityPrefix) {
                let record = try appleActivityRecord(entry.key, prefix: activityPrefix, in: wire)
                let item = record.activity.item
                let plan = study + "plan/" + record.planID
                let work = study + "work/" + record.planID + "/"
                let scalar: String
                switch item {
                case .lessonText: scalar = work + "text/"
                case .verb(let prompt): scalar = work + "verbs/" + prompt
                }
                return AppleOutboundNode(key: entry.key, identity: .activity(plan: plan, item: item, id: record.id),
                                         parents: record.activity.parents.map { .activity(plan: plan, item: item, id: $0) },
                                         scalarKey: scalar)
            }
            if entry.key.hasPrefix(nextPrefix) {
                let (identity, _) = try checkedAppleNext(entry, prefix: nextPrefix, in: wire)
                let day = nextPrefix + entry.key.dropFirst(nextPrefix.count).prefix(while: { $0 != "/" })
                return try AppleOutboundNode(key: entry.key, identity: .next(day: day, fingerprint: publicFingerprint(identity)),
                                             parents: identity.decision.supersedes.map { .next(day: day, fingerprint: $0) },
                                             scalarKey: nil)
            }
            return nil
        }
    }

    private static func deferAppleDependencies(in eligible: inout Replica, from local: Replica, against accepted: Replica,
                                               study: String, localOnly: inout Set<String>) throws {
        let remoteNodes = try appleOutboundNodes(accepted, study: study)
        var available = Set(remoteNodes.compactMap { node -> AppleOutboundIdentity? in
            if case .activity = node.identity, let localEntry = local.entries[node.key],
               localEntry != accepted.entries[node.key] { return nil }
            return node.identity
        })
        let remoteActivityIDs = Set(remoteNodes.compactMap { node -> String? in
            if case .activity(_, _, let id) = node.identity { return id }
            return nil
        })
        let nodes = try appleOutboundNodes(local, study: study)
        var ready: [Int] = []
        var missing = Array(repeating: 0, count: nodes.count)
        var children: [AppleOutboundIdentity: [Int]] = [:]
        for (index, node) in nodes.enumerated() where eligible.entries[node.key] != nil {
            // The final writer appends decisions; keep any exact accepted legacy slot as an anchor.
            if accepted.entries[node.key] != nil { continue }
            if case .activity(_, _, let id) = node.identity, remoteActivityIDs.contains(id) { continue }
            let unresolved = node.parents.filter { !available.contains($0) }
            if unresolved.isEmpty { ready.append(index) }
            else {
                missing[index] = unresolved.count
                for parent in unresolved { children[parent, default: []].append(index) }
            }
        }
        while let index = ready.popLast() {
            let node = nodes[index]
            guard available.insert(node.identity).inserted else { continue }
            for child in children[node.identity, default: []] {
                missing[child] -= 1
                if missing[child] == 0 { ready.append(child) }
            }
        }
        for node in nodes {
            if let prior = accepted.entries[node.key], prior == local.entries[node.key] { continue }
            if accepted.entries[node.key] != nil || !available.contains(node.identity) {
                eligible.entries.removeValue(forKey: node.key)
                if case .next = node.identity, let prior = accepted.entries[node.key],
                   let current = local.entries[node.key], current.stamp < prior.stamp { continue }
                localOnly.insert(node.key)
                if let scalar = node.scalarKey, eligible.entries.removeValue(forKey: scalar) != nil {
                    // The scalar has no event identity. Keep its accepted value when this item has a private branch.
                    localOnly.insert(scalar)
                }
            }
        }
    }

    static func newChanges(_ local: Replica, against accepted: Replica, holding hold: AppleRejoinHold) throws
        -> (outgoing: Replica, hasLocalOnly: Bool, localOnlyKeys: Set<String>) {
        guard local.entries.count <= 20_000, accepted.entries.count <= 20_000 else { throw ContentError.invalid }
        let withheld = hold.matching(local)
        var localOnly = withheld
        let isAppleCourse = hold.schemaVersion == appleCourseSchema
        let study = "study/\(hold.epoch)/"
        if isAppleCourse {
            guard try validatedStudyPrefix(in: local) == study, try validatedStudyPrefix(in: accepted) == study else {
                throw ContentError.invalid
            }
        }
        var blockedPlans = Set(withheld.compactMap { key -> String? in
            guard local.entries[key]?.value != accepted.entries[key]?.value else { return nil }
            if let marker = PlanMarker.parse(key), marker.kind == .replaces { return marker.planKey }
            return key.contains("/plan/") ? key : nil
        })
        var restrictedVocabulary = Set(withheld.compactMap { key -> String? in
            guard let marker = PlanMarker.parse(key), marker.kind == .moreWords,
                  local.entries[key]?.value != accepted.entries[key]?.value else { return nil }
            return marker.planKey
        })
        var children: [String: [String]] = [:]
        for key in local.entries.keys {
            if isAppleCourse, key.hasPrefix(study + "plan/"), let prior = accepted.entries[key],
               prior.value != local.entries[key]?.value { blockedPlans.insert(key) }
            guard let marker = PlanMarker.parse(key), marker.kind == .replaces,
                  let previous = try local.get(key, as: String.self) else { continue }
            children["\(marker.study)/plan/\(previous)", default: []].append(marker.planKey)
        }
        for key in withheld {
            if let marker = PlanMarker.parse(key), marker.kind == .retired,
               accepted.entries[key]?.value != local.entries[key]?.value {
                blockedPlans.formUnion(children[marker.planKey, default: []])
            }
        }
        func includeDescendants(_ keys: inout Set<String>) {
            var queue = Array(keys)
            while let parent = queue.popLast() {
                for child in children[parent, default: []] where keys.insert(child).inserted { queue.append(child) }
            }
        }
        includeDescendants(&blockedPlans)
        includeDescendants(&restrictedVocabulary)

        var eligible = local
        for key in local.entries.keys {
            if withheld.contains(key) {
                eligible.entries.removeValue(forKey: key)
                continue
            }
            let parts = key.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 4, parts[0] == "study" else { continue }
            let study = "\(parts[0])/\(parts[1])"
            let planKey: String?
            if parts[2] == "selected", let id = try local.get(key, as: String.self) {
                planKey = "\(study)/plan/\(id)"
            } else if ["plan", "work", "last", "touched", "apple-activity", "apple-today-activity"].contains(parts[2]) {
                planKey = "\(study)/plan/\(parts[3])"
            } else {
                planKey = PlanMarker.parse(key)?.planKey
            }
            if let planKey, blockedPlans.contains(planKey) {
                eligible.entries.removeValue(forKey: key)
                localOnly.insert(key)
            } else if let planKey, restrictedVocabulary.contains(planKey), parts.count >= 6,
                      parts[2] == "work", parts[4] == "vocab",
                      try local.get(planKey, as: CloudPlan.self)?.wordIDs.contains(parts.dropFirst(5).joined(separator: "/")) != true {
                eligible.entries.removeValue(forKey: key)
                localOnly.insert(key)
            }
        }
        var outgoing = accepted
        guard isAppleCourse else {
            outgoing.merge(eligible)
            guard outgoing.entries.count <= 20_000 else { throw ContentError.invalid }
            return (outgoing, !localOnly.isEmpty, localOnly)
        }
        try deferAppleDependencies(in: &eligible, from: local, against: accepted, study: study, localOnly: &localOnly)
        let hintPrefix = study + "apple-today-activity/"
        let hints = eligible.entries.keys.filter { $0.hasPrefix(hintPrefix) }.compactMap { eligible.entries.removeValue(forKey: $0) }
        outgoing.merge(eligible)
        let offered = appleOfferedPlanIDs(outgoing)
        let planPrefix = study + "plan/"
        for key in eligible.entries.keys where key.hasPrefix(planPrefix) && accepted.entries[key] == nil {
            if !offered.contains(String(key.dropFirst(planPrefix.count))) {
                outgoing.entries.removeValue(forKey: key)
                localOnly.insert(key)
            }
        }
        for hint in hints {
            let id = String(hint.key.dropFirst(hintPrefix.count))
            let key = planPrefix + id
            if offered.contains(id), let plan = outgoing.entries[key], plan.value == local.entries[key]?.value {
                outgoing.merge(hint)
            } else {
                localOnly.insert(hint.key)
            }
        }
        guard outgoing.entries.count <= 20_000 else { throw ContentError.invalid }
        return (outgoing, !localOnly.isEmpty, localOnly)
    }

    static func proposeEarlierShare(selecting keys: Set<String>? = nil, in local: Replica, against predecessor: CourseRecordPayload.Checked,
                                    holding hold: AppleRejoinHold, context: EarlierShareContext,
                                    curriculum: Curriculum, apple: AppleCatalog) throws -> EarlierShareProposal {
        try checkEarlierShareContext(context, hold: hold, local: local)
        try checkEarlierShareObservation(predecessor, context: context)
        let accepted = predecessor.replica
        let schema = appleCourseSchema
        let projected = try export(local, curriculum: curriculum, apple: apple)
        let requested = keys ?? hold.matching(local)
        let held = hold.matching(projected)
        let study = "study/\(hold.epoch)/"
        var candidates: [String: EarlierShareChange.Kind] = [:]
        for key in requested.intersection(held) {
            guard let entry = projected.entries[key], let kind = earlierShareKind(for: key, study: study)
            else { continue }
            if let prior = accepted.entries[key],
               prior.stamp >= entry.stamp || prior.value == entry.value { continue }
            candidates[key] = kind
        }

        func permitted(_ selection: [String: EarlierShareChange.Kind]) throws -> Replica {
            let mask = AppleRejoinHold(scope: hold.scope, epoch: hold.epoch, schemaVersion: schema,
                                       stamps: projected.entries.compactMapValues { selection[$0.key] == nil ? $0.stamp : nil })
            return try newChanges(projected, against: accepted, holding: mask).outgoing
        }

        var outgoing = try permitted(candidates)
        if candidates.values.contains(.nextLesson) {
            let excluded = try unreviewedNextAncestors(in: projected, outgoing: outgoing, study: study).intersection(candidates.keys)
            if !excluded.isEmpty {
                for key in excluded { candidates.removeValue(forKey: key) }
                outgoing = try permitted(candidates)
            }
        }
        _ = try receive(outgoing, curriculum: curriculum, local: Replica(), schemaVersion: schema, apple: apple)
        let changes = try outgoing.entries.keys.sorted().compactMap { key -> EarlierShareChange? in
            let before = accepted.entries[key]
            guard outgoing.entries[key] != before else { return nil }
            guard let kind = candidates[key], let after = outgoing.entries[key], after == projected.entries[key]
            else { throw ContentError.invalid }
            return EarlierShareChange(kind: kind, before: before, after: after)
        }
        return EarlierShareProposal(changes: changes, unavailableKeys: requested.subtracting(changes.map(\.after.key)).sorted(),
                                    context: context, predecessor: accepted, outgoing: outgoing)
    }

    static func confirmEarlierShare(_ proposal: EarlierShareProposal, decision: EarlierShareDecision, in local: Replica,
                                    against predecessor: CourseRecordPayload.Checked, holding hold: AppleRejoinHold, context: EarlierShareContext,
                                    curriculum: Curriculum, apple: AppleCatalog) throws -> EarlierShareWrite? {
        guard decision == .confirm, !proposal.changes.isEmpty else { return nil }
        guard context == proposal.context, predecessor.replica.entries == proposal.predecessor.entries else {
            throw EarlierShareError.staleProposal
        }
        let fresh = try proposeEarlierShare(selecting: Set(proposal.changes.map(\.after.key)), in: local, against: predecessor,
                                           holding: hold, context: context, curriculum: curriculum, apple: apple)
        guard fresh.changes == proposal.changes, fresh.outgoing.entries == proposal.outgoing.entries else {
            throw EarlierShareError.staleProposal
        }
        let binding = try earlierShareBinding(context)
        guard let predecessorIdentity = context.revision.identity else { throw EarlierShareError.wrongContext }
        let predecessorDigest = try shareDigest(predecessorIdentity)
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let seed = PendingEarlierShare(format: 2, binding: binding, predecessor: predecessorDigest,
                                       entryTags: Data(), secret: secret)
        let tags = try proposal.changes.map { try seed.tag($0.after) }.sorted { $0.lexicographicallyPrecedes($1) }
        let pending = PendingEarlierShare(format: 2, binding: binding, predecessor: predecessorDigest,
                                         entryTags: Data(tags.joined()), secret: secret)
        _ = try pending.checkedTags()
        return EarlierShareWrite(payload: try CourseRecordPayload.encodeShare(proposal.outgoing, commitment: pending.commitment()),
                                 pending: pending, proposal: proposal)
    }

    // The result must come from this write's own conditional save, never a later observation.
    static func settleEarlierShare(_ write: EarlierShareWrite, result: CloudSaveResult, in local: Replica,
                                   holding hold: AppleRejoinHold, context: EarlierShareContext,
                                   curriculum: Curriculum, apple: AppleCatalog) throws -> AppleRejoinHold? {
        guard case .saved(let saved) = result else { return nil }
        guard context == write.proposal.context else { throw EarlierShareError.staleProposal }
        try checkEarlierShareContext(context, hold: hold, local: local)
        guard saved.schemaVersion == appleCourseSchema, saved.payload == write.payload, context.membership.covers(saved),
              let before = write.predecessorRevision.identity, let after = saved.revision.identity, before != after
        else { throw EarlierShareError.invalidConfirmation }
        let projected = try export(local, curriculum: curriculum, apple: apple)
        var remaining = hold.stamps
        for change in write.proposal.changes {
            let entry = change.after
            if remaining[entry.key] == entry.stamp, projected.entries[entry.key] == entry {
                remaining.removeValue(forKey: entry.key)
            }
        }
        return AppleRejoinHold(scope: hold.scope, epoch: hold.epoch, schemaVersion: hold.schemaVersion, stamps: remaining)
    }

    // The caller supplies a fresh read and live authority; restored pending evidence only matches a proof.
    static func recoverEarlierShare(_ pending: PendingEarlierShare, from observed: CourseRecordPayload.Checked, in local: Replica,
                                    holding hold: AppleRejoinHold, context: EarlierShareContext,
                                    curriculum: Curriculum, apple: AppleCatalog) throws -> AppleRejoinHold? {
        try checkEarlierShareContext(context, hold: hold, local: local)
        try checkEarlierShareObservation(observed, context: context)
        // Old evidence can be dismissed, not silently reinterpreted as a server-version digest.
        guard pending.format == 2 else { return nil }
        let tags = try pending.checkedTags()
        guard try pending.binding == earlierShareBinding(context) else { throw EarlierShareError.wrongContext }
        guard let identity = context.revision.identity, try pending.predecessor != shareDigest(identity),
              observed.containsSeal(pending.commitment().seal) else { return nil }
        let projected = try export(local, curriculum: curriculum, apple: apple)
        var remaining = hold.stamps
        for key in hold.matching(projected) {
            if let entry = projected.entries[key], tags.contains(try pending.tag(entry)) {
                remaining.removeValue(forKey: key)
            }
        }
        return AppleRejoinHold(scope: hold.scope, epoch: hold.epoch, schemaVersion: hold.schemaVersion, stamps: remaining)
    }

    private struct EarlierShareBinding: Encodable {
        let scope: String
        let key: String
        let version: String
        let generation: String
        let memberProfileID: String
        let epoch: String
    }

    private static func shareDigest<T: Encodable>(_ value: T) throws -> Data {
        try Data(SHA256.hash(data: canonicalJSON(value)))
    }

    private static func earlierShareBinding(_ context: EarlierShareContext) throws -> Data {
        let member = context.membership
        return try shareDigest(EarlierShareBinding(scope: member.scopeID, key: member.key, version: member.version,
                                                  generation: member.generation, memberProfileID: context.memberProfileID,
                                                  epoch: context.epoch))
    }

    private static func checkEarlierShareObservation(_ record: CourseRecordPayload.Checked, context: EarlierShareContext) throws {
        guard record.revision.isSameVersion(as: context.revision), record.epoch == context.epoch,
              record.belongs(to: context.membership) else {
            throw EarlierShareError.staleProposal
        }
    }

    private static func checkEarlierShareContext(_ context: EarlierShareContext, hold: AppleRejoinHold, local: Replica) throws {
        guard hold.scope == context.memberProfileID, context.revision.scopeID == context.membership.scopeID,
              context.revision.key == "learner", context.membership.key == context.revision.key,
              hold.schemaVersion == appleCourseSchema, context.epoch == hold.epoch, hold.stamps.count <= 20_000,
              try validatedStudyPrefix(in: local) == "study/\(hold.epoch)/" else {
            throw EarlierShareError.wrongContext
        }
    }

    private static func earlierShareKind(for key: String, study: String) -> EarlierShareChange.Kind? {
        if key == applePathPreference || (preferences.contains(key) && key != epochKey) { return .preference }
        if key.hasPrefix("saved/") { return .bookmark }
        guard key.hasPrefix(study) else { return nil }
        let parts = key.dropFirst(study.count).split(separator: "/", omittingEmptySubsequences: false)
        switch parts.first {
        case "plan": return .assignment
        case "apple-activity": return .activity
        case "apple-today-activity": return .todayActivity
        case "apple-next": return .nextLesson
        case "work" where parts.count >= 4:
            if parts[2] == "vocab" { return .review }
            if parts[2] == "text" || parts[2] == "verbs" { return .outcome }
            return nil
        default: return PlanMarker.parse(key) == nil ? nil : .assignmentChange
        }
    }

    private static func unreviewedNextAncestors(in local: Replica, outgoing: Replica, study: String) throws -> Set<String> {
        let decisions = try appleOutboundNodes(local, study: study).filter { node in
            if case .next = node.identity { return true }
            return false
        }
        let byIdentity = Dictionary(uniqueKeysWithValues: decisions.map { ($0.identity, $0) })
        var pending = decisions.filter { outgoing.entries[$0.key] != local.entries[$0.key] }.flatMap(\.parents)
        var ancestors: Set<AppleOutboundIdentity> = []
        while let parent = pending.popLast() {
            if ancestors.insert(parent).inserted, let node = byIdentity[parent] { pending.append(contentsOf: node.parents) }
        }
        return Set(ancestors.compactMap { byIdentity[$0]?.key })
    }

    static func export(_ local: Replica, curriculum: Curriculum, apple: AppleCatalog? = nil) throws -> Replica {
        let activeStudyPrefix = try validatedStudyPrefix(in: local)
        var wire = Replica()
        let builtins = Set(curriculum.lessons.map(\.id))
        let paths = apple?.paths ?? Dictionary(uniqueKeysWithValues: curriculum.paths.map { ($0.id, $0) })
        let words = apple?.words ?? Dictionary(uniqueKeysWithValues: curriculum.words.map { ($0.id, $0) })
        var approvedPlans = Set<String>()
        var approvedPlanDates: [String: String] = [:]
        for entry in local.entries.values where entry.key.contains("/plan/") {
            guard let plan: DayPlan = try local.get(entry.key), paths[plan.pathID] != nil else { continue }
            if let apple {
                guard entry.key == "\(activeStudyPrefix)plan/\(plan.id)",
                      plan.id.hasPrefix(DayPlan.appleCourseIDPrefix), apple.lessons[plan.lesson.id] == plan.lesson else { continue }
            } else {
                guard builtins.contains(plan.lesson.id), !plan.id.hasPrefix(DayPlan.appleCourseIDPrefix) else { continue }
            }
            guard DailyGoal.isValid(plan.vocabGoal), DailyGoal.isValid(plan.verbGoal) else { throw ContentError.invalid }
            let descriptor = CloudPlan(id: plan.id, date: plan.date, pathID: plan.pathID, lessonID: plan.lesson.id,
                revision: plan.lesson.revision, wordIDs: plan.words.map(\.id), prompts: plan.prompts,
                vocabGoal: plan.vocabGoal, verbGoal: plan.verbGoal,
                lessonFingerprint: apple == nil ? nil : try publicFingerprint(plan.lesson))
            wire.entries[entry.key] = try replacing(entry, with: descriptor)
            approvedPlans.insert(plan.id)
            approvedPlanDates[entry.key] = plan.date
        }
        for entry in local.entries.values {
            let key = entry.key
            if let marker = PlanMarker.parse(key) {
                if wire.entries[marker.planKey] != nil {
                    switch marker.kind {
                    case .moreWords, .retired:
                        guard try local.get(key, as: Bool.self) == true else { throw ContentError.invalid }
                    case .replaces:
                        guard let previous: String = try local.get(key), wire.entries["\(marker.study)/plan/\(previous)"] != nil else {
                            throw ContentError.invalid
                        }
                    }
                    wire.entries[key] = entry
                }
            } else if apple != nil, key.hasPrefix(activeStudyPrefix + "apple-next/") {
                wire.entries[key] = try checkedAppleNext(entry, prefix: activeStudyPrefix + "apple-next/", in: local).canonical
            } else if apple != nil, key.hasPrefix(activeStudyPrefix + "apple-activity/") {
                let record = try appleActivityRecord(key, prefix: activeStudyPrefix + "apple-activity/", in: local)
                guard approvedPlans.contains(record.planID) else { continue }
                wire.entries[key] = try replacing(entry, with: record.activity)
            } else if apple != nil, key == applePathPreference {
                wire.entries[key] = entry
            } else if apple != nil, key == StudyResetPolicy.receiptKey {
                guard let receipt = try StudyResetPolicy.receipt(in: local) else { throw ContentError.invalid }
                wire.entries[key] = try replacing(entry, with: receipt)
            } else if preferences.contains(key), apple == nil || key != "pref/path" {
                try validatePreference(key, in: local)
                if key == "pref/path", let path: String = try local.get(key), paths[path] == nil { continue }
                wire.entries[key] = entry
            } else if key.hasPrefix("saved/") {
                let id = String(key.dropFirst(6))
                guard let word = words[id] else { continue }
                if apple != nil {
                    guard let origin = local.entries["saved-origin/\(id)"] else { continue }
                    guard origin == (try appleBookmarkOrigin(for: entry, word: word, saved: entry.value != nil))
                    else { throw ContentError.invalid }
                    if entry.value != nil, try local.get(key, as: Word.self) != word { throw ContentError.invalid }
                    wire.entries[key] = Entry(key: key, stamp: entry.stamp, value: origin.value)
                } else {
                    wire.entries[key] = entry.value == nil ? entry : try replacing(entry, with: id)
                }
            } else if key.hasPrefix("study/") {
                let components = key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard components.count >= 4 else { continue }
                let category = components[2]
                let planPrefix = "\(components[0])/\(components[1])/plan/"
                if category == "position", apple == nil {
                    let pathID = components.dropFirst(3).joined(separator: "/")
                    guard let path = paths[pathID] else { continue }
                    try validatePosition(key, in: local, path: path)
                    wire.entries[key] = entry
                } else if category == "selected", apple == nil {
                    guard let id: String = try local.get(key), approvedPlans.contains(id) else { continue }
                    try validateSelectionDate(components[3], planDate: approvedPlanDates[planPrefix + id])
                    wire.entries[key] = entry
                } else if apple == nil, ["last", "touched"].contains(category), approvedPlans.contains(components[3]) {
                    try validatePlanMetadata(key, category: category, in: local, planExists: wire.entries[planPrefix + components[3]] != nil)
                    wire.entries[key] = entry
                } else if category == "work", components.count >= 6, approvedPlans.contains(components[3]) {
                    let activity = components[4]
                    guard (apple == nil ? ["verbs", "vocab", "text", "reading"] : ["verbs", "vocab", "text"]).contains(activity),
                          activity != "verbs" || !components.dropFirst(5).joined(separator: "/").hasPrefix("draft/") else { continue }
                    guard wire.entries[planPrefix + components[3]] != nil else { throw ContentError.invalid }
                    if activity == "verbs" {
                        if entry.value == nil { wire.entries[key] = entry }
                        else if let answer: DrillAnswer = try local.get(key) {
                            wire.entries[key] = try replacing(entry, with: CheckedOutcome(correct: answer.correct))
                        }
                    } else {
                        wire.entries[key] = entry
                    }
                }
            }
        }
        // Validate references against their own epoch even when that epoch will not be sent.
        wire.entries = wire.entries.filter { !$0.key.hasPrefix("study/") || $0.key.hasPrefix(activeStudyPrefix) }
        if let apple {
            let plansWithWork = appleOfferedPlanIDs(wire)
            for (key, _) in approvedPlanDates where !plansWithWork.contains(String(key.split(separator: "/").last ?? "")) {
                wire.entries.removeValue(forKey: key)
            }
            // A hint cannot by itself make a plan shareable.
            for id in plansWithWork {
                let key = AppleTodayActivity.key(study: String(activeStudyPrefix.dropLast()), planID: id)
                if let entry = local.entries[key], let hint: AppleTodayActivity = try local.get(key) {
                    wire.entries[key] = try replacing(entry, with: hint)
                }
            }
            _ = try receive(wire, curriculum: curriculum, local: local, schemaVersion: appleCourseSchema, apple: apple)
        }
        return wire
    }
    static func receive(_ wire: Replica, curriculum: Curriculum, local: Replica,
                        schemaVersion: Int = schema, apple: AppleCatalog? = nil) throws -> Replica {
        guard apple == nil ? readableSchemas.contains(schemaVersion) : schemaVersion == appleCourseSchema else { throw ContentError.invalid }
        guard wire.entries.count <= 20_000, wire.entries.allSatisfy({ $0.key == $0.value.key }) else { throw ContentError.invalid }
        let activeStudyPrefix = try validatedStudyPrefix(in: wire)
        if apple != nil, let epoch: String = try wire.get(epochKey), UUID(uuidString: epoch)?.uuidString != epoch {
            throw ContentError.invalid
        }
        var received = Replica()
        let paths = apple?.paths ?? Dictionary(uniqueKeysWithValues: curriculum.paths.map { ($0.id, $0) })
        let lessons = apple?.lessons ?? Dictionary(uniqueKeysWithValues: curriculum.lessons.map { ($0.id, $0) })
        let glossary = apple?.words ?? Dictionary(uniqueKeysWithValues: curriculum.words.map { ($0.id, $0) })
        var plans: [String: DayPlan] = [:]
        for entry in wire.entries.values where entry.key.contains("/plan/") {
            guard let descriptor: CloudPlan = try wire.get(entry.key),
                  let lesson = lessons[descriptor.lessonID], lesson.revision == descriptor.revision,
                  let path = paths[descriptor.pathID],
                  path.lessons.contains(lesson.id), descriptor.id == entry.key.split(separator: "/").last.map(String.init),
                  descriptor.date.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
                  DailyGoal.isValid(descriptor.vocabGoal), DailyGoal.isValid(descriptor.verbGoal),
                  descriptor.wordIDs == StudyPlanner.words(lesson, count: descriptor.vocabGoal).map(\.id),
                  descriptor.prompts == StudyPlanner.prompts(lesson, count: descriptor.verbGoal) else { throw ContentError.invalid }
            if apple != nil {
                guard entry.key == "\(activeStudyPrefix)plan/\(descriptor.id)",
                      descriptor.id.hasPrefix(DayPlan.appleCourseIDPrefix), validDate(descriptor.date),
                      descriptor.lessonFingerprint == (try publicFingerprint(lesson)),
                      entry == (try replacing(entry, with: descriptor)) else { throw ContentError.invalid }
            }
            // Keep the current device's passage and private snapshot when this exact plan is known.
            let existing: DayPlan? = try local.get(entry.key)
            if let existing {
                guard existing.date == descriptor.date, existing.pathID == descriptor.pathID,
                      existing.lesson.id == descriptor.lessonID, existing.lesson.revision == descriptor.revision,
                      apple == nil || existing.lesson == lesson,
                      existing.words.map(\.id) == descriptor.wordIDs, existing.prompts == descriptor.prompts,
                      existing.vocabGoal == descriptor.vocabGoal, existing.verbGoal == descriptor.verbGoal else {
                    throw ContentError.invalid
                }
            }
            let reading = try existing?.reading ?? ReadingEngine.generate(curriculum: curriculum, level: lesson.level, candidates: [], seed: 0)
            let plan = DayPlan(id: descriptor.id, date: descriptor.date, pathID: descriptor.pathID, lesson: lesson,
                words: try descriptor.wordIDs.map { id in guard let word = glossary[id] else { throw ContentError.invalid }; return word },
                prompts: descriptor.prompts, vocabGoal: descriptor.vocabGoal, verbGoal: descriptor.verbGoal, reading: reading)
            plans[entry.key] = plan
            received.entries[entry.key] = try replacing(entry, with: existing ?? plan)
        }
        // Resolve allowance for appended word IDs before validating their review entries.
        for key in wire.entries.keys {
            guard let marker = PlanMarker.parse(key) else { continue }
            guard schemaVersion != 2, let plan = plans[marker.planKey] else { throw ContentError.invalid }
            switch marker.kind {
            case .retired, .moreWords:
                guard try wire.get(key, as: Bool.self) == true else { throw ContentError.invalid }
            case .replaces:
                guard let previous: String = try wire.get(key), let old = plans["\(marker.study)/plan/\(previous)"],
                      try wire.get(PlanMarker.retired.key(marker.study, previous), as: Bool.self) == true else {
                    throw ContentError.invalid
                }
                try PlanMarker.validateReplacement(old, plan)
            }
        }
        let frozenPlans = plans
        for (key, frozen) in frozenPlans {
            let study = key.split(separator: "/").prefix(2).joined(separator: "/")
            if apple != nil, wire.entries[PlanMarker.replaces.key(study, frozen.id)] == nil {
                let id = String(frozen.id.dropFirst(DayPlan.appleCourseIDPrefix.count))
                guard UUID(uuidString: id)?.uuidString == id else { throw ContentError.invalid }
            }
            if try PlanMarker.hasExtraWords(in: wire, study: study, planID: frozen.id) {
                plans[key] = frozen.extendingVocabulary()
            }
        }
        let offered = apple == nil ? [] : appleOfferedPlanIDs(wire)
        var appleActivities: [AppleActivityRecord] = []
        for entry in wire.entries.values {
            let key = entry.key
            guard entry.stamp.counter >= 0, entry.stamp.millis >= 0 else { throw ContentError.invalid }
            if apple != nil {
                guard key.utf8.count < 4096, UUID(uuidString: entry.stamp.device) != nil, entry.stamp.counter < Int.max,
                      !key.hasPrefix("study/") || key.hasPrefix(activeStudyPrefix) else { throw ContentError.invalid }
            }
            if PlanMarker.parse(key) != nil {
                received.entries[key] = entry
            } else if apple != nil, key == StudyResetPolicy.receiptKey {
                guard let receipt = try StudyResetPolicy.receipt(in: wire),
                      entry == (try replacing(entry, with: receipt)) else { throw ContentError.invalid }
                received.entries[key] = entry
            } else if apple != nil, key == applePathPreference {
                guard let path: String = try wire.get(key), paths[path] != nil else { throw ContentError.invalid }
                received.entries[key] = entry
            } else if apple != nil, key.hasPrefix(activeStudyPrefix + "apple-next/") {
                let prefix = activeStudyPrefix + "apple-next/"
                let (identity, canonical) = try checkedAppleNext(entry, prefix: prefix, in: wire)
                let next = identity.decision.destination
                guard paths[next.pathID]?.lessons.contains(next.lessonID) == true,
                      let lesson = lessons[next.lessonID], lesson.revision == next.revision,
                      next.lessonFingerprint == (try publicFingerprint(lesson)),
                      entry == canonical else { throw ContentError.invalid }
                if key.dropFirst(prefix.count).split(separator: "/").count == 3, let prior = local.entries[key] {
                    let (_, accepted) = try checkedAppleNext(prior, prefix: prefix, in: local)
                    guard accepted == canonical else { throw ContentError.invalid }
                }
                received.entries[key] = entry
            } else if apple != nil, key.hasPrefix(activeStudyPrefix + "apple-activity/") {
                let activity = try appleActivityRecord(key, prefix: activeStudyPrefix + "apple-activity/", in: wire)
                guard let plan = plans["\(activeStudyPrefix)plan/\(activity.planID)"],
                      entry == (try replacing(entry, with: activity.activity)) else { throw ContentError.invalid }
                if case .verb(let id) = activity.activity.item, !plan.prompts.contains(where: { $0.id == id }) {
                    throw ContentError.invalid
                }
                if let prior = local.entries[key] {
                    let localActivity = try local.get(key, as: AppleActivity.self)
                    guard localActivity == activity.activity, prior.stamp == entry.stamp else { throw ContentError.invalid }
                }
                appleActivities.append(activity)
                received.entries[key] = entry
            } else if preferences.contains(key), apple == nil || key != "pref/path" {
                try validatePreference(key, in: wire)
                if key == "pref/path", let path: String = try wire.get(key), paths[path] == nil { throw ContentError.invalid }
                received.entries[key] = entry
            } else if key.hasPrefix("saved/") {
                let id = String(key.dropFirst(6))
                guard let word = glossary[id] else { throw ContentError.invalid }
                if apple != nil {
                    guard let mark: AppleBookmark = try wire.get(key),
                          entry == (try replacing(entry, with: mark)) else { throw ContentError.invalid }
                    let origin = try appleBookmarkOrigin(for: entry, word: word, saved: mark.saved)
                    guard origin.value == entry.value else { throw ContentError.invalid }
                    received.entries[key] = mark.saved ? try replacing(entry, with: word)
                        : Entry(key: key, stamp: entry.stamp, value: nil)
                    received.entries[origin.key] = origin
                    continue
                } else if entry.value != nil {
                    let payload: String? = try wire.get(key)
                    guard payload == id else { throw ContentError.invalid }
                }
                received.entries[key] = entry.value == nil ? entry : try replacing(entry, with: word)
            } else if key.hasPrefix("study/") {
                let components = key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard components.count >= 4 else { throw ContentError.invalid }
                let planPrefix = "\(components[0])/\(components[1])/plan/"
                switch components[2] {
                case "plan": continue
                case "position":
                    guard apple == nil else { throw ContentError.invalid }
                    let pathID = components.dropFirst(3).joined(separator: "/")
                    guard let path = paths[pathID] else { throw ContentError.invalid }
                    try validatePosition(key, in: wire, path: path)
                    received.entries[key] = entry
                case "selected":
                    guard apple == nil else { throw ContentError.invalid }
                    if let id: String = try wire.get(key) {
                        try validateSelectionDate(components[3], planDate: plans[planPrefix + id]?.date)
                    }
                    received.entries[key] = entry
                case "last", "touched":
                    guard apple == nil else { throw ContentError.invalid }
                    try validatePlanMetadata(key, category: components[2], in: wire, planExists: plans[planPrefix + components[3]] != nil)
                    received.entries[key] = entry
                case "apple-today-activity":
                    let id = components[3]
                    guard apple != nil, components.count == 4, offered.contains(id),
                          let plan = plans[planPrefix + id],
                          let hint: AppleTodayActivity = try wire.get(key), hint.applies(to: plan),
                          entry == (try replacing(entry, with: hint)) else { throw ContentError.invalid }
                    received.entries[key] = entry
                case "work":
                    guard components.count >= 6, let plan = plans[planPrefix + components[3]] else { throw ContentError.invalid }
                    let itemID = components.dropFirst(5).joined(separator: "/")
                    if components[4] == "verbs" {
                        guard let prompt = plan.prompts.first(where: { $0.id == itemID }),
                              let verb = curriculum.verbs.first(where: { $0.id == prompt.verbID }) else { throw ContentError.invalid }
                        if let outcome: CheckedOutcome = try wire.get(key) {
                            if apple != nil, entry != (try replacing(entry, with: outcome)) { throw ContentError.invalid }
                            // New remote outcome supplies no learner answer, only whether it was correct.
                            received.entries[key] = try replacing(entry, with: DrillAnswer(given: "", expected: verb.spoken(prompt.person), correct: outcome.correct, word: nil))
                        } else { received.entries[key] = entry }
                    } else {
                        guard (components[4] == "vocab" && plan.words.contains { $0.id == itemID }) ||
                              ((components[4] == "text" || (apple == nil && components[4] == "reading")) && itemID.isEmpty)
                        else { throw ContentError.invalid }
                        let _: Bool? = try wire.get(key)
                        received.entries[key] = entry
                    }
                default: throw ContentError.invalid
                }
            } else { throw ContentError.invalid }
        }
        if apple != nil {
            try validateAppleActivities(appleActivities)
            guard Set(plans.values.map(\.id)) == offered else { throw ContentError.invalid }
        }
        return received
    }

    private static func appleOfferedPlanIDs(_ wire: Replica) -> Set<String> {
        Set(wire.entries.keys.compactMap { key in
            let parts = key.split(separator: "/")
            guard parts.count >= 4, parts[2] == "work" || parts[2] == "apple-activity" || PlanMarker.parse(key) != nil else { return nil }
            return String(parts[3])
        })
    }

    private static func validDate(_ value: String) -> Bool {
        guard value.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return false }
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return false }
        let calendar = Calendar(identifier: .gregorian)
        guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return false }
        return StudyPlanner.dateKey(date, calendar: calendar) == value
    }

    private static func validatedStudyPrefix(in replica: Replica) throws -> String {
        let initialPrefix = "study/initial/"
        guard let reset = replica.entries[epochKey] else {
            guard !replica.entries.keys.contains(where: { $0.hasPrefix("study/") && !$0.hasPrefix(initialPrefix) })
            else { throw ContentError.invalid }
            return initialPrefix
        }
        // A tombstone is not a legacy absence: if merged, it would reset the active epoch to initial.
        guard reset.key == epochKey, reset.stamp.millis >= 0, reset.stamp.counter >= 0,
              let epoch: String = try replica.get(epochKey), !epoch.isEmpty, epoch.utf8.count < 512,
              epoch != "initial", !epoch.contains("/"),
              epoch.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        else { throw ContentError.invalid }
        return "study/\(epoch)/"
    }

    private static func validatePosition(_ key: String, in replica: Replica, path: LearningPath) throws {
        if let position: PathPosition = try replica.get(key), !path.lessons.contains(position.lessonID) {
            throw ContentError.invalid
        }
    }

    private static func validateSelectionDate(_ date: String, planDate: String?) throws {
        guard planDate == date else { throw ContentError.invalid }
    }

    private static func validatePlanMetadata(_ key: String, category: String, in replica: Replica, planExists: Bool) throws {
        guard planExists else { throw ContentError.invalid }
        switch category {
        case "last": let _: Activity? = try replica.get(key)
        case "touched": let _: Bool? = try replica.get(key)
        default: throw ContentError.invalid
        }
    }

    private static func validatePreference(_ key: String, in replica: Replica) throws {
        guard replica.entries[key]?.value != nil else { return }
        switch key {
        case "pref/language":
            guard let value: String = try replica.get(key), ["system", "en", "zh"].contains(value) else { throw ContentError.invalid }
        case "pref/theme":
            guard let value: String = try replica.get(key), ["system", "light", "dark"].contains(value) else { throw ContentError.invalid }
        case DailyGoal.vocabulary.rawValue, DailyGoal.conjugation.rawValue:
            guard let value: Int = try replica.get(key), DailyGoal.isValid(value) else { throw ContentError.invalid }
        case "pref/rate":
            // Changing the preset set requires a compatible change to the schema-2 contract.
            guard let value: Double = try replica.get(key), PronunciationSpeed(rawValue: value) != nil else { throw ContentError.invalid }
        default:
            guard let value: String = try replica.get(key), !value.isEmpty, value.utf8.count < 512 else { throw ContentError.invalid }
        }
    }
    static func replacing<T: Encodable>(_ entry: Entry, with value: T) throws -> Entry {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Entry(key: entry.key, stamp: entry.stamp, value: try encoder.encode(value))
    }
}
