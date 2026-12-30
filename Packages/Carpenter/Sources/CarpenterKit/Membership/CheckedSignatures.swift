import Synchronization

public final class CheckedSignatures: Sendable {
    private enum Question: Hashable {
        case isAuthentic(MembershipAttestation)
        case confirms(JoinConfirmedBody, MembershipAttestation)
        case consents(JoinConsentedBody, MembershipAttestation)
    }

    private let answers = Mutex<[Question: Bool]>([:])

    public init() {}

    func isAuthentic(_ attestation: MembershipAttestation) -> Bool {
        answer(.isAuthentic(attestation)) { attestation.isAuthentic }
    }

    func confirms(_ confirmation: JoinConfirmedBody, _ attestation: MembershipAttestation) -> Bool {
        answer(.confirms(confirmation, attestation)) { (try? confirmation.verify(confirming: attestation)) != nil }
    }

    func consents(_ consented: JoinConsentedBody, _ attestation: MembershipAttestation) -> Bool {
        answer(.consents(consented, attestation)) { (try? consented.verify(consentingTo: attestation)) != nil }
    }

    public func forget() {
        answers.withLock { $0.removeAll() }
    }

    private func answer(_ question: Question, by checking: () -> Bool) -> Bool {
        if let known = answers.withLock({ $0[question] }) { return known }
        let answer = checking()
        answers.withLock { $0[question] = answer }
        return answer
    }
}
