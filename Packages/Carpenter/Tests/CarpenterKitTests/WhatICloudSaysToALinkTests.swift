import CarpenterKit
import CloudKit
import Testing

@testable import CarpenterCloudKit

@Suite("What iCloud's answers mean for an open link's drop", .tags(.membership))
struct WhatICloudSaysToALinkTests {
    @Test("A record type the schema lacks is a refusal, not a failure to try again", arguments: [
        CKError.Code.invalidArguments, .serverRejectedRequest,
    ])
    func aMissingTypeIsARefusal(_ code: CKError.Code) {
        let said = CloudKitMailbox.writeFailure(CKError(code)) as? OpenInviteError
        #expect(said == .refusedByICloud(code: code.rawValue))
    }

    @Test("A bad connection is not a refusal", arguments: [
        CKError.Code.networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy,
    ])
    func aBadConnectionIsNot(_ code: CKError.Code) {
        #expect(CloudKitMailbox.writeFailure(CKError(code)) is CKError)
    }

    @Test("With no connection at all, nothing was sent")
    func noConnectionSentNothing() {
        #expect(CloudKitMailbox.writeFailure(CKError(.networkUnavailable)) as? MailboxError == .notSent)
    }

    @Test("A drop that is gone is gone")
    func goneIsGone() {
        #expect(CloudKitMailbox.writeFailure(CKError(.zoneNotFound)) as? OpenInviteError == .gone)
    }
}
