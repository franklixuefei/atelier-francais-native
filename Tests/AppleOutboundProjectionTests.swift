import Foundation
import XCTest
@testable import AtelierCloud
@testable import AtelierCore

final class AppleOutboundProjectionTests: XCTestCase {
    private struct Fixture {
        let study = "study/initial"
        let day = "2027-01-15"
        let device = UUID().uuidString
        let curriculum: Curriculum
        let catalog: CloudProjection.AppleCatalog
        private let now = Date(timeIntervalSince1970: 1_800_000_000)

        init() throws {
            curriculum = try Curriculum.load()
            catalog = try CloudProjection.AppleCatalog(
                curriculum: curriculum, bundled: BundledCourseCatalog.load(legacy: curriculum))
        }

        func set<Value: Encodable>(_ value: Value, at key: String, in state: inout Replica) throws {
            try state.set(key, value, device: device, now: now)
        }

        func addPlan(to state: inout Replica) throws -> DayPlan {
            let path = try XCTUnwrap(catalog.paths["original/a1"])
            let lesson = try XCTUnwrap(path.lessons.first.flatMap { catalog.lessons[$0] })
            let plan = DayPlan(id: DayPlan.appleCourseIDPrefix + UUID().uuidString, date: day, pathID: path.id, lesson: lesson,
                               words: StudyPlanner.words(lesson, count: 2), prompts: StudyPlanner.prompts(lesson, count: 2),
                               vocabGoal: 2, verbGoal: 2,
                               reading: try ReadingEngine.generate(curriculum: curriculum, level: lesson.level, candidates: [], seed: 0))
            try set(plan, at: planKey(plan), in: &state)
            return plan
        }

        func planKey(_ plan: DayPlan) -> String { "\(study)/plan/\(plan.id)" }

        func review(_ plan: DayPlan, wordIndex: Int = 0, in state: inout Replica) throws -> String {
            let key = "\(study)/work/\(plan.id)/vocab/\(plan.words[wordIndex].id)"
            try set(true, at: key, in: &state)
            return key
        }

        func hintKey(_ plan: DayPlan) -> String { CloudProjection.AppleTodayActivity.key(study: study, planID: plan.id) }

        func destination(_ suffix: Int) throws -> CloudProjection.AppleNextLesson {
            let path = try XCTUnwrap(catalog.paths["official:atelier-a1-extended/a1"])
            let lesson = try XCTUnwrap(catalog.lessons[path.lessons[suffix]])
            return try .init(pathID: path.id, lessonID: lesson.id, revision: lesson.revision,
                             lessonFingerprint: CloudProjection.publicFingerprint(lesson))
        }

        func nextIdentity(at key: String, in state: Replica) throws -> String {
            let row = Replica(entries: [key: try XCTUnwrap(state.entries[key])])
            return try XCTUnwrap(CloudProjection.appleNextHeads(on: day, study: study, in: row).keys.first)
        }

        func next(_ lesson: CloudProjection.AppleNextLesson, observing parents: [String] = [], notBefore: String? = nil,
                  in state: inout Replica) throws -> (key: String, id: String) {
            let key = "\(study)/apple-next/\(day)/\(device)/\(UUID().uuidString)"
            try set(CloudProjection.AppleNextDecision(destination: lesson, supersedes: parents.sorted(), notBefore: notBefore),
                    at: key, in: &state)
            return (key, try nextIdentity(at: key, in: state))
        }

        func workKey(_ plan: DayPlan, _ item: CloudProjection.AppleActivity.Item) -> String {
            switch item {
            case .lessonText: "\(study)/work/\(plan.id)/text/"
            case .verb(let prompt): "\(study)/work/\(plan.id)/verbs/\(prompt)"
            }
        }

        func event(_ item: CloudProjection.AppleActivity.Item, positive: Bool, parents: [String] = [],
                   plan: DayPlan, in state: inout Replica) throws -> (key: String, id: String) {
            let scalar = workKey(plan, item)
            switch item {
            case .lessonText: try set(positive, at: scalar, in: &state)
            case .verb:
                try set(DrillAnswer(given: "private-answer", expected: "public-result", correct: positive, word: nil),
                        at: scalar, in: &state)
            }
            let id = UUID().uuidString
            let key = "\(study)/apple-activity/\(plan.id)/\(id)"
            try set(CloudProjection.AppleActivity(item: item, positive: positive, parents: parents.sorted()), at: key, in: &state)
            return (key, id)
        }

        func export(_ local: Replica) throws -> Replica {
            try CloudProjection.export(local, curriculum: curriculum, apple: catalog)
        }

        func receive(_ wire: Replica) throws -> Replica {
            try CloudProjection.receive(wire, curriculum: curriculum, local: Replica(),
                                        schemaVersion: CloudProjection.appleCourseSchema, apple: catalog)
        }

        func hold(_ keys: [String], in wire: Replica) -> AppleRejoinHold {
            AppleRejoinHold(scope: "synthetic", epoch: "initial", schemaVersion: CloudProjection.appleCourseSchema,
                            stamps: wire.entries.filter { keys.contains($0.key) }.mapValues(\.stamp))
        }
    }

    func testWithheldActivityBlocksItsDescendantsAndScalarButNotAnotherItem() throws {
        let f = try Fixture()
        var local = Replica()
        let plan = try f.addPlan(to: &local)
        let shared = try f.event(.lessonText, positive: true, plan: plan, in: &local)
        let accepted = try f.export(local)
        let hidden = try f.event(.lessonText, positive: false, parents: [shared.id], plan: plan, in: &local)
        let scalar = f.workKey(plan, .lessonText)
        let hold = f.hold([hidden.key, scalar], in: try f.export(local))
        let child = try f.event(.lessonText, positive: true, parents: [hidden.id], plan: plan, in: &local)
        let grandchild = try f.event(.lessonText, positive: false, parents: [child.id], plan: plan, in: &local)
        let item = CloudProjection.AppleActivity.Item.verb(try XCTUnwrap(plan.prompts.first?.id))
        let independent = try f.event(item, positive: true, plan: plan, in: &local)

        let outgoing = try CloudProjection.newChanges(f.export(local), against: accepted, holding: hold)
        XCTAssertTrue(outgoing.hasLocalOnly)
        for key in [hidden.key, child.key, grandchild.key] { XCTAssertNil(outgoing.outgoing.entries[key]) }
        XCTAssertEqual(outgoing.outgoing.entries[scalar], accepted.entries[scalar])
        XCTAssertEqual(outgoing.outgoing.entries[shared.key], accepted.entries[shared.key])
        XCTAssertNotNil(outgoing.outgoing.entries[independent.key])
        let received = try f.receive(outgoing.outgoing)
        XCTAssertEqual(try received.get(f.workKey(plan, item), as: DrillAnswer.self)?.correct, true)
        XCTAssertEqual(try received.get(f.workKey(plan, item), as: DrillAnswer.self)?.given, "")
        XCTAssertTrue(outgoing.localOnlyKeys.contains(scalar))
        let incoming = try hold.keepingLocal(f.export(local), outOf: f.receive(accepted), additionally: outgoing.localOnlyKeys)
        XCTAssertNil(incoming.entries[scalar], "The incoming snapshot must not replace the blocked local scalar")
    }

