import Foundation

public struct RoomRoster: Hashable, Sendable {
    public let room: RoomID

    public private(set) var founder: ParticipantID?

    public private(set) var name: String?

    public private(set) var requests: [ParticipantID: MembershipAttestation] = [:]

    private var admissionsByInvitation: [Data: Set<ParticipantID>] = [:]

    private var refusalsByInvitation: [Data: Set<ParticipantID>] = [:]

    public var admissions: [ParticipantID: Set<ParticipantID>] {
        requests.compactMapValues { admissionsByInvitation[$0.signature] }
    }

    public var refusals: [ParticipantID: Set<ParticipantID>] {
        requests.compactMapValues { refusalsByInvitation[$0.signature] }
    }

    private func admitters(of joiner: ParticipantID) -> Set<ParticipantID> {
        requests[joiner].flatMap { admissionsByInvitation[$0.signature] } ?? []
    }

    private func refusers(of joiner: ParticipantID) -> Set<ParticipantID> {
        requests[joiner].flatMap { refusalsByInvitation[$0.signature] } ?? []
    }

    public private(set) var access: RoomAccess = .open

    public private(set) var removals: [ParticipantID: Removal] = [:]

    public private(set) var departures: [ParticipantID: Departure] = [:]

    private var established: Set<ParticipantID> = []

    private var confirmations: [Data: Date] = [:]

    private var opened: Set<Data> = []

    private var consentsUsed: [Data: Data] = [:]

    private var rescinded: Set<Data> = []

    private var spent: Set<Data> = []

    public private(set) var counted: Set<EntryHash> = []

    public struct Removal: Hashable, Sendable {
        public let removed: ParticipantID
        public let by: ParticipantID
        public let at: Date
        public let entry: EntryHash

        public init(removed: ParticipantID, by: ParticipantID, at: Date, entry: EntryHash) {
            self.removed = removed
            self.by = by
            self.at = at
            self.entry = entry
        }
    }

    public struct Departure: Hashable, Sendable {
        public let member: ParticipantID
        public let at: Date
        public let entry: EntryHash

        public init(member: ParticipantID, at: Date, entry: EntryHash) {
            self.member = member
            self.at = at
            self.entry = entry
        }
    }

    public init(room: RoomID) {
        self.room = room
    }

    public var members: Set<ParticipantID> { established }

    public var invited: Set<ParticipantID> {
        Set(requests.filter { !rescinded.contains($0.value.signature) }.keys)
            .subtracting(established)
    }

    public func wasRescinded(_ person: ParticipantID) -> Bool {
        requests[person].map { !isOpen($0) } ?? false
    }

    public var confirmed: Set<ParticipantID> {
        Set(requests.filter { confirmations[$0.value.signature] != nil }.keys)
            .subtracting(established)
            .filter { !wasRescinded($0) }
    }

    private func confirmation(of person: ParticipantID) -> Date? {
        requests[person].flatMap { confirmations[$0.signature] }
    }

    public func isOpen(_ attestation: MembershipAttestation) -> Bool {
        !rescinded.contains(attestation.signature) && !spent.contains(attestation.signature)
    }

    public func confirmedAt(_ person: ParticipantID) -> Date? { confirmation(of: person) }

    public func hasConfirmed(_ person: ParticipantID) -> Bool { confirmation(of: person) != nil }

    public func hasConfirmed(_ attestation: MembershipAttestation) -> Bool {
        confirmations[attestation.signature] != nil
    }

    public func hasOpened(_ attestation: MembershipAttestation) -> Bool {
        opened.contains(attestation.signature)
    }

    public func rewrapTargets(of member: ParticipantID) -> Set<ParticipantID> {
        var targets = members
        targets.remove(member)
        for (joiner, attestation) in requests
        where refusalsByInvitation[attestation.signature]?.contains(member) == true {
            targets.remove(joiner)
        }
        return targets
    }

    public func removal(of person: ParticipantID) -> Removal? { removals[person] }

    public func departure(of person: ParticipantID) -> Departure? { departures[person] }

