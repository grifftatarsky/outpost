import CryptoKit
import Foundation

public struct DeviceCertificate: Hashable, Sendable, Codable {
    public var participant: ParticipantID
    public var device: DeviceID
    public var devicePublicKey: Data
    public var issuedAt: Date
    public var signature: Data
    public var agreementKey: Data?
    public var approvedBy: DeviceID?
    public var approval: Data?
    public var recoverySignature: Data?
    public var sealingKey: Data?
    public var joined: Bool?

    public init(
        participant: ParticipantID,
        device: DeviceID,
        devicePublicKey: Data,
        issuedAt: Date,
        signature: Data,
        agreementKey: Data? = nil,
        approvedBy: DeviceID? = nil,
        approval: Data? = nil,
        recoverySignature: Data? = nil,
        sealingKey: Data? = nil,
        joined: Bool? = nil
    ) {
        self.participant = participant
        self.device = device
        self.devicePublicKey = devicePublicKey
        self.issuedAt = issuedAt
        self.signature = signature
        self.agreementKey = agreementKey
        self.approvedBy = approvedBy
        self.approval = approval
        self.recoverySignature = recoverySignature
        self.sealingKey = sealingKey
        self.joined = joined
    }

    public static func issue(
        for devicePublicKey: Data, sealingKey: Data? = nil, by identity: Identity, at issuedAt: Date,
        approvedBy approver: DeviceKeys? = nil
    ) throws -> DeviceCertificate {
        var certificate = DeviceCertificate(
            participant: identity.id,
            device: DeviceID(publicKey: devicePublicKey),
            devicePublicKey: devicePublicKey,
            issuedAt: issuedAt,
            signature: Data(),
            approvedBy: approver?.id,
            sealingKey: sealingKey
        )
        certificate.signature = try identity.sign(certificate.signingPayload)
        if let approver {
            certificate.approval = try approver.sign(certificate.signingPayload)
        }
        return certificate
    }

    public static func issue(
        for device: DeviceKeys, by identity: Identity, at issuedAt: Date,
        approvedBy approver: DeviceKeys? = nil
    ) throws -> DeviceCertificate {
        try issue(
            for: device.publicKey, sealingKey: device.sealingPublicKey, by: identity, at: issuedAt,
            approvedBy: approver)
    }

    public static func recovered(
        for device: DeviceKeys, by identity: Identity, at issuedAt: Date
    ) throws -> DeviceCertificate {
        try recovered(
            for: device.publicKey, sealingKey: device.sealingPublicKey, by: identity, at: issuedAt)
    }

    public static func recovered(
        for devicePublicKey: Data, sealingKey: Data? = nil, by identity: Identity, at issuedAt: Date
    ) throws -> DeviceCertificate {
        guard let recovery = identity.recovery else { throw CryptoError.notAuthorized }
        var certificate = DeviceCertificate(
            participant: identity.id,
            device: DeviceID(publicKey: devicePublicKey),
            devicePublicKey: devicePublicKey,
            issuedAt: issuedAt,
            signature: Data(),
            recoverySignature: Data(),
            sealingKey: sealingKey
        )
        certificate.signature = try identity.sign(certificate.signingPayload)
        certificate.recoverySignature = try recovery.sign(certificate.signingPayload)
        return certificate
    }

    public static func joined(
        for device: DeviceKeys, by identity: Identity, at issuedAt: Date
    ) throws -> DeviceCertificate {
        guard let recovery = identity.recovery else { throw CryptoError.notAuthorized }
        var certificate = DeviceCertificate(
            participant: identity.id,
            device: device.id,
            devicePublicKey: device.publicKey,
            issuedAt: issuedAt,
            signature: Data(),
            recoverySignature: Data(),
            sealingKey: device.sealingPublicKey,
            joined: true
        )
        certificate.signature = try identity.sign(certificate.signingPayload)
        certificate.recoverySignature = try recovery.sign(certificate.signingPayload)
        return certificate
    }

    public var isRecovery: Bool { recoverySignature != nil && joined != true }

    public var isJoin: Bool { recoverySignature != nil && joined == true }

    var signingPayload: Data {
        var fields = [
            participant.rawValue,
            device.rawValue,
            devicePublicKey,
            CanonicalBytes.timestamp(issuedAt),
        ]
        if let agreementKey { fields += [Data("agreement-key".utf8), agreementKey] }
        if let approvedBy { fields += [Data("approved-by".utf8), approvedBy.rawValue] }
        if recoverySignature != nil {
            fields += [Data((joined == true ? Domain.recoveryJoin : Domain.recoveryReset).utf8)]
        }
        if let sealingKey { fields += [Data("sealing-key".utf8), sealingKey] }
        return CanonicalBytes.payload(domain: Domain.deviceCertificate, fields: fields)
    }

    public func verify(against identityKeys: IdentityPublicKeys) throws {
        guard participant == identityKeys.participantID else {
            throw CryptoError.participantMismatch
        }
        guard device == DeviceID(publicKey: devicePublicKey) else {
            throw CryptoError.deviceMismatch
        }
        guard (approvedBy == nil) == (approval == nil) else {
            throw CryptoError.badSignature
        }
        guard approvedBy == nil || recoverySignature == nil else {
            throw CryptoError.badSignature
        }
        guard joined == nil || (joined == true && recoverySignature != nil) else {
            throw CryptoError.badSignature
        }
        if let sealingKey, (try? XWingMLKEM768X25519.PublicKey(rawRepresentation: sealingKey)) == nil {
            throw CryptoError.malformedKey
        }
        guard try identityKeys.isValidSignature(signature, for: signingPayload) else {
            throw CryptoError.badSignature
        }
        if let recoverySignature {
            guard identityKeys.isValidRecoverySignature(recoverySignature, for: signingPayload) else {
                throw CryptoError.badSignature
            }
        }
    }