    func testAnExactAcceptedParentRemainsAnAnchorWithoutSettlingItsHold() throws {
        let f = try Fixture()
        var local = Replica()
        let plan = try f.addPlan(to: &local)
        let item = CloudProjection.AppleActivity.Item.verb(try XCTUnwrap(plan.prompts.first?.id))
        let parent = try f.event(item, positive: false, plan: plan, in: &local)
        let accepted = try f.export(local)
        let hold = f.hold([parent.key, f.workKey(plan, item)], in: accepted)
        let child = try f.event(item, positive: true, parents: [parent.id], plan: plan, in: &local)
        let outgoing = try CloudProjection.newChanges(f.export(local), against: accepted, holding: hold)
        XCTAssertTrue(outgoing.hasLocalOnly)
        XCTAssertTrue(outgoing.localOnlyKeys.contains(parent.key))
        XCTAssertEqual(outgoing.outgoing.entries[parent.key], accepted.entries[parent.key])
        XCTAssertNotNil(outgoing.outgoing.entries[child.key])
        XCTAssertEqual(try f.receive(outgoing.outgoing).get(f.workKey(plan, item), as: DrillAnswer.self)?.correct, true)
    }

    func testAnActivityUUIDDoesNotAnchorAChildOfConflictingContent() throws {
        let f = try Fixture()
        var local = Replica()
        let plan = try f.addPlan(to: &local)
        let item = CloudProjection.AppleActivity.Item.verb(try XCTUnwrap(plan.prompts.first?.id))
        let parent = try f.event(item, positive: false, plan: plan, in: &local)
        let accepted = try f.export(local)
        try f.set(CloudProjection.AppleActivity(item: item, positive: true, parents: []), at: parent.key, in: &local)
        let child = try f.event(item, positive: true, parents: [parent.id], plan: plan, in: &local)
        try f.set("dark", at: "pref/theme", in: &local)
        let outgoing = try CloudProjection.newChanges(f.export(local), against: accepted, holding: f.hold([], in: accepted))
        XCTAssertTrue(outgoing.localOnlyKeys.contains(child.key))
        XCTAssertEqual(outgoing.outgoing.entries[parent.key], accepted.entries[parent.key])
        XCTAssertEqual(outgoing.outgoing.entries[f.workKey(plan, item)], accepted.entries[f.workKey(plan, item)])
        XCTAssertEqual(try f.receive(outgoing.outgoing).get("pref/theme", as: String.self), "dark")
    }

    func testNextDecisionsRequireTheExactAcceptedOrAdmittedFingerprint() throws {
        let f = try Fixture()
        var local = Replica()
        let legacy = "\(f.study)/apple-next/\(f.day)/\(f.device)"
        try f.set(f.destination(0), at: legacy, in: &local)
        let accepted = try f.export(local)
        let acceptedID = try f.nextIdentity(at: legacy, in: accepted)
        try f.set(f.destination(1), at: legacy, in: &local)
        let privateID = try f.nextIdentity(at: legacy, in: local)
        XCTAssertNotEqual(acceptedID, privateID)
        let hold = f.hold([legacy], in: try f.export(local))

        let blocked = try f.next(f.destination(2), observing: [privateID], notBefore: "2027-01-16", in: &local)
        let blockedDescendant = try f.next(f.destination(3), observing: [blocked.id], in: &local)
        let valid = try f.next(f.destination(3), observing: [acceptedID], notBefore: "2027-01-17", in: &local)
        let admittedDescendant = try f.next(f.destination(4), observing: [valid.id], in: &local)
        var differentTiming = local
        let stamped = try XCTUnwrap(differentTiming.entries[valid.key])
        let withoutNotBefore = CloudProjection.AppleNextDecision(destination: try f.destination(3), supersedes: [acceptedID])
        differentTiming.entries[valid.key] = Entry(key: stamped.key, stamp: stamped.stamp,
                                                   value: try JSONEncoder().encode(withoutNotBefore))
        let altered = try f.nextIdentity(at: valid.key, in: differentTiming)
        XCTAssertNotEqual(altered, valid.id, "The same key and stamp with a different notBefore are not the same decision")
        let withoutExactTiming = try f.next(f.destination(5), observing: [altered], in: &local)

        let result = try CloudProjection.newChanges(f.export(local), against: accepted, holding: hold)
        let received = try f.receive(result.outgoing)
        XCTAssertEqual(result.outgoing.entries[legacy], accepted.entries[legacy])
        for key in [blocked.key, blockedDescendant.key, withoutExactTiming.key] {
            XCTAssertNil(received.entries[key])
            XCTAssertTrue(result.localOnlyKeys.contains(key))
        }
        XCTAssertEqual(try received.get(valid.key, as: CloudProjection.AppleNextDecision.self)?.notBefore, "2027-01-17")
        XCTAssertEqual(try CloudProjection.appleNextHeads(on: f.day, study: f.study, in: received).keys.sorted(),
                       [admittedDescendant.id])
    }

