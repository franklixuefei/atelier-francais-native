import AtelierCloud
import Combine
import Foundation

@MainActor
final class EarlierShareFlow: ObservableObject {
    @MainActor struct Live {
        let store: StudyStore
        let client: AtelierCloudClient
        let scope: CloudScope
        let member: LearnerSyncMembership
        let worker: CoursePayloadWorker
        let curriculum: Curriculum
        let apple: CloudProjection.AppleCatalog
        let context: (CloudRevision) throws -> EarlierShareContext
        let isCurrent: () -> Bool

        func checkCurrent() throws {
            guard !Task.isCancelled, isCurrent() else { throw EarlierShareError.wrongContext }
        }

        func readCurrent() async throws -> (validated: CourseRecordPayload.Checked, exact: VersionedRecord) {
            try checkCurrent()
            guard let baseBytes = try store.loadSyncBase() else { throw EarlierShareError.wrongContext }
            let base = try JSONDecoder().decode(SyncBase.self, from: baseBytes)
            let accepted = try await worker.checked(base.record(), membership: member, curriculum: curriculum, apple: apple)
            try checkCurrent()
            guard let record = try await client.load(key: member.key, scope: scope) else { throw EarlierShareError.staleProposal }
            let checked = try await worker.checked(record, membership: member, curriculum: curriculum, apple: apple)
            try checkCurrent()
            guard checked.epoch == store.epoch, accepted.epoch == checked.epoch else { throw EarlierShareError.staleProposal }
            try AccountController.checkHistory(accepted.replica, remainsIn: checked.replica)
            return (checked, record)
        }
    }

    struct Selection {
        let id: UUID
        let rows: [EarlierShareRow]
        let unavailable: Int
    }

    struct Review {
        let id: UUID
        let rows: [EarlierShareRow]
        let unavailable: Int
        let unavailableTitles: [String]
    }

    enum Stage {
        case idle
        case select(Selection)
        case review(Review)
    }

    enum Failure: Error {
        case unconfirmed, absentReceipt, noEarlierWork, rejected
    }

    private struct Draft {
        let view: Selection
        let predecessor: CourseRecordPayload.Checked
        let record: VersionedRecord
        let context: EarlierShareContext
        let keys: [UUID: String]
    }

    private struct Approval {
        let view: Review
        let proposal: EarlierShareProposal
        let context: EarlierShareContext
        let predecessor: VersionedRecord
    }

    @Published private(set) var stage: Stage = .idle
    @Published private(set) var isBusy = false
    @Published private(set) var isPublishing = false
    @Published private(set) var message: String?
    private var draft: Draft?
    private var approval: Approval?
    private var task: Task<Void, Never>?
    private var operation: UUID?
    private(set) var reviewOwner: UUID?

    func invalidate() {
        task?.cancel()
        task = nil
        operation = nil
        reviewOwner = nil
        isBusy = false
        isPublishing = false
        message = nil
        clearReview()
    }

    private func clearReview() {
        stage = .idle
        draft = nil
        approval = nil
    }

    func back(_ id: UUID) {
        guard !isBusy, approval?.view.id == id, let draft else { return }
        approval = nil
        stage = .select(draft.view)
    }

    func cancel(_ id: UUID) {
        guard !isBusy, approval?.view.id == id || draft?.view.id == id else { return }
        reviewOwner = nil
        clearReview()
    }

    func dismissReview(ownedBy owner: UUID) {
        guard reviewOwner == owner, !isPublishing else { return }
        invalidate()
    }

    private func run(_ live: Live, reviewOwner: UUID? = nil, publishing: Bool = false,
                     work: @escaping @MainActor () async throws -> Void) -> Task<Void, Never>? {
        guard !isBusy, live.isCurrent() else { return nil }
        let id = UUID()
        operation = id
        self.reviewOwner = reviewOwner
        isBusy = true
        isPublishing = publishing
        let task = Task {
            defer {
                if self.operation == id {
                    if publishing { self.clearReview() }
                    if case .idle = self.stage { self.reviewOwner = nil }
                    self.isBusy = false
                    self.isPublishing = false
                    self.task = nil
                    self.operation = nil
                }
            }
            do {
                try live.checkCurrent()
                try await work()
            } catch {
                if self.operation == id, !Task.isCancelled { self.report(error, store: live.store) }
            }
        }
        self.task = task
        return task
    }

