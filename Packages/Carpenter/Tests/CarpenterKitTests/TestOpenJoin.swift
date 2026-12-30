@testable import CarpenterApp
@testable import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@MainActor
func joinByOpenLink(
    _ opener: AppSession, into room: RoomID, of host: AppSession, mode: OpenInvite.Mode,
    through mailbox: InMemoryMailbox, scheme: String = OpenLinkScene.scheme, rounds: Int = 8
) async throws -> OpenInvite {
    let made = try await host.makeOpenInvite(in: room, mode: mode, scheme: scheme, through: mailbox)
    _ = try await opener.takeOpenInvite(from: made.link, scheme: scheme, through: mailbox)
    for _ in 0..<rounds {
        try await host.sync(through: mailbox)
        try await opener.sync(through: mailbox)
        try await matchIfBothCompare(made.invite.id, host, opener, through: mailbox)
    }
    return made.invite
}

@MainActor
func matchIfBothCompare(_ id: UUID, _ host: AppSession, _ opener: AppSession, through mailbox: InMemoryMailbox) async throws {
    guard case .comparing? = host.openInviteStatus(id), case .comparing? = opener.takenOpenInviteStatus(id) else { return }
    try await host.confirmOpenInviteMatch(id, through: mailbox)
    try await opener.confirmOpenInviteMatch(id, through: mailbox)
}

@MainActor
final class OpenLinkScene {
    static let scheme = "bullet"

    let clock = TestClock(now: TestSession.now)
    let mailbox: InMemoryMailbox
    let inviterKeychain = InMemoryKeychainStore()
    let inviterRoot = TestScratch.root.appending(path: "carpenter-test-\(UUID().uuidString)")
    let relay = InMemoryEntrySync.Relay()
    private(set) var inviter: AppSession
    private(set) var room = RoomID()

    private init() {
        mailbox = InMemoryMailbox(clock: clock)
        inviter = TestSession.make(keychain: inviterKeychain, at: inviterRoot, clock: clock)
    }

    static func make(access: RoomAccess? = nil, devices: Bool = false) async throws -> OpenLinkScene {
        let scene = OpenLinkScene()
        if devices { scene.inviter.syncDevices(through: InMemoryEntrySync(relay: scene.relay)) }
        await scene.inviter.load()
        try await scene.inviter.createIdentity(displayName: "Inviter")
        if let access {
            scene.room = try await scene.inviter.createRoom(named: "Kitchen", access: access)
        } else {
            scene.room = try await scene.inviter.createRoom(named: "Kitchen")
        }
        return scene
    }

    func person(_ name: String, keychain: InMemoryKeychainStore = InMemoryKeychainStore(), at root: URL? = nil)
        async throws -> AppSession
    {
        let session = TestSession.make(keychain: keychain, at: root, clock: clock)
        await session.load()
        try await session.createIdentity(displayName: name)
        return session
    }

    func sibling() async throws -> AppSession {
        let tablet = TestSession.make(keychain: await inviterKeychain.sibling(), clock: clock)
        tablet.syncDevices(through: InMemoryEntrySync(relay: relay))
        await tablet.load()
        try await inviter.approveNewDevice(tablet)
        let room = room
        await tablet.settleDeviceSync { tablet.rooms.contains { $0.id == room } }
        return tablet
    }

    func restartInviter() async -> AppSession {
        inviter = TestSession.make(keychain: inviterKeychain, at: inviterRoot, clock: clock)
        await inviter.load()
        return inviter
    }

    func link(_ mode: OpenInvite.Mode, by maker: AppSession? = nil, in room: RoomID? = nil) async throws
        -> (invite: OpenInvite, link: URL)
    {
        try await (maker ?? inviter).makeOpenInvite(in: room ?? self.room, mode: mode, scheme: Self.scheme, through: mailbox)
    }

    @discardableResult
    func take(_ link: URL, by opener: AppSession) async throws -> OpenInvite {
        try await opener.takeOpenInvite(from: link, scheme: Self.scheme, through: mailbox)
    }

    func takeAsAnOlderVersion(_ link: URL, by opener: AppSession) async throws {
        let invite = try await take(link, by: opener)
        let index = try #require(opener.persisted.openInvitesTaken.firstIndex { $0.invite.id == invite.id })
        let claim = opener.persisted.openInvitesTaken[index].claim.withoutConsent
        opener.persisted.openInvitesTaken[index].claim = claim
        let note = OpenDropNote(
            name: claim.noteName, kind: OpenDropWire.claim,
            sealed: try OpenSeal.seal(
                try AppSession.noteEncoder.encode(claim), to: invite.inviterKeys, invite: invite.id,
                kind: OpenDropWire.claim))
        try await write(note, into: invite, as: try await account(of: opener))
    }

    func rounds(_ count: Int, _ sessions: [AppSession], matching id: UUID? = nil) async throws {
        for _ in 0..<count {
            for session in sessions { try await session.sync(through: mailbox) }
            guard let id else { continue }
            for opener in sessions where opener !== inviter { try await matchIfBothCompare(id, inviter, opener, through: mailbox) }
        }
    }

    func isIn(_ person: AppSession, by session: AppSession? = nil) -> Bool {
        (session ?? inviter).roster(of: room).members.contains(person.me)
    }

    func notes(of id: UUID) async -> [String: [String: PacketField]] {
        (await mailbox.storedOpenDrop(of: id)?.notes ?? [:]).mapValues(\.fields)
    }

    func dropExists(_ id: UUID) async -> Bool { await mailbox.storedOpenDrop(of: id) != nil }

    func account(of session: AppSession) async throws -> String {
        let pairs = try #require(session.pairs())
        return await mailbox.account(in: pairs)
    }

    func secret(of link: URL) throws -> Data {
        try #require(InviteLink.readOpen(link, scheme: Self.scheme)).secret
    }

    func claimNote(
        for invite: OpenInvite, secret: Data, by person: Identity, sealedFor sealing: OpenInvite? = nil
    ) throws -> OpenDropNote {
        let code = JoinerCode(keys: person.publicKeys, commitment: JoinCommitment.of(JoinCommitment.nonce()))
        let claim = try OpenClaim.make(for: invite, secret: secret, code: code)
        let target = sealing ?? invite
        return OpenDropNote(
            name: claim.noteName, kind: OpenDropWire.claim,
            sealed: try OpenSeal.seal(
                try AppSession.noteEncoder.encode(claim), to: target.inviterKeys, invite: target.id,
                kind: OpenDropWire.claim))
    }

    func write(_ note: OpenDropNote, into invite: OpenInvite, as account: String) async throws {
        try await mailbox.writeAnything(named: note.name, kind: note.kind, sealed: note.sealed, into: invite.drop, as: account)
    }

    func payloadTypes(in room: RoomID? = nil, of session: AppSession? = nil) -> [PayloadType] {
        let reader = session ?? inviter
        let room = room ?? self.room
        let open = reader.entryOpener()
        return reader.replica.allEntries.filter { $0.room == room }.compactMap { open($0)?.type }
    }
}

extension AppSession {
    var me: ParticipantID { enrolment!.identity.id }
}