    func testHintsNeedIndependentOffersAndNeverReplaceAnAcceptedHintWithAHeldValue() throws {
        let f = try Fixture()
        var local = Replica()
        let shared = try f.addPlan(to: &local)
        _ = try f.review(shared, in: &local)
        try f.set(CloudProjection.AppleTodayActivity.vocab, at: f.hintKey(shared), in: &local)
        let accepted = try f.export(local)
        try f.set(CloudProjection.AppleTodayActivity.text, at: f.hintKey(shared), in: &local)
        let heldOnly = try f.addPlan(to: &local)
        let heldWork = try f.review(heldOnly, in: &local)
        let hold = f.hold([f.hintKey(shared), heldWork], in: try f.export(local))

        try f.set(CloudProjection.AppleTodayActivity.verbs, at: f.hintKey(heldOnly), in: &local)
        let independent = try f.addPlan(to: &local)
        try f.set(CloudProjection.AppleTodayActivity.text, at: f.hintKey(independent), in: &local)
        let hintWithoutOffer = try f.export(local)
        XCTAssertNil(hintWithoutOffer.entries[f.hintKey(independent)])
        XCTAssertNil(hintWithoutOffer.entries[f.planKey(independent)])
        _ = try f.review(independent, in: &local)
        let result = try CloudProjection.newChanges(f.export(local), against: accepted, holding: hold)
        let wire = result.outgoing
        XCTAssertEqual(wire.entries[f.hintKey(shared)], accepted.entries[f.hintKey(shared)])
        XCTAssertNil(wire.entries[f.planKey(heldOnly)])
        XCTAssertNil(wire.entries[f.hintKey(heldOnly)])
        XCTAssertNil(wire.entries[heldWork])
        XCTAssertEqual(try f.receive(wire).get(f.hintKey(independent), as: CloudProjection.AppleTodayActivity.self), .text)

        let newWork = try f.review(heldOnly, wordIndex: 1, in: &local)
        let withNewWork = try CloudProjection.newChanges(f.export(local), against: wire, holding: hold)
        _ = try f.receive(withNewWork.outgoing)
        XCTAssertNotNil(withNewWork.outgoing.entries[newWork])
        XCTAssertEqual(try withNewWork.outgoing.get(f.hintKey(heldOnly), as: CloudProjection.AppleTodayActivity.self), .verbs)
        XCTAssertNil(withNewWork.outgoing.entries[heldWork])
    }

    func testDormantHintCapturePreventsALaterOfferFromReleasingIt() throws {
        let f = try Fixture()
        var local = Replica()
        let plan = try f.addPlan(to: &local)
        let hintKey = f.hintKey(plan)
        try f.set(CloudProjection.AppleTodayActivity.text, at: hintKey, in: &local)
        let before = try f.export(local)
        XCTAssertNil(before.entries[hintKey])
        let stamps = try CloudProjection.rejoinStamps(in: local, exported: before, against: Replica(), retaining: nil,
                                                      schemaVersion: CloudProjection.appleCourseSchema)
        XCTAssertEqual(stamps[hintKey], local.entries[hintKey]?.stamp)
        let hold = AppleRejoinHold(scope: "synthetic", epoch: "initial", schemaVersion: CloudProjection.appleCourseSchema,
                                   stamps: stamps)
        let newWork = try f.review(plan, in: &local)
        for privateKey in ["\(f.study)/last/\(plan.id)", "\(f.study)/touched/\(plan.id)", "\(f.study)/readingFocus/\(plan.id)"] {
            try f.set("reading", at: privateKey, in: &local)
        }
        let wire = try f.export(local)
        XCTAssertFalse(wire.entries.keys.contains { $0.contains("/last/") || $0.contains("/touched/") || $0.contains("/readingFocus/") })
        let result = try CloudProjection.newChanges(wire, against: Replica(), holding: hold)
        XCTAssertNotNil(result.outgoing.entries[newWork])
        XCTAssertNil(result.outgoing.entries[hintKey])
        _ = try f.receive(result.outgoing)

        var invalid = result.outgoing
        try f.set("reading", at: hintKey, in: &invalid)
        XCTAssertThrowsError(try f.receive(invalid))
        invalid = wire
        invalid.entries.removeValue(forKey: newWork)
        XCTAssertThrowsError(try f.receive(invalid), "A hint cannot admit a plan even if its descriptor is present")
    }
}

extension AppleOutboundProjectionTests {
    private func shareContext(revision: String = "preceding", continuing prior: EarlierShareContext? = nil, archive: String? = nil,
                              account: String = "synthetic", version: String = "V1", generation: String = "G1",
                              profileID: String = "icloud-member-v1/test-profile",
                              newConsent: Bool = false, newProfile: Bool = false,
                              epoch: String = "initial") throws -> EarlierShareContext {
        let scope = CloudScope(iCloudAccountID: account, storeID: "test-store")
        let learner = LearnerRecordRevision(scopeID: scope.id, key: "learner", systemFields: Data((archive ?? revision).utf8), presentKeys: [],
                                            serverVersion: fixtureServerVersion(revision, key: "learner", scope: scope))
        let active = ActiveLearnerRecord(version: version, generation: generation, schemaVersion: CloudProjection.appleCourseSchema,
                                         payload: Data(), revision: learner)
        let membership = LearnerSyncMembership(active, scope: scope)
        return try EarlierShareContext(verification: prior?.verification ?? UUID(),
                                       consent: newConsent ? UUID() : prior?.consent ?? UUID(),
                                       profile: newProfile ? UUID() : prior?.profile ?? UUID(), memberProfileID: profileID, epoch: epoch,
                                       revision: active.versionedRecord.revision, membership: membership,
                                       profileIDFor: { $0 == membership ? profileID : "" })
    }

    private func checked(_ accepted: Replica, context: EarlierShareContext, fixture: Fixture) throws -> CourseRecordPayload.Checked {
        let record = VersionedRecord(payload: try CourseRecordPayload.encode(accepted), schemaVersion: CloudProjection.appleCourseSchema,
                                     revision: context.revision)
        return try CourseRecordPayload.checked(record, membership: context.membership, curriculum: fixture.curriculum, apple: fixture.catalog)
    }

    private func receivedShare(_ write: EarlierShareWrite, context: EarlierShareContext, fixture: Fixture) throws -> Replica {
        let saved = VersionedRecord(payload: write.payload, schemaVersion: CloudProjection.appleCourseSchema,
                                    revision: try shareContext(revision: "saved", continuing: context).revision)
        let observed = try CourseRecordPayload.checked(saved, membership: context.membership,
                                                       curriculum: fixture.curriculum, apple: fixture.catalog)
        return try fixture.receive(observed.replica)
    }

    private func proposal(_ keys: Set<String>? = nil, local: Replica, accepted: Replica, hold: AppleRejoinHold,
                          context: EarlierShareContext, fixture: Fixture) throws -> EarlierShareProposal {
        try CloudProjection.proposeEarlierShare(selecting: keys, in: local, against: checked(accepted, context: context, fixture: fixture), holding: hold,
                                                context: context, curriculum: fixture.curriculum, apple: fixture.catalog)
    }