    @discardableResult
    func review(_ live: Live, settingsReviewOwner: UUID? = nil) -> Task<Void, Never>? {
        guard case .idle = stage else { return nil }
        return run(live, reviewOwner: settingsReviewOwner) {
            self.clearReview()
            guard !live.store.earlierShareEvidence.exists else { throw Failure.unconfirmed }
            guard let hold = try live.store.appleRejoinHold(), !hold.stamps.isEmpty else { throw Failure.noEarlierWork }
            let (checked, record) = try await live.readCurrent()
            let context = try live.context(checked.revision)
            let snapshot = live.store.replica
            let offer = try await live.worker.proposeShare(nil, local: snapshot, predecessor: checked, hold: hold,
                                                          context: context, curriculum: live.curriculum, apple: live.apple)
            try live.checkCurrent()
            let rows = try EarlierShareRow.describe(offer.changes, in: snapshot, store: live.store, apple: live.apple)
            let view = Selection(id: UUID(), rows: rows, unavailable: offer.unavailableKeys.count)
            let keys = Dictionary(uniqueKeysWithValues: zip(rows.map(\.id), offer.changes.map(\.after.key)))
            self.draft = Draft(view: view, predecessor: checked, record: record, context: context, keys: keys)
            self.message = nil
            self.stage = .select(view)
        }
    }

    @discardableResult
    func reviewSelection(_ choices: Set<UUID>, draftID: UUID, live: Live) -> Task<Void, Never>? {
        guard let draft, draft.view.id == draftID, !choices.isEmpty, choices.isSubset(of: Set(draft.keys.keys))
        else { return nil }
        return run(live, reviewOwner: reviewOwner) {
            guard try live.context(draft.predecessor.revision) == draft.context,
                  let hold = try live.store.appleRejoinHold() else { throw EarlierShareError.staleProposal }
            let keys = Set(choices.compactMap { draft.keys[$0] })
            let snapshot = live.store.replica
            let proposal = try await live.worker.proposeShare(keys, local: snapshot, predecessor: draft.predecessor,
                                                              hold: hold, context: draft.context, curriculum: live.curriculum, apple: live.apple)
            try live.checkCurrent()
            let rows = try EarlierShareRow.describe(proposal.changes, in: snapshot, store: live.store, apple: live.apple)
            let unavailableKeys = Set(proposal.unavailableKeys)
            let unavailable = draft.view.rows.filter { row in
                draft.keys[row.id].map(unavailableKeys.contains) == true
            }
            let view = Review(id: UUID(), rows: rows, unavailable: proposal.unavailableKeys.count,
                              unavailableTitles: unavailable.map(\.title))
            self.approval = Approval(view: view, proposal: proposal, context: draft.context, predecessor: draft.record)
            self.stage = .review(view)
        }
    }

    @discardableResult
    func confirm(_ reviewID: UUID, live: Live) -> Task<Void, Never>? {
        guard let approval, approval.view.id == reviewID, !approval.view.rows.isEmpty else { return nil }
        return run(live, reviewOwner: reviewOwner, publishing: true) {
            let files = live.store.earlierShareEvidence
            guard !files.exists else { throw Failure.unconfirmed }
            let (checked, exact) = try await live.readCurrent()
            let context = try live.context(checked.revision)
            guard context == approval.context, exact.isSameRecord(as: approval.predecessor), let hold = try live.store.appleRejoinHold() else {
                throw EarlierShareError.staleProposal
            }
            let snapshot = live.store.replica
            guard let write = try await live.worker.confirmShare(approval.proposal, local: snapshot, predecessor: checked,
                                                                  hold: hold, context: context,
                                                                  curriculum: live.curriculum, apple: live.apple)
            else { throw EarlierShareError.staleProposal }
            try live.checkCurrent()
            guard snapshot.entries == live.store.replica.entries else { throw EarlierShareError.staleProposal }
            let evidence = try files.begin(write.pending)
            let outcome: CloudSaveResult
            do {
                outcome = try await live.client.save(payload: write.payload, schemaVersion: CloudProjection.appleCourseSchema,
                                                     key: live.member.key, scope: live.scope, revision: write.predecessorRevision)
            } catch { throw Failure.unconfirmed }
            try live.checkCurrent()
            guard case .saved(let saved) = outcome else {
                try files.remove(matching: evidence.id)
                throw Failure.rejected
            }
            guard let current = try live.store.appleRejoinHold() else { throw Failure.unconfirmed }
            let settlement = live.store.replica
            guard let remaining = try await live.worker.settleShare(write, result: outcome, local: settlement, hold: current,
                                                                     context: context, curriculum: live.curriculum, apple: live.apple)
            else { throw Failure.unconfirmed }
            try live.checkCurrent()
            guard settlement.entries == live.store.replica.entries else { throw Failure.unconfirmed }
            try self.persistSettlement(remaining, saved: saved, evidence: evidence, files: files, live: live)
        }
    }

