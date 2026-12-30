import CarpenterKit
import Foundation

struct OpenInviteMade: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable {
        case waiting
        case spent
        case answered
        case read
        case comparing
        case matched
        case refused
        case ended
        case rescinded
        case tripped
    }

    var invite: OpenInvite
    var secret: Data
    var stage: Stage
    var claim: Data?
    var code: JoinerCode?
    var issued: Invite?
    var opening: Data?
    var letIn: Bool?
    var ahead: OpenClaimAhead?
    var claimedAt: Date?
    var lettingIn: Bool?
    var staysOpen: Bool?

    init(invite: OpenInvite, secret: Data, stage: Stage = .waiting) {
        self.invite = invite
        self.secret = secret
        self.stage = stage
    }
}

struct OpenInviteTaken: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable {
        case claimed
        case answered
        case replied
        case matched
        case refused
        case gone
        case ended
    }

    var invite: OpenInvite
    var claim: OpenClaim
    var answer: Invite?
    var stage: Stage
    var triedToReply: Bool?
    var gotIn: Bool?
    var isLetIn: Bool?
    var claimLanded: Bool?
    var staysOpen: Bool?

    init(invite: OpenInvite, claim: OpenClaim, stage: Stage = .claimed) {
        self.invite = invite
        self.claim = claim
        self.stage = stage
    }
}

public enum OpenInviteStatus: Hashable, Sendable {
    case waiting
    case answered(ParticipantID)
    case comparing(phrase: String, with: ParticipantID)
    case matched
    case joined(ParticipantID)
    case refused
    case ended
    case rescinded
    case tripped
}

public enum TakenOpenInviteStatus: Hashable, Sendable {
    case waiting
    case comparing(phrase: String)
    case joining
    case joined
    case refused
    case gone
    case ended
}