    private func confirm(_ proposal: EarlierShareProposal, _ decision: EarlierShareDecision = .confirm, local: Replica,
                         accepted: Replica, hold: AppleRejoinHold, context: EarlierShareContext,
                         fixture: Fixture) throws -> EarlierShareWrite? {
        try CloudProjection.confirmEarlierShare(proposal, decision: decision, in: local, against: checked(accepted, context: context, fixture: fixture),
                                                holding: hold, context: context, curriculum: fixture.curriculum, apple: fixture.catalog)
    }

    func testEarlierShareConfirmsOnlyReviewedChangesAndSettlesMatchingEntriesFromTheExactSave() throws {
        let f = try Fixture()
        let context = try shareContext()
        var local = Replica()
        let plan = try f.addPlan(to: &local)
        let shared = try f.review(plan, in: &local)
        try f.set("light", at: "pref/theme", in: &local)
        let accepted = try f.export(local)
        let review = try f.review(plan, wordIndex: 1, in: &local)
        let word = plan.words[1], bookmark = "saved/" + word.id
        try f.set(word, at: bookmark, in: &local)
        let origin = try CloudProjection.appleBookmarkOrigin(for: XCTUnwrap(local.entries[bookmark]), word: word, saved: true)
        local.entries[origin.key] = origin
        try f.set("dark", at: "pref/theme", in: &local)
        try f.set(CloudProjection.AppleTodayActivity.verbs, at: f.hintKey(plan), in: &local)
        let answer = CloudProjection.AppleActivity.Item.verb(try XCTUnwrap(plan.prompts.first?.id))
        let unreviewed = try f.event(answer, positive: false, plan: plan, in: &local)
        let draft = "\(f.study)/work/\(plan.id)/verbs/draft/secret"
        let generated = "\(f.study)/work/\(plan.id)/reading/"
        let imported = "saved/imported/word"
        try f.set("raw draft", at: draft, in: &local)
        try f.set(true, at: generated, in: &local)
        var privateWord = word
        privateWord.id = "imported/word"
        privateWord.fr = "private imported example"
        try f.set(privateWord, at: imported, in: &local)
        let wire = try f.export(local)
        let localOnly = [draft, generated, imported]
        var stamps = try CloudProjection.rejoinStamps(in: local, exported: wire, against: accepted, retaining: nil,
                                                      schemaVersion: CloudProjection.appleCourseSchema)
        for key in localOnly { stamps[key] = local.entries[key]?.stamp }
        let hold = AppleRejoinHold(scope: context.memberProfileID, epoch: "initial", schemaVersion: CloudProjection.appleCourseSchema, stamps: stamps)
        XCTAssertEqual(try CloudProjection.newChanges(wire, against: accepted, holding: hold).outgoing.entries, accepted.entries)

        let selected = Set([review, bookmark])
        let offer = try proposal(selected.union(localOnly), local: local, accepted: accepted, hold: hold, context: context, fixture: f)
        XCTAssertEqual(Set(offer.changes.map(\.after.key)), selected)
        XCTAssertEqual(Set(offer.unavailableKeys), Set(localOnly))
        XCTAssertNil(try confirm(offer, .decline, local: local, accepted: accepted, hold: hold, context: context, fixture: f))
        XCTAssertEqual(hold.matching(local), Set(stamps.keys))

        try f.set("zh", at: "pref/language", in: &local)
        let ordinary = try CloudProjection.newChanges(f.export(local), against: accepted, holding: hold).outgoing
        XCTAssertEqual(ordinary.entries.keys.filter { ordinary.entries[$0] != accepted.entries[$0] }, ["pref/language"])
        let write = try XCTUnwrap(confirm(offer, local: local, accepted: accepted, hold: hold, context: context, fixture: f))
        XCTAssertEqual(write.predecessorRevision, context.revision)
        let savedRevision = try shareContext(revision: "saved", continuing: context).revision
        let saved = VersionedRecord(payload: write.payload, schemaVersion: CloudProjection.appleCourseSchema, revision: savedRevision)
        let sent = try CourseRecordPayload.checked(saved, membership: context.membership, curriculum: f.curriculum, apple: f.catalog).replica
        let received = try f.receive(sent)
        XCTAssertEqual(Set(sent.entries.keys.filter { sent.entries[$0] != accepted.entries[$0] }), selected)
        XCTAssertEqual(sent.entries[shared], accepted.entries[shared])
        XCTAssertEqual(try received.get(bookmark, as: Word.self), word)
        XCTAssertNil(sent.entries["pref/language"])
        XCTAssertNil(sent.entries[f.hintKey(plan)])
        XCTAssertNil(sent.entries[unreviewed.key])
        XCTAssertNil(sent.entries[f.workKey(plan, answer)])

        func settle(_ result: CloudSaveResult) throws -> AppleRejoinHold? {
            try CloudProjection.settleEarlierShare(write, result: result, in: local, holding: hold, context: context,
                                                    curriculum: f.curriculum, apple: f.catalog)
        }
        let committed = try XCTUnwrap(settle(.saved(saved)))
        XCTAssertEqual(Set(committed.stamps.keys), Set(stamps.keys).subtracting(selected))
        XCTAssertNil(try settle(.conflict(server: saved)), "Observing the exact payload is not a save confirmation")
        for invalid in [
            VersionedRecord(payload: write.payload, schemaVersion: CloudProjection.appleCourseSchema, revision: context.revision),
            VersionedRecord(payload: write.payload + Data(" ".utf8), schemaVersion: CloudProjection.appleCourseSchema, revision: savedRevision),
            VersionedRecord(payload: write.payload, schemaVersion: CloudProjection.schema, revision: savedRevision),
            VersionedRecord(payload: write.payload, schemaVersion: CloudProjection.appleCourseSchema,
                            revision: try shareContext(revision: "saved", continuing: context, account: "different").revision),
        ] {
            XCTAssertThrowsError(try settle(.saved(invalid))) { XCTAssertEqual($0 as? EarlierShareError, .invalidConfirmation) }
        }

        local.delete(bookmark, device: f.device)
        let newerOrigin = try CloudProjection.appleBookmarkOrigin(for: XCTUnwrap(local.entries[bookmark]), word: word, saved: false)
        local.entries[newerOrigin.key] = newerOrigin
        XCTAssertThrowsError(try confirm(offer, local: local, accepted: accepted, hold: hold, context: context, fixture: f)) {
            XCTAssertEqual($0 as? EarlierShareError, .staleProposal)
        }
        let partial = try XCTUnwrap(settle(.saved(saved)))
        XCTAssertEqual(Set(partial.stamps.keys), Set(stamps.keys).subtracting([review]))
        XCTAssertEqual(partial.stamps[bookmark], stamps[bookmark])
    }