    public var absent: Set<ParticipantID> { Set(removals.keys).union(departures.keys) }

    public func mayWrite(_ person: ParticipantID) -> Bool {
        removals[person] == nil && departures[person] == nil
    }

    public func hasRefused(_ joiner: ParticipantID, by member: ParticipantID) -> Bool {
        refusers(of: joiner).contains(member)
    }

    public func whoRefused(_ joiner: ParticipantID) -> Set<ParticipantID> {
        refusers(of: joiner)
    }

    public func hasDecided(on joiner: ParticipantID, as viewer: ParticipantID) -> Bool {
        admitters(of: joiner).contains(viewer) || refusers(of: joiner).contains(viewer)
    }

    public func pending(for viewer: ParticipantID, at instant: Date) -> [MembershipAttestation] {
        guard access.approvers(among: established, founder: founder).contains(viewer) else {
            return []
        }
        return requests
            .filter {
                $0.key != viewer && !established.contains($0.key)
                    && !hasDecided(on: $0.key, as: viewer)
                    && isOpen($0.value)
                    && !($0.value.hasLapsed(at: instant)
                        && confirmations[$0.value.signature] == nil)
            }
            .values
            .sorted { $0.issuedAt < $1.issuedAt }
    }

    public func awaitingConfirmation(by inviter: ParticipantID) -> [MembershipAttestation] {
        guard access.approvers(among: established, founder: founder).isEmpty else { return [] }
        return requests.values
            .filter {
                $0.inviter == inviter && established.contains($0.joiner)
                    && !hasDecided(on: $0.joiner, as: inviter)
            }
            .sorted { $0.issuedAt < $1.issuedAt }
    }

    public struct PendingInvitation: Hashable, Sendable {
        public let joiner: ParticipantID
        public let joinerKeys: IdentityPublicKeys
        public let invitedBy: ParticipantID
        public let issuedAt: Date
        public let expiresAt: Date

        public var isIndefinite: Bool { expiresAt >= .distantFuture }
    }

    public func pendingInvitations(at instant: Date) -> [PendingInvitation] {
        requests.values
            .filter {
                !established.contains($0.joiner)
                    && !($0.hasLapsed(at: instant) && confirmations[$0.signature] == nil)
                    && isOpen($0)
            }
            .map {
                PendingInvitation(
                    joiner: $0.joiner, joinerKeys: $0.joinerKeys, invitedBy: $0.inviter,
                    issuedAt: $0.issuedAt, expiresAt: $0.expiresAt)
            }
            .sorted {
                $0.issuedAt == $1.issuedAt
                    ? $0.joiner.rawValue.lexicographicallyPrecedes($1.joiner.rawValue)
                    : $0.issuedAt < $1.issuedAt
            }
    }

    public func lapsedInvitations(at instant: Date) -> [PendingInvitation] {
        requests.values
            .filter {
                !established.contains($0.joiner) && $0.hasLapsed(at: instant)
                    && confirmations[$0.signature] == nil
                    && isOpen($0)
            }
            .map {
                PendingInvitation(
                    joiner: $0.joiner, joinerKeys: $0.joinerKeys, invitedBy: $0.inviter,
                    issuedAt: $0.issuedAt, expiresAt: $0.expiresAt)
            }
            .sorted {
                $0.expiresAt == $1.expiresAt
                    ? $0.joiner.rawValue.lexicographicallyPrecedes($1.joiner.rawValue)
                    : $0.expiresAt > $1.expiresAt
            }
    }

    public mutating func set(access newAccess: RoomAccess, by author: ParticipantID) {
        guard author == founder, established.contains(author) else { return }
        access = newAccess
    }

