import CarpenterKit
import Foundation
import Observation

@MainActor
public protocol TapTransport: AnyObject {
    var phase: TapSwap.Phase { get }
    var number: TapSwap.Number? { get }
    var trouble: TapTrouble? { get }
    var hasSwapped: Bool { get }
    var onArrival: ((String) -> Void)? { get set }
    func start()
    func accept()
    func handOver(_ text: String)
    func keepOnlyThePartner()
    func stop()
}

@MainActor
@Observable
public final class TappingCoordinator {
    public var isShowing = false
    private var transport: (any TapTransport)?

    @ObservationIgnored private var arrivals: [String] = []
    @ObservationIgnored private var tappedCodes: Set<String> = []
    @ObservationIgnored private var arrived: (URL) -> Void = { _ in }

    private let scheme: String
    private let closesAfter: Duration
    private let lingers: Duration
    private let connect: (String) -> any TapTransport

    public init(
        scheme: String,
        closesAfter: Duration = .milliseconds(900),
        lingers: Duration = .seconds(180),
        connect: @escaping (String) -> any TapTransport
    ) {
        self.scheme = scheme
        self.closesAfter = closesAfter
        self.lingers = lingers
        self.connect = connect
    }

    public var phase: TapSwap.Phase { transport?.phase ?? .looking(closest: nil) }
    public var number: TapSwap.Number? { transport?.number }
    public var trouble: TapTrouble? { transport?.trouble }

    public func start(offering code: JoinerCode, arrived: @escaping (URL) -> Void) throws {
        let link = try InviteLink.url(offering: code, scheme: scheme)
        transport?.stop()
        tappedCodes = []
        self.arrived = arrived
        let started = connect(link.absoluteString)
        started.onArrival = { [weak self] text in self?.received(text) }
        started.start()
        transport = started
        isShowing = true
    }

    public func accept() {
        transport?.accept()
    }

    public func finish() {
        guard let finished = transport else { return }
        let held = arrivals
        arrivals = []
        guard finished.hasSwapped else {
            stop()
            return
        }
        finished.keepOnlyThePartner()
        for text in held { route(text) }
        Task { [weak self, lingers] in
            try? await Task.sleep(for: lingers)
            guard let self, self.transport === finished else { return }
            self.stop()
        }
    }

    public func handBack(_ invite: Invite, to joinerCode: String) {
        guard let transport, tappedCodes.contains(InviteLink.payload(in: joinerCode)),
            let link = try? InviteLink.url(inviting: invite, scheme: scheme)
        else { return }
        transport.handOver(link.absoluteString)
    }

    public func stop() {
        transport?.stop()
        transport = nil
    }

    private func received(_ text: String) {
        guard isShowing else { return route(text) }
        arrivals.append(text)
        Task { [weak self, closesAfter] in
            try? await Task.sleep(for: closesAfter)
            self?.isShowing = false
        }
    }

    private func route(_ text: String) {
        guard let url = URL(string: text) else { return }
        if case .code(let code)? = InviteLink.read(url, scheme: scheme), let raw = try? code.encoded() {
            tappedCodes.insert(raw)
        }
        arrived(url)
    }
}

#if os(iOS)
    extension TapSwapper: TapTransport {}

    extension TappingCoordinator {
        public static var canTap: Bool { TapSwapper.canMeasure }

        public convenience init(serviceType: String, scheme: String) {
            self.init(scheme: scheme) { link in TapSwapper(serviceType: serviceType, handingOver: link) }
        }
    }
#endif