    func testEarlierShareStalesOnNewAuthorityOrExactPredecessorAndDoesNotConfirmSameValuedPeerEdits() throws {
        let f = try Fixture()
        let context = try shareContext()
        var local = Replica()
        try f.set("light", at: "pref/theme", in: &local)
        let prior = local
        let accepted = try f.export(prior)
        try f.set("en", at: "pref/language", in: &local)
        try f.set("dark", at: "pref/theme", in: &local)
        let hold = AppleRejoinHold(scope: context.memberProfileID, epoch: context.epoch, schemaVersion: CloudProjection.appleCourseSchema,
                                   stamps: f.hold(["pref/theme"], in: try f.export(local)).stamps)
        let offer = try proposal(local: local, accepted: accepted, hold: hold, context: context, fixture: f)
        XCTAssertEqual(offer.changes.map(\.after.key), ["pref/theme"])
        XCTAssertEqual(offer.changes.first?.before, accepted.entries["pref/theme"])
        let refreshed = try shareContext(revision: "peer", continuing: context)
        let rescope = try shareContext(revision: "preceding", continuing: context, account: "other")
        for boundary in [refreshed, rescope,
                         try shareContext(continuing: context, newConsent: true),
                         try shareContext(continuing: context, newProfile: true)] {
            XCTAssertThrowsError(try confirm(offer, local: local, accepted: accepted, hold: hold, context: boundary, fixture: f)) {
                XCTAssertEqual($0 as? EarlierShareError, .staleProposal)
            }
        }
        for scope in ["guest", context.revision.scopeID] {
            let other = AppleRejoinHold(scope: scope, epoch: "initial", schemaVersion: hold.schemaVersion, stamps: hold.stamps)
            XCTAssertThrowsError(try proposal(local: local, accepted: accepted, hold: other, context: context, fixture: f)) {
                XCTAssertEqual($0 as? EarlierShareError, .wrongContext)
            }
        }
        XCTAssertThrowsError(try EarlierShareContext(verification: context.verification, consent: context.consent,
            profile: context.profile, memberProfileID: "icloud-member-v1/another-profile", epoch: context.epoch,
            revision: context.revision, membership: context.membership, profileIDFor: { _ in context.memberProfileID })) {
            XCTAssertEqual($0 as? EarlierShareError, .wrongContext)
        }

        var peer = prior
        try peer.set("pref/theme", "dark", device: UUID().uuidString, now: Date(timeIntervalSince1970: 1_799_999_999))
        let peerWire = try f.export(peer)
        XCTAssertEqual(peerWire.entries["pref/theme"]?.value, local.entries["pref/theme"]?.value)
        XCTAssertLessThan(try XCTUnwrap(peerWire.entries["pref/theme"]?.stamp), try XCTUnwrap(local.entries["pref/theme"]?.stamp))
        XCTAssertThrowsError(try confirm(offer, local: local, accepted: peerWire, hold: hold, context: context, fixture: f)) {
            XCTAssertEqual($0 as? EarlierShareError, .staleProposal)
        }
        let noChange = try proposal(local: local, accepted: peerWire, hold: hold, context: refreshed, fixture: f)
        XCTAssertTrue(noChange.changes.isEmpty)
        XCTAssertEqual(noChange.unavailableKeys, ["pref/theme"])
        XCTAssertNil(try confirm(noChange, local: local, accepted: peerWire, hold: hold, context: refreshed, fixture: f))
        XCTAssertEqual(hold.matching(local), ["pref/theme"])

        try f.set("dark", at: "pref/theme", in: &local)
        XCTAssertThrowsError(try confirm(offer, local: local, accepted: accepted, hold: hold, context: context, fixture: f)) {
            XCTAssertEqual($0 as? EarlierShareError, .staleProposal)
        }
    }

    func testEarlierShareRequiresEachDependencyToBeReviewedAndDoesNotReleaseADormantHint() throws {
        let f = try Fixture()
        let context = try shareContext()
        var local = Replica()
        let plan = try f.addPlan(to: &local)
        _ = try f.review(plan, in: &local)
        let accepted = try f.export(local)
        let parent = try f.event(.lessonText, positive: true, plan: plan, in: &local)
        let child = try f.event(.lessonText, positive: false, parents: [parent.id], plan: plan, in: &local)
        let item = CloudProjection.AppleActivity.Item.verb(try XCTUnwrap(plan.prompts.first?.id))
        let verb = try f.event(item, positive: false, plan: plan, in: &local)
        let verbOutcome = f.workKey(plan, item)
        let dormant = try f.addPlan(to: &local)
        let hint = f.hintKey(dormant)
        try f.set(CloudProjection.AppleTodayActivity.text, at: hint, in: &local)
        let before = try f.export(local)
        XCTAssertNil(before.entries[hint])
        let stamps = try CloudProjection.rejoinStamps(in: local, exported: before, against: accepted, retaining: nil,
                                                      schemaVersion: CloudProjection.appleCourseSchema)
        let hold = AppleRejoinHold(scope: context.memberProfileID, epoch: "initial", schemaVersion: CloudProjection.appleCourseSchema, stamps: stamps)
        let notHeld = try f.review(dormant, in: &local)
        let scalar = f.workKey(plan, .lessonText)
        let blocked = try proposal([child.key, scalar, hint], local: local, accepted: accepted, hold: hold, context: context, fixture: f)
        XCTAssertTrue(blocked.changes.isEmpty)
        XCTAssertEqual(Set(blocked.unavailableKeys), [child.key, scalar, hint])

        let offer = try proposal([parent.key, child.key, scalar, verb.key, verbOutcome, hint], local: local, accepted: accepted, hold: hold,
                                 context: context, fixture: f)
        XCTAssertEqual(Set(offer.changes.map(\.after.key)), [parent.key, child.key, scalar, verb.key, verbOutcome])
        XCTAssertEqual(offer.unavailableKeys, [hint])
        let write = try XCTUnwrap(confirm(offer, local: local, accepted: accepted, hold: hold, context: context, fixture: f))
        let received = try receivedShare(write, context: context, fixture: f)
        XCTAssertEqual(try received.get(child.key, as: CloudProjection.AppleActivity.self)?.parents, [parent.id])
        XCTAssertEqual(try received.get(scalar, as: Bool.self), false)
        XCTAssertEqual(try received.get(verbOutcome, as: DrillAnswer.self)?.given, "")
        XCTAssertEqual(try received.get(verbOutcome, as: DrillAnswer.self)?.correct, false)
        XCTAssertNil(received.entries[hint])
        XCTAssertNil(received.entries[notHeld])
        XCTAssertNil(received.entries[f.planKey(dormant)])
    }