    func recover(_ id: UUID, live: Live) -> Task<Void, Never>? {
        run(live) {
            self.clearReview()
            let files = live.store.earlierShareEvidence
            guard let evidence = try files.load(), evidence.id == id, let hold = try live.store.appleRejoinHold()
            else { throw Failure.absentReceipt }
            let pending = try PendingEarlierShare.restore(evidence.proof)
            let (checked, exact) = try await live.readCurrent()
            let context = try live.context(checked.revision)
            let snapshot = live.store.replica
            guard let remaining = try await live.worker.recoverShare(pending, observed: checked, local: snapshot, hold: hold,
                                                                      context: context, curriculum: live.curriculum, apple: live.apple)
            else { throw Failure.absentReceipt }
            try live.checkCurrent()
            guard snapshot.entries == live.store.replica.entries else { throw EarlierShareError.staleProposal }
            try self.persistSettlement(remaining, saved: exact, evidence: evidence, files: files, live: live)
        }
    }

    func dismissUnconfirmed(_ id: UUID, live: Live) {
        guard !isBusy else { return }
        do {
            try live.checkCurrent()
            let files = live.store.earlierShareEvidence
            try files.remove(matching: id)
            message = live.store.t("Stopped checking this Share. It was not confirmed, and earlier work remains on this device.",
                                   "已停止检查此次分享。结果未获确认，较早的学习记录仍保留在此设备。")
        } catch { report(error, store: live.store) }
    }

    private func persistSettlement(_ hold: AppleRejoinHold, saved: VersionedRecord, evidence: EarlierShareEvidence,
                                   files: EarlierShareEvidenceFile, live: Live) throws {
        guard try files.load()?.id == evidence.id else { throw EarlierShareError.staleProposal }
        try live.store.settleEarlierShare(hold, base: JSONEncoder().encode(SyncBase(payload: saved.payload, revision: saved.revision,
                                                                                   schemaVersion: saved.schemaVersion)),
                                          expectedGeneration: live.store.generation)
        try files.remove(matching: evidence.id)
        message = live.store.t("iCloud confirmed this Share. Unselected work was not uploaded.",
                               "iCloud 已确认此次分享。未选中的记录没有上传。")
    }

    private func report(_ error: any Error, store: StudyStore) {
        message = switch error as? Failure {
        case .unconfirmed:
            store.t("This Share was not confirmed. Check its result before sharing again; Atelier will not resend it.",
                    "此次分享未获确认。请先检查结果；应用不会自动重发。")
        case .absentReceipt:
            store.t("iCloud did not confirm this Share. iCloud keeps only the latest Share receipt. Your earlier work is still on this device.",
                    "iCloud 未确认此次分享。iCloud 只保留最新一次分享的回执；较早的学习记录仍保留在此设备。")
        case .noEarlierWork:
            store.t("There is no earlier shared-course work to review.", "没有可查看的较早共享课程记录。")
        case .rejected:
            store.t("The iCloud record changed; this Share was not applied. Review again before sharing.",
                    "iCloud 记录已更改，此次分享未应用。请重新查看后再分享。")
        case nil:
            store.t("Share could not continue. Your earlier work is still on this device. Check iCloud and review again.",
                    "无法继续分享。较早的学习记录仍保留在此设备，请检查 iCloud 后重新查看。")
        }
    }
}