    public var digest: Data {
        var fields = [Data("certificate".utf8), signingPayload, signature, approval ?? Data()]
        if let recoverySignature { fields.append(recoverySignature) }
        return Data(
            SHA256.hash(data: CanonicalBytes.payload(domain: Domain.authorityRecord, fields: fields)))
    }

    func isApproved(byKey approverPublicKey: Data) -> Bool {
        guard let approval else { return false }
        return (try? DeviceKeys.isValidSignature(approval, for: signingPayload, publicKey: approverPublicKey))
            == true
    }
}

public struct DeviceRevocation: Hashable, Sendable, Codable {
    public var participant: ParticipantID
    public var device: DeviceID
    public var revokedAt: Date
    public var signature: Data
    public var revokedBy: DeviceID
    public var revokerSignature: Data
    public var cutoff: UInt64
    public var head: EntryHash?
    public var remaining: [DeviceID]

    public init(
        participant: ParticipantID,
        device: DeviceID,
        revokedAt: Date,
        signature: Data,
        revokedBy: DeviceID,
        revokerSignature: Data,
        cutoff: UInt64,
        head: EntryHash?,
        remaining: [DeviceID]
    ) {
        self.participant = participant
        self.device = device
        self.revokedAt = revokedAt
        self.signature = signature
        self.revokedBy = revokedBy
        self.revokerSignature = revokerSignature
        self.cutoff = cutoff
        self.head = head
        self.remaining = remaining
    }

    public static func issue(
        for device: DeviceID, by identity: Identity, at revokedAt: Date,
        from revoker: DeviceKeys, cutoff: UInt64, head: EntryHash?, remaining: Set<DeviceID>
    ) throws -> DeviceRevocation {
        var revocation = DeviceRevocation(
            participant: identity.id,
            device: device,
            revokedAt: revokedAt,
            signature: Data(),
            revokedBy: revoker.id,
            revokerSignature: Data(),
            cutoff: cutoff,
            head: head,
            remaining: remaining.sorted { $0.rawValue.lexicographicallyPrecedes($1.rawValue) }
        )
        revocation.signature = try identity.sign(revocation.signingPayload)
        revocation.revokerSignature = try revoker.sign(revocation.signingPayload)
        return revocation
    }

    var signingPayload: Data {
        var fields = [
            participant.rawValue,
            device.rawValue,
            CanonicalBytes.timestamp(revokedAt),
            Data("revoked-by".utf8), revokedBy.rawValue,
            Data("cutoff".utf8), CanonicalBytes.sequence(cutoff),
        ]
        if let head { fields += [Data("head".utf8), head.rawValue] }
        fields += [Data("remaining".utf8), CanonicalBytes.sequence(UInt64(remaining.count))]
        fields += remaining.map(\.rawValue)
        return CanonicalBytes.payload(domain: Domain.deviceRevocation, fields: fields)
    }

    public func verify(against identityKeys: IdentityPublicKeys) throws {
        guard participant == identityKeys.participantID else {
            throw CryptoError.participantMismatch
        }
        guard remaining.count <= DeviceRegistry.mostDevices, (cutoff == 0) == (head == nil) else {
            throw CryptoError.notAuthorized
        }
        guard try identityKeys.isValidSignature(signature, for: signingPayload) else {
            throw CryptoError.badSignature
        }
    }

    public var digest: Data {
        Data(
            SHA256.hash(
                data: CanonicalBytes.payload(
                    domain: Domain.authorityRecord,
                    fields: [Data("revocation".utf8), signingPayload, signature, revokerSignature])))
    }

    func isSigned(byKey revokerPublicKey: Data) -> Bool {
        (try? DeviceKeys.isValidSignature(
            revokerSignature, for: signingPayload, publicKey: revokerPublicKey)) == true
    }
}

extension Array where Element == DeviceCertificate {
    public var approversFirst: [DeviceCertificate] {
        let approverOf = Dictionary(map { ($0.device, $0.approvedBy) }, uniquingKeysWith: { first, _ in first })
        var depth: [DeviceID: Int] = [:]
        func depthOf(_ device: DeviceID) -> Int {
            if let known = depth[device] { return known }
            var chain: [DeviceID] = []
            var seen: Set<DeviceID> = []
            var current = device
            while depth[current] == nil, seen.insert(current).inserted,
                let approver = approverOf[current] ?? nil, approverOf[approver] != nil
            {
                chain.append(current)
                current = approver
            }
            var reached = depth[current] ?? 0
            depth[current] = reached
            for link in chain.reversed() {
                reached += 1
                depth[link] = reached
            }
            return depth[device] ?? 0
        }
        return enumerated()
            .map { (index: $0.offset, depth: depthOf($0.element.device), certificate: $0.element) }
            .sorted { $0.depth != $1.depth ? $0.depth < $1.depth : $0.index < $1.index }
            .map(\.certificate)
    }
}