    func testEarlierShareCannotPromoteANextLessonSupersededByAnUnreviewedIntent() throws {
        let f = try Fixture()
        let context = try shareContext()
        var local = Replica()
        let accepted = Replica()
        let parent = try f.next(f.destination(2), in: &local)
        let child = try f.next(f.destination(3), observing: [parent.id], notBefore: "2027-01-16", in: &local)
        let wire = try f.export(local)
        let hold = AppleRejoinHold(scope: context.memberProfileID, epoch: context.epoch, schemaVersion: CloudProjection.appleCourseSchema,
                                   stamps: f.hold([parent.key, child.key], in: wire).stamps)
        let oldOnly = try proposal([parent.key], local: local, accepted: accepted, hold: hold, context: context, fixture: f)
        XCTAssertTrue(oldOnly.changes.isEmpty)
        XCTAssertEqual(oldOnly.unavailableKeys, [parent.key])
        let offer = try proposal([parent.key, child.key], local: local, accepted: accepted, hold: hold, context: context, fixture: f)
        XCTAssertEqual(Set(offer.changes.map(\.after.key)), [parent.key, child.key])
        let write = try XCTUnwrap(confirm(offer, local: local, accepted: accepted, hold: hold, context: context, fixture: f))
        let received = try receivedShare(write, context: context, fixture: f)
        XCTAssertEqual(try CloudProjection.appleNextHeads(on: f.day, study: f.study, in: received).keys.sorted(), [child.id])
        XCTAssertEqual(try received.get(child.key, as: CloudProjection.AppleNextDecision.self)?.notBefore, "2027-01-16")
        _ = try f.next(f.destination(4), observing: [child.id], in: &local)
        XCTAssertThrowsError(try confirm(offer, local: local, accepted: accepted, hold: hold, context: context, fixture: f)) {
            XCTAssertEqual($0 as? EarlierShareError, .staleProposal)
        }
    }
}

extension AppleOutboundProjectionTests {
    private struct ReceiptFixture {
        let study: Fixture
        let context: EarlierShareContext
        let accepted: Replica
        let local: Replica
        let hold: AppleRejoinHold
        let write: EarlierShareWrite
    }

    private func receiptFixture() throws -> ReceiptFixture {
        let study = try Fixture()
        let context = try shareContext()
        var local = Replica()
        try study.set("light", at: "pref/theme", in: &local)
        let accepted = try study.export(local)
        try study.set("dark", at: "pref/theme", in: &local)
        try study.set(1.25, at: "pref/rate", in: &local)
        let hold = AppleRejoinHold(scope: context.memberProfileID, epoch: context.epoch, schemaVersion: CloudProjection.appleCourseSchema,
                                   stamps: study.hold(["pref/theme", "pref/rate"], in: try study.export(local)).stamps)
        let offer = try proposal(["pref/theme"], local: local, accepted: accepted, hold: hold, context: context, fixture: study)
        let write = try XCTUnwrap(confirm(offer, local: local, accepted: accepted, hold: hold, context: context, fixture: study))
        return ReceiptFixture(study: study, context: context, accepted: accepted, local: local, hold: hold, write: write)
    }

    private func observe(_ payload: Data, context: EarlierShareContext, fixture: ReceiptFixture) throws -> CourseRecordPayload.Checked {
        let record = VersionedRecord(payload: payload, schemaVersion: CloudProjection.appleCourseSchema, revision: context.revision)
        return try CourseRecordPayload.checked(record, membership: context.membership, curriculum: fixture.study.curriculum,
                                               apple: fixture.study.catalog)
    }

    private func recover(_ pending: PendingEarlierShare, from observed: CourseRecordPayload.Checked,
                         context: EarlierShareContext, fixture: ReceiptFixture, local: Replica? = nil,
                         holding: AppleRejoinHold? = nil) throws -> AppleRejoinHold? {
        try CloudProjection.recoverEarlierShare(pending, from: observed, in: local ?? fixture.local, holding: holding ?? fixture.hold,
                                                context: context, curriculum: fixture.study.curriculum, apple: fixture.study.catalog)
    }

    func testEarlierShareReceiptDistinguishesTheSameReviewedChangesAfterAnOrdinaryPeerEdit() throws {
        let f = try receiptFixture()
        let freshConsent = try shareContext(continuing: f.context, newConsent: true, newProfile: true)
        let otherReview = try proposal(["pref/theme"], local: f.local, accepted: f.accepted, hold: f.hold,
                                       context: freshConsent, fixture: f.study)
        let otherWrite = try XCTUnwrap(confirm(otherReview, local: f.local, accepted: f.accepted, hold: f.hold,
                                                context: freshConsent, fixture: f.study))
        let saved = try shareContext(revision: "saved", continuing: f.context)
        let fromOriginal = try observe(f.write.payload, context: saved, fixture: f)
        let fromOther = try observe(otherWrite.payload, context: saved, fixture: f)
        XCTAssertEqual(fromOriginal.replica.entries, fromOther.replica.entries)
        XCTAssertNotEqual(f.write.payload, otherWrite.payload)

        var peerEdit = fromOriginal.replica
        try f.study.set("zh", at: "pref/language", in: &peerEdit)
        func peerUpdate(_ predecessor: CourseRecordPayload.Checked) throws -> CourseRecordPayload.Update {
            try CourseRecordPayload.encodeOrdinaryUpdate(peerEdit, against: predecessor, membership: saved.membership,
                                                         curriculum: f.study.curriculum, apple: f.study.catalog)
        }
        let originalSuccessor = try peerUpdate(fromOriginal)
        let otherSuccessor = try peerUpdate(fromOther)
        XCTAssertEqual(originalSuccessor.predecessor, saved.revision)
        let latest = try shareContext(revision: "peer", continuing: saved, newConsent: true, newProfile: true)
        let exact = try observe(originalSuccessor.payload, context: latest, fixture: f)
        let sameChanges = try observe(otherSuccessor.payload, context: latest, fixture: f)
        XCTAssertEqual(exact.replica.entries, sameChanges.replica.entries)
        XCTAssertThrowsError(try CourseRecordPayload.encodeOrdinaryUpdate(f.accepted, against: exact, membership: latest.membership,
            curriculum: f.study.curriculum, apple: f.study.catalog))
        XCTAssertNil(try recover(f.write.pending, from: sameChanges, context: latest, fixture: f))
        let remaining = try XCTUnwrap(recover(f.write.pending, from: exact, context: latest, fixture: f))
        XCTAssertEqual(Set(remaining.stamps.keys), ["pref/rate"])
        XCTAssertThrowsError(try recover(f.write.pending, from: fromOriginal, context: latest, fixture: f)) {
            XCTAssertEqual($0 as? EarlierShareError, .staleProposal)
        }
    }

