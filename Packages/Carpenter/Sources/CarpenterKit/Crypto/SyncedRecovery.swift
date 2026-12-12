import CryptoKit
import Foundation

public struct SyncedRecovery: Hashable, Sendable, Codable {
    public static let version = 1

    public static let rounds = 600_000

    public static let codeCount = 8

    static let codeBytes = 15

    static let saltBytes = 32

    static let sealOverhead = 28

    static let roundsAccepted = 100_000...5_000_000

    public enum Failure: Error, Equatable, Sendable {
        case fromANewerVersion(Int)
        case damaged
        case locked
        case wrongPassphrase
        case wrongCode
        case notAcceptable
    }

    public enum Unlock: Hashable, Sendable {
        case passphrase(String)
        case backupCode(String)
    }

    struct Lock: Hashable, Sendable, Codable {
        var salt: Data
        var rounds: Int
        var sealed: Data
    }

    public let version: Int
    public let recoveryKey: Data
    var plain: Data?
    var passphrase: Lock?
    var codes: [Lock]

    private init(version: Int, recoveryKey: Data, plain: Data?, passphrase: Lock?, codes: [Lock]) {
        self.version = version
        self.recoveryKey = recoveryKey
        self.plain = plain
        self.passphrase = passphrase
        self.codes = codes
    }

    public var isLocked: Bool { passphrase != nil }

    public var backupCodesLeft: Int { codes.count }

    public static func isAcceptable(_ passphrase: String) -> Bool {
        normalized(passphrase).count >= 8
    }

    public static func open(_ secret: RecoverySecret) -> SyncedRecovery {
        SyncedRecovery(
            version: version, recoveryKey: secret.publicKey, plain: secret.material, passphrase: nil, codes: [])
    }

    public static func locked(
        _ secret: RecoverySecret, with passphrase: String, rounds: Int = SyncedRecovery.rounds
    ) throws -> (kept: SyncedRecovery, backupCodes: [String]) {
        guard isAcceptable(passphrase), roundsAccepted.contains(rounds) else { throw Failure.notAcceptable }
        let recoveryKey = secret.publicKey
        let salt = randomBytes(saltBytes)
        let lock = Lock(
            salt: salt, rounds: rounds,
            sealed: try seal(
                secret, under: passphraseKey(passphrase, salt: salt, rounds: rounds), as: "passphrase",
                for: recoveryKey))
        var written: [String] = []
        var codes: [Lock] = []
        for _ in 0..<codeCount {
            let code = randomBytes(codeBytes)
            let codeSalt = randomBytes(saltBytes)
            written.append(Self.written(code))
            codes.append(
                Lock(
                    salt: codeSalt, rounds: 0,
                    sealed: try seal(secret, under: codeKey(code, salt: codeSalt), as: "code", for: recoveryKey)))
        }
        return (
            SyncedRecovery(version: version, recoveryKey: recoveryKey, plain: nil, passphrase: lock, codes: codes),
            written
        )
    }

    public init(reading data: Data) throws {
        struct Stamp: Decodable { let version: Int }
        guard let stamp = try? JSONDecoder().decode(Stamp.self, from: data) else { throw Failure.damaged }
        guard stamp.version <= Self.version else { throw Failure.fromANewerVersion(stamp.version) }
        guard let read = try? JSONDecoder().decode(SyncedRecovery.self, from: data),
            (read.plain == nil) != (read.passphrase == nil),
            read.passphrase.map({ Self.roundsAccepted.contains($0.rounds) }) ?? true,
            read.codes.count <= Self.codeCount,
            ([read.passphrase].compactMap { $0 } + read.codes).allSatisfy(Self.isWellFormed),
            (try? Curve25519.Signing.PublicKey(rawRepresentation: read.recoveryKey)) != nil
        else { throw Failure.damaged }
        if let plain = read.plain {
            guard let secret = try? RecoverySecret(material: plain), secret.publicKey == read.recoveryKey else {
                throw Failure.damaged
            }
        }
        self = read
    }

    private static func isWellFormed(_ lock: Lock) -> Bool {
        lock.salt.count == saltBytes && lock.sealed.count == RecoverySecret.byteCount + sealOverhead
    }

    public func written() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    public func secret() throws -> RecoverySecret {
        guard let plain else { throw Failure.locked }
        return try RecoverySecret(material: plain)
    }

    public func secret(with unlock: Unlock) throws -> RecoverySecret {
        switch unlock {
        case .passphrase(let passphrase):
            guard let lock = self.passphrase, !Self.normalized(passphrase).isEmpty else { throw Failure.wrongPassphrase }
            let key = Self.passphraseKey(passphrase, salt: lock.salt, rounds: lock.rounds)
            guard let secret = Self.opened(lock, under: key, as: "passphrase", for: recoveryKey) else {
                throw Failure.wrongPassphrase
            }
            return secret
        case .backupCode(let code):
            guard let found = lock(openedBy: code) else { throw Failure.wrongCode }
            return found.secret
        }
    }

    public func spending(_ code: String) -> SyncedRecovery {
        guard let found = lock(openedBy: code) else { return self }
        var spent = self
        spent.codes.removeAll { $0 == found.lock }
        return spent
    }

    private func lock(openedBy code: String) -> (lock: Lock, secret: RecoverySecret)? {
        guard let bytes = Base32.decode(code), bytes.count == Self.codeBytes else { return nil }
        for lock in codes {
            let key = Self.codeKey(bytes, salt: lock.salt)
            if let secret = Self.opened(lock, under: key, as: "code", for: recoveryKey) { return (lock, secret) }
        }
        return nil
    }

    private static func normalized(_ passphrase: String) -> String {
        passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func passphraseKey(_ passphrase: String, salt: Data, rounds: Int) -> SymmetricKey {
        SymmetricKey(data: AppLock.derive(normalized(passphrase), salt: salt, rounds: rounds))
    }

    private static func codeKey(_ code: Data, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: code), salt: salt,
            info: Data(Domain.syncedRecoveryCode.utf8), outputByteCount: 32)
    }

    private static func bound(_ kind: String, to recoveryKey: Data) -> Data {
        CanonicalBytes.payload(domain: Domain.syncedRecovery, fields: [Data(kind.utf8), recoveryKey])
    }

    private static func seal(
        _ secret: RecoverySecret, under key: SymmetricKey, as kind: String, for recoveryKey: Data
    ) throws -> Data {
        try ChaChaPoly.seal(secret.material, using: key, authenticating: bound(kind, to: recoveryKey)).combined
    }

    private static func opened(
        _ lock: Lock, under key: SymmetricKey, as kind: String, for recoveryKey: Data
    ) -> RecoverySecret? {
        guard let box = try? ChaChaPoly.SealedBox(combined: lock.sealed),
            let material = try? ChaChaPoly.open(box, using: key, authenticating: bound(kind, to: recoveryKey)),
            let secret = try? RecoverySecret(material: material), secret.publicKey == recoveryKey
        else { return nil }
        return secret
    }

    private static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    static func written(_ code: Data) -> String {
        let encoded = Base32.encode(code)
        return stride(from: 0, to: encoded.count, by: 4).map { start in
            let begin = encoded.index(encoded.startIndex, offsetBy: start)
            let end = encoded.index(begin, offsetBy: min(4, encoded.count - start))
            return String(encoded[begin..<end])
        }.joined(separator: "-")
    }
}
