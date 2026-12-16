import AtelierCloud
import Foundation

extension CoursePayloadWorker {
    func proposeShare(_ keys: Set<String>?, local: Replica, predecessor: CourseRecordPayload.Checked, hold: AppleRejoinHold,
                      context: EarlierShareContext, curriculum: Curriculum,
                      apple: CloudProjection.AppleCatalog) throws -> EarlierShareProposal {
        try Task.checkCancellation()
        return try CloudProjection.proposeEarlierShare(selecting: keys, in: local, against: predecessor, holding: hold,
                                                        context: context, curriculum: curriculum, apple: apple)
    }

    func confirmShare(_ proposal: EarlierShareProposal, local: Replica, predecessor: CourseRecordPayload.Checked,
                      hold: AppleRejoinHold, context: EarlierShareContext, curriculum: Curriculum,
                      apple: CloudProjection.AppleCatalog) throws -> EarlierShareWrite? {
        try Task.checkCancellation()
        return try CloudProjection.confirmEarlierShare(proposal, decision: .confirm, in: local, against: predecessor,
                                                        holding: hold, context: context, curriculum: curriculum, apple: apple)
    }

    func settleShare(_ write: EarlierShareWrite, result: CloudSaveResult, local: Replica, hold: AppleRejoinHold,
                     context: EarlierShareContext, curriculum: Curriculum, apple: CloudProjection.AppleCatalog) throws -> AppleRejoinHold? {
        try Task.checkCancellation()
        return try CloudProjection.settleEarlierShare(write, result: result, in: local, holding: hold, context: context,
                                                       curriculum: curriculum, apple: apple)
    }

    func recoverShare(_ pending: PendingEarlierShare, observed: CourseRecordPayload.Checked, local: Replica, hold: AppleRejoinHold,
                      context: EarlierShareContext, curriculum: Curriculum, apple: CloudProjection.AppleCatalog) throws -> AppleRejoinHold? {
        try Task.checkCancellation()
        return try CloudProjection.recoverEarlierShare(pending, from: observed, in: local, holding: hold, context: context,
                                                        curriculum: curriculum, apple: apple)
    }
}
