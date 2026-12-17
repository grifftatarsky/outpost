import CarpenterJoining
import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@MainActor
@Suite("A tap's arrivals reach the app once its sheet closes, and an invite goes back only to the phone it tapped", .tags(.membership))
struct TappingCoordinatorTests {
    private final class FakeLink: TapTransport {
        var phase: TapSwap.Phase = .looking(closest: nil)
        var number: TapSwap.Number?
        var trouble: TapTrouble?
        var hasSwapped = false
        var onArrival: ((String) -> Void)?

        let handing: String
        private(set) var started = false
        private(set) var stopped = false
        private(set) var narrowed = false
        private(set) var accepted = false
        private(set) var handedOver: [String] = []

        init(handing: String) {
            self.handing = handing
        }

        func start() { started = true }
        func accept() { accepted = true }
        func handOver(_ text: String) { handedOver.append(text) }
        func keepOnlyThePartner() { narrowed = true }
        func stop() { stopped = true }

        func swap(receiving text: String) {
            hasSwapped = true
            onArrival?(text)
        }
    }

    private let scheme = "tappingtest"
    private var links: [FakeLink] { made.links }
    private let made = Made()

    private final class Made {
        var links: [FakeLink] = []
    }

    private func coordinator(lingers: Duration = .seconds(180)) -> TappingCoordinator {
        let made = made
        return TappingCoordinator(scheme: scheme, closesAfter: .zero, lingers: lingers) { link in
            let fake = FakeLink(handing: link)
            made.links.append(fake)
            return fake
        }
    }

    private func code() -> JoinerCode {
        let keys = Identity.generate().publicKeys
        return JoinerCode(keys: keys, commitment: JoinCommitment.of(TestInvite.nonce(for: keys)))
    }

    private func codeLink(_ code: JoinerCode) throws -> String {
        try InviteLink.url(offering: code, scheme: scheme).absoluteString
    }

    private func invite() throws -> Invite {
        let inviter = Identity.generate()
        return Invite(
            attestation: try TestInvite.issue(
                joining: RoomID(), joinerKeys: Identity.generate().publicKeys, by: inviter, at: Date()),
            pair: try SignedPairLink.sign(
                PairLink(account: "_inviter", url: URL(string: "https://www.icloud.com/share/example")!),
                by: inviter))
    }

    private func settle(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func swapped(
        _ tapping: TappingCoordinator, theirs: JoinerCode, into arrived: @escaping (URL) -> Void
    ) async throws -> FakeLink {
        try tapping.start(offering: code(), arrived: arrived)
        let link = try #require(links.last)
        link.swap(receiving: try codeLink(theirs))
        await settle { !tapping.isShowing }
        tapping.finish()
        return link
    }

    @Test("Starting hands the transport this phone's code as a link in the app's own scheme, and shows the sheet")
    func startHandsOverTheCodeLink() throws {
        let tapping = coordinator()
        let mine = code()
        try tapping.start(offering: mine) { _ in }

        let link = try #require(links.first)
        #expect(link.started)
        #expect(tapping.isShowing)
        let handed = try #require(URL(string: link.handing))
        #expect(InviteLink.read(handed, scheme: scheme) == .code(mine))
    }

    @Test("A code that arrives while the sheet is up waits for it to close, then reaches the app")
    func arrivalsWaitForTheSheet() async throws {
        let tapping = coordinator()
        var arrived: [URL] = []
        try tapping.start(offering: code()) { arrived.append($0) }
        let link = try #require(links.first)
        let theirs = try codeLink(code())

        link.swap(receiving: theirs)
        #expect(arrived.isEmpty, "the code opened a screen under the sheet that is still showing")

        await settle { !tapping.isShowing }
        #expect(!tapping.isShowing, "the sheet did not close after the swap")
        tapping.finish()

        #expect(arrived.map(\.absoluteString) == [theirs])
        #expect(link.narrowed, "the link stayed open to every phone, not only the partner")
        #expect(!link.stopped)
    }

    @Test("Closing the sheet before any swap stops the transport and hands the app nothing")
    func closingBeforeASwapStops() throws {
        let tapping = coordinator()
        var arrived: [URL] = []
        try tapping.start(offering: code()) { arrived.append($0) }
        let link = try #require(links.first)

        tapping.isShowing = false
        tapping.finish()

        #expect(link.stopped)
        #expect(arrived.isEmpty)
        #expect(tapping.phase == .looking(closest: nil))
    }

    @Test("An invite goes back over the same connection to the code that came by tap, and to no other")
    func inviteGoesBackOnlyToTheTappedCode() async throws {
        let tapping = coordinator()
        let theirs = code()
        let link = try await swapped(tapping, theirs: theirs) { _ in }
        let issued = try invite()

        tapping.handBack(issued, to: try codeLink(code()))
        #expect(link.handedOver.isEmpty, "an invite for a code pasted from elsewhere went to the tapped phone")

        tapping.handBack(issued, to: try theirs.encoded())
        let sent = try #require(link.handedOver.first.flatMap(URL.init(string:)))
        #expect(link.handedOver.count == 1)
        #expect(InviteLink.read(sent, scheme: scheme) == .invite(issued))
    }

    @Test("Once the link has lingered its time it closes, and an invite made after that is not sent")
    func theLinkCloses() async throws {
        let tapping = coordinator(lingers: .milliseconds(20))
        let theirs = code()
        let link = try await swapped(tapping, theirs: theirs) { _ in }

        await settle { link.stopped }
        #expect(link.stopped, "the link stayed open after its time")
        tapping.handBack(try invite(), to: try theirs.encoded())
        #expect(link.handedOver.isEmpty)
    }

    @Test("Something that arrives after the sheet has closed goes to the app at once")
    func laterArrivalsGoStraightThrough() async throws {
        let tapping = coordinator()
        var arrived: [URL] = []
        let link = try await swapped(tapping, theirs: code()) { arrived.append($0) }
        let back = try InviteLink.url(inviting: invite(), scheme: scheme)

        link.onArrival?(back.absoluteString)

        #expect(arrived.last == back)
        #expect(arrived.count == 2)
    }

    @Test("Starting again stops the last link and forgets the codes it brought")
    func startingAgainForgets() async throws {
        let tapping = coordinator()
        let theirs = code()
        let first = try await swapped(tapping, theirs: theirs) { _ in }

        try tapping.start(offering: code()) { _ in }
        let second = try #require(links.last)
        tapping.handBack(try invite(), to: try theirs.encoded())

        #expect(first.stopped)
        #expect(second.handedOver.isEmpty, "a code tapped in an earlier session still received an invite")
        #expect(first.handedOver.isEmpty)
    }

    @Test("What the sheet shows is what the transport says, and accepting reaches the transport")
    func theSheetReadsTheTransport() throws {
        let tapping = coordinator()
        try tapping.start(offering: code()) { _ in }
        let link = try #require(links.first)

        link.phase = .touching
        link.trouble = .noLocalNetwork
        #expect(tapping.phase == .touching)
        #expect(tapping.trouble == .noLocalNetwork)

        tapping.accept()
        #expect(link.accepted)
    }
}