    private func isAdmitted(_ joiner: ParticipantID) -> Bool {
        guard let attestation = requests[joiner] else { return false }

        guard confirmations[attestation.signature] != nil else { return false }

        guard isOpen(attestation) else { return false }

        let admitters = (admissionsByInvitation[attestation.signature] ?? []).intersection(established)
        let refusers = (refusalsByInvitation[attestation.signature] ?? []).intersection(established)

        switch access {
        case .open:
            return true
        case .founder:
            return founder.map { admitters.contains($0) } ?? false
        case .member(let who):
            return admitters.contains(who)
        case .anyMember:
            return !admitters.isEmpty
        case .atLeast(let count):
            return admitters.count >= effectiveThreshold(count, admitting: joiner)
        case .unanimous:
            guard refusers.isEmpty else { return false }
            let mustAgree = established.subtracting([joiner])
            return !mustAgree.isEmpty && mustAgree.isSubset(of: admitters)
        }
    }

    public func effectiveThreshold(_ chosen: Int, admitting joiner: ParticipantID) -> Int {
        let eligible = established.subtracting([joiner]).count
        return max(1, min(chosen, eligible))
    }

    public func isUnanimous(_ joiner: ParticipantID) -> Bool {
        refusers(of: joiner).isEmpty && !admitters(of: joiner).isEmpty
    }

    public func verify(
        _ attestation: MembershipAttestation,
        inviterKeys: IdentityPublicKeys,
        at instant: Date,
        allowingExpired: Bool = false
    ) throws {
        guard attestation.room == room else { throw MembershipError.wrongRoom }
        guard members.contains(attestation.inviter) else {
            throw MembershipError.inviterNotAMember
        }
        guard isOpen(attestation) else { throw MembershipError.invitationWithdrawn }
        try attestation.verify(
            against: inviterKeys, at: instant, allowingExpired: allowingExpired)
    }

    // MARK: Building the member list from the log

    public static let rosterShaping: Set<PayloadType> = [
        .roomProfile, .roomAccess, .joinRequest, .joinConfirmed, .invitationRescinded, .admission,
        .removal, .departure, .joinConsented,
    ]

    enum Change: Sendable {
        case profile(RoomProfileBody)
        case access(RoomAccess)
        case request(MembershipAttestation)
        case confirmation(JoinConfirmedBody)
        case consent(JoinConsentedBody)
        case rescinded(Data)
        case admission(AdmissionBody)
        case removal(ParticipantID)
        case departure

        init?(_ payload: Payload) {
            let change: Change? = switch payload.type {
            case .roomProfile: (try? payload.decode(RoomProfileBody.self)).map(Change.profile)
            case .roomAccess: (try? payload.decode(RoomAccessBody.self)).map { .access($0.access) }
            case .joinRequest: (try? payload.decode(JoinRequestBody.self)).map { .request($0.attestation) }
            case .joinConfirmed: (try? payload.decode(JoinConfirmedBody.self)).map(Change.confirmation)
            case .joinConsented: (try? payload.decode(JoinConsentedBody.self)).map(Change.consent)
            case .invitationRescinded:
                (try? payload.decode(InvitationRescindedBody.self)).map { .rescinded($0.invitation) }
            case .admission: (try? payload.decode(AdmissionBody.self)).map(Change.admission)
            case .removal: (try? payload.decode(RemovalBody.self)).map { .removal($0.removed) }
            case .departure: .departure
            default: nil
            }
            guard let change else { return nil }
            self = change
        }
    }

    public mutating func apply(_ entry: RenderedEntry, body: Payload) {
        if let change = Change(body) { apply(change, in: entry, signatures: CheckedSignatures()) }
    }