    func testEarlierShareReceiptSurvivesPeerSupersessionButDoesNotOverwriteNewLocalWork() throws {
        let f = try receiptFixture()
        let saved = try shareContext(revision: "saved", continuing: f.context)
        let prior = try observe(f.write.payload, context: saved, fixture: f)
        var changed = prior.replica
        try f.study.set("system", at: "pref/theme", in: &changed)
        let update = try CourseRecordPayload.encodeOrdinaryUpdate(changed, against: prior, membership: saved.membership,
                                                                 curriculum: f.study.curriculum, apple: f.study.catalog)
        let latest = try shareContext(revision: "changed", continuing: saved)
        let observed = try observe(update.payload, context: latest, fixture: f)
        XCTAssertEqual(try observed.replica.get("pref/theme", as: String.self), "system")
        let restored = try PendingEarlierShare.restore(JSONEncoder().encode(f.write.pending))
        XCTAssertEqual(try recover(restored, from: observed, context: latest, fixture: f)?.stamps.keys.sorted(), ["pref/rate"])
        var newer = f.local
        try f.study.set("light", at: "pref/theme", in: &newer)
        XCTAssertEqual(try recover(restored, from: observed, context: latest, fixture: f, local: newer)?.stamps, f.hold.stamps)
        XCTAssertEqual(try newer.get("pref/theme", as: String.self), "light")

        let second = try CloudProjection.proposeEarlierShare(selecting: ["pref/rate"], in: f.local, against: observed,
                                                             holding: f.hold, context: latest,
                                                             curriculum: f.study.curriculum, apple: f.study.catalog)
        let secondWrite = try XCTUnwrap(CloudProjection.confirmEarlierShare(second, decision: .confirm, in: f.local,
            against: observed, holding: f.hold, context: latest, curriculum: f.study.curriculum, apple: f.study.catalog))
        let secondContext = try shareContext(revision: "second-share", continuing: latest)
        let secondRecord = try observe(secondWrite.payload, context: secondContext, fixture: f)
        XCTAssertNil(try recover(restored, from: secondRecord, context: secondContext, fixture: f))
        XCTAssertEqual(try recover(secondWrite.pending, from: secondRecord, context: secondContext, fixture: f)?.stamps.keys.sorted(),
                       ["pref/theme"])
    }

    func testEarlierShareReceiptAbsenceCorruptionResetAndReplacementNeverSettleTheHold() throws {
        let f = try receiptFixture()
        let latest = try shareContext(revision: "peer-only", continuing: f.context)
        let uncommitted = try observe(CourseRecordPayload.encode(f.accepted), context: f.context, fixture: f)
        XCTAssertNil(try recover(f.write.pending, from: uncommitted, context: f.context, fixture: f))
        let markedButStale = try observe(f.write.payload, context: f.context, fixture: f)
        XCTAssertNil(try recover(f.write.pending, from: markedButStale, context: f.context, fixture: f))
        let sameTag = try shareContext(continuing: f.context, archive: "independent archive of predecessor")
        XCTAssertNotEqual(sameTag.revision.systemFields, f.context.revision.systemFields)
        XCTAssertEqual(sameTag, f.context)
        let sameVersionWithSeal = try observe(f.write.payload, context: sameTag, fixture: f)
        XCTAssertNil(try recover(f.write.pending, from: sameVersionWithSeal, context: sameTag, fixture: f))
        let revision = sameTag.revision
        let noIdentity = CloudRevision(scopeID: revision.scopeID, key: revision.key, systemFields: revision.systemFields,
                                       generation: revision.generation, version: revision.version)
        for invalid in [revision, noIdentity] {
            let purportedSave = VersionedRecord(payload: f.write.payload, schemaVersion: CloudProjection.appleCourseSchema,
                                                 revision: invalid)
            XCTAssertThrowsError(try CloudProjection.settleEarlierShare(f.write, result: .saved(purportedSave), in: f.local,
                holding: f.hold, context: f.context, curriculum: f.study.curriculum, apple: f.study.catalog))
        }
        var sameValue = f.accepted
        try f.study.set("dark", at: "pref/theme", in: &sameValue)
        let peer = try observe(CourseRecordPayload.encode(sameValue), context: latest, fixture: f)
        XCTAssertNil(try recover(f.write.pending, from: peer, context: latest, fixture: f))
        XCTAssertNil(try CloudProjection.settleEarlierShare(f.write, result: .conflict(server: nil), in: f.local,
            holding: f.hold, context: f.context, curriculum: f.study.curriculum, apple: f.study.catalog))

        // A syntactically valid but different seal and a syntactically valid tampered local receipt prove nothing.
        var corrupt = f.write.payload
        corrupt[9] ^= 0x01
        XCTAssertNil(try recover(f.write.pending, from: observe(corrupt, context: latest, fixture: f), context: latest, fixture: f))
        let encoded = try JSONEncoder().encode(f.write.pending)
        var pendingFields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(pendingFields.keys), ["format", "binding", "predecessor", "entryTags", "secret"])
        XCTAssertEqual(pendingFields["format"] as? Int, 2)
        let saved = try observe(f.write.payload, context: latest, fixture: f)
        pendingFields["format"] = 1
        let old = try PendingEarlierShare.restore(JSONSerialization.data(withJSONObject: pendingFields))
        XCTAssertNil(try recover(old, from: saved, context: latest, fixture: f), "Old evidence is not promoted, even with a matching seal.")
        pendingFields["format"] = 2
        pendingFields["secret"] = Data(repeating: 1, count: 32).base64EncodedString()
        let tampered = try PendingEarlierShare.restore(JSONSerialization.data(withJSONObject: pendingFields))
        XCTAssertNil(try recover(tampered, from: saved, context: latest, fixture: f))
        pendingFields["entryTags"] = Data(repeating: 2, count: 31).base64EncodedString()
        XCTAssertThrowsError(try PendingEarlierShare.restore(JSONSerialization.data(withJSONObject: pendingFields)))
        XCTAssertThrowsError(try PendingEarlierShare.restore(Data(count: 1_000_000)))

