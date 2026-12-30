import Foundation

public enum OpenInviteError: Error, Hashable, Sendable {
    case badSignature
    case ended
    case badClaim
    case badReply
    case tooLarge(bytes: Int, ceiling: Int)
    case unavailable
    case refusedByICloud(code: Int)
    case tooManyLive
    case notReady
    case yourOwnLink
    case gone
    case rescinded
    case spent
    case notComparing
}