    mutating func apply(_ change: Change, in entry: RenderedEntry, signatures: CheckedSignatures) {
        switch change {
        case .profile(let profile):
            if founder == nil, profile.founds(room, by: entry.author) {
                founder = entry.author
                establish(entry.author)
            }
            guard established.contains(entry.author) else { return }
            name = profile.name
            counted.insert(entry.id)

        case .access(let access):
            set(access: access, by: entry.author)

        case .request(let attestation):
            guard attestation.room == room,
                attestation.inviter == entry.author,
                established.contains(entry.author),
                signatures.isAuthentic(attestation)
            else { return }
            requests[attestation.joiner] = attestation
            counted.insert(entry.id)

            if isAdmitted(attestation.joiner) { establish(attestation.joiner) }

        case .confirmation(let confirmation):
            guard established.contains(entry.author),
                let attestation = requests[confirmation.joiner],
                signatures.confirms(confirmation, attestation)
            else { return }
            opened.insert(attestation.signature)
            confirm(attestation, by: entry)

        case .consent(let consented):
            guard established.contains(entry.author),
                let attestation = requests[consented.consent.joiner],
                attestation.inviter == entry.author,
                consentsUsed[attestation.joinerCommitment, default: attestation.signature] == attestation.signature,
                signatures.consents(consented, attestation)
            else { return }
            consentsUsed[attestation.joinerCommitment] = attestation.signature
            confirm(attestation, by: entry)

        case .rescinded(let invitation):
            guard established.contains(entry.author),
                let attestation = requests.values.first(where: { $0.signature == invitation })
            else { return }
            guard !established.contains(attestation.joiner) else { return }
            rescinded.insert(invitation)

        case .admission(let decision):
            guard established.contains(entry.author) else { return }
            let invitation = decision.invitation
            if decision.admitted {
                admissionsByInvitation[invitation, default: []].insert(entry.author)
                refusalsByInvitation[invitation]?.remove(entry.author)
            } else {
                refusalsByInvitation[invitation, default: []].insert(entry.author)
                admissionsByInvitation[invitation]?.remove(entry.author)
            }

            guard requests[decision.joiner] != nil else { return }
            if isAdmitted(decision.joiner) { establish(decision.joiner) }

        case .removal(let removed):
            apply(removalOf: removed, by: entry.author, at: entry.wallTime, entry: entry.id)

        case .departure:
            apply(departureOf: entry.author, at: entry.wallTime, entry: entry.id)
        }
    }

    private mutating func confirm(_ attestation: MembershipAttestation, by entry: RenderedEntry) {
        counted.insert(entry.id)
        let already = confirmations[attestation.signature] ?? entry.wallTime
        confirmations[attestation.signature] = Swift.min(already, entry.wallTime)
        if isAdmitted(attestation.joiner) { establish(attestation.joiner) }
    }

    private mutating func establish(_ person: ParticipantID) {
        established.insert(person)
        removals[person] = nil
        departures[person] = nil
    }

    private mutating func apply(
        removalOf removed: ParticipantID, by author: ParticipantID, at when: Date, entry: EntryHash
    ) {
        guard established.contains(author), established.contains(removed) else { return }

        guard removed != author else { return }

        guard removals[removed] == nil else { return }

        removals[removed] = Removal(removed: removed, by: author, at: when, entry: entry)
        established.remove(removed)

        if let attestation = requests[removed] {
            admissionsByInvitation[attestation.signature] = nil
            refusalsByInvitation[attestation.signature] = nil
        }
        spend(requests[removed])
        requests[removed] = nil
        endInvitations(madeBy: removed)
    }

    private mutating func endInvitations(madeBy inviter: ParticipantID) {
        for attestation in requests.values where attestation.inviter == inviter && !established.contains(attestation.joiner) {
            spend(attestation)
        }
    }

    private mutating func spend(_ attestation: MembershipAttestation?) {
        guard let attestation else { return }
        spent.insert(attestation.signature)
        confirmations[attestation.signature] = nil
    }

    private mutating func apply(
        departureOf member: ParticipantID, at when: Date, entry: EntryHash
    ) {
        guard established.contains(member) else { return }

        departures[member] = Departure(member: member, at: when, entry: entry)
        established.remove(member)

        if let attestation = requests[member] {
            admissionsByInvitation[attestation.signature] = nil
            refusalsByInvitation[attestation.signature] = nil
        }
        spend(requests[member])
        requests[member] = nil
    }

    public var keyRotator: ParticipantID? {
        if let founder, established.contains(founder) { return founder }
        return established.min { $0.rawValue.lexicographicallyPrecedes($1.rawValue) }
    }
}