        let resetEpoch = UUID().uuidString
        var reset = saved.replica
        try f.study.set(resetEpoch, at: "progress/epoch", in: &reset)
        XCTAssertThrowsError(try CourseRecordPayload.encodeOrdinaryUpdate(reset, against: saved, membership: latest.membership,
            curriculum: f.study.curriculum, apple: f.study.catalog))
        let resetPayload = try CourseRecordPayload.encode(reset)
        XCTAssertEqual(try CourseRecordPayload.decode(resetPayload).get("progress/epoch", as: String.self), resetEpoch)
        let resetContext = try shareContext(revision: "reset", continuing: latest, epoch: resetEpoch)
        let observedReset = try observe(resetPayload, context: resetContext, fixture: f)
        XCTAssertThrowsError(try recover(f.write.pending, from: observedReset, context: resetContext, fixture: f))

        let replaced = try shareContext(revision: "fresh", account: "synthetic", version: "V2", generation: "G2",
                                        profileID: "icloud-member-v1/replacement")
        XCTAssertEqual(replaced.membership.scopeID, latest.membership.scopeID)
        let activated = try CourseRecordPayload.encode(Replica())
        XCTAssertEqual(activated, Data("{\"entries\":{}}".utf8))
        let removed = VersionedRecord(payload: activated, schemaVersion: CloudProjection.appleCourseSchema,
                                      revision: CloudRevision(scopeID: latest.membership.scopeID, key: "learner",
                                                              systemFields: Data("blank".utf8)))
        XCTAssertThrowsError(try CourseRecordPayload.checked(removed, membership: latest.membership,
            curriculum: f.study.curriculum, apple: f.study.catalog)) { XCTAssertEqual($0 as? CloudFailure, .revisionMismatch) }
        let observedFresh = try observe(activated, context: replaced, fixture: f)
        XCTAssertThrowsError(try recover(f.write.pending, from: observedFresh, context: replaced, fixture: f))
        // Even transplanted bytes are not proof for a replacement lifecycle if scoped local state has moved on.
        let transplanted = try observe(f.write.payload, context: replaced, fixture: f)
        let differentHold = AppleRejoinHold(scope: replaced.memberProfileID, epoch: replaced.epoch,
                                           schemaVersion: CloudProjection.appleCourseSchema, stamps: f.hold.stamps)
        XCTAssertThrowsError(try recover(f.write.pending, from: transplanted, context: replaced, fixture: f, holding: differentHold)) {
            XCTAssertEqual($0 as? EarlierShareError, .wrongContext)
        }
        XCTAssertThrowsError(try CourseRecordPayload.encodeOrdinaryUpdate(reset, against: saved, membership: replaced.membership,
            curriculum: f.study.curriculum, apple: f.study.catalog))
    }

    func testEarlierShareReceiptRespectsFrameBoundsAndFailsClosedForPriorReaders() throws {
        let f = try receiptFixture()
        XCTAssertEqual(Array(f.write.payload.prefix(5)), Array("ATCR".utf8) + [2])
        XCTAssertThrowsError(try CourseRecordPayload.decode(f.write.payload))
        let latest = try shareContext(revision: "latest", continuing: f.context)
        let receiptFree = try CourseRecordPayload.encode(f.accepted)
        XCTAssertEqual(try CourseRecordPayload.decode(receiptFree).entries, f.accepted.entries)
        XCTAssertEqual(try observe(receiptFree, context: latest, fixture: f).replica.entries, f.accepted.entries)
        var expanded = f.accepted
        let destination = try f.study.destination(1)
        let historical = (0 ..< 256).map { String(format: "%064x", $0) }
        for _ in 0 ..< 40 {
            try f.study.set(CloudProjection.AppleNextDecision(destination: destination, supersedes: historical),
                            at: "\(f.study.study)/apple-next/\(f.study.day)/\(f.study.device)/\(UUID().uuidString)", in: &expanded)
        }
        let expandedWire = try f.study.export(expanded)
        let priorFrame = try CourseRecordPayload.encode(expandedWire)
        XCTAssertEqual(Array(priorFrame.prefix(5)), Array("ATCR".utf8) + [1])
        XCTAssertEqual(try CourseRecordPayload.decode(priorFrame).entries, expandedWire.entries)
        XCTAssertEqual(try observe(priorFrame, context: latest, fixture: f).replica.entries, expandedWire.entries)
        let offsetV2 = (Data([0]) + f.write.payload).dropFirst()
        XCTAssertEqual(try observe(offsetV2, context: latest, fixture: f).replica.entries,
                       try observe(f.write.payload, context: latest, fixture: f).replica.entries)

        let truncated = Data(f.write.payload.prefix(41))
        var zero = f.write.payload
        zero.replaceSubrange(9 ..< 41, with: Data(count: 32))
        var overDecoded = f.write.payload
        overDecoded.replaceSubrange(5 ..< 9, with: [0, 128, 0, 1])
        let overWire = f.write.payload + Data(count: CloudProjection.appleCourseLimit)
        for malformed in [truncated, zero, f.write.payload + Data([0])] {
            XCTAssertThrowsError(try observe(malformed, context: latest, fixture: f)) {
                XCTAssertEqual($0 as? CloudFailure, .malformedRecord)
            }
        }
        for oversized in [overDecoded, overWire] {
            XCTAssertThrowsError(try observe(oversized, context: latest, fixture: f)) {
                XCTAssertEqual($0 as? CloudFailure, .payloadTooLarge)
            }
        }
    }
}
