import Foundation
import CryptoKit

// Arithmetic modulo 2^255 - 19 for the CPace255 Elligator map.
// Fifteen radix-2^17 limbs keep the folded products within UInt64.
nonisolated private struct Field: Equatable {
    static let mask: UInt64 = 131071
    static let modulus = [mask - 18] + Array(repeating: mask, count: 14)
    var limbs: [UInt64]

    init(_ small: UInt64) {
        self.init([small] + Array(repeating: 0, count: 14))
    }

    init(_ raw: [UInt64]) {
        var a = raw
        for _ in 0..<3 {
            for i in 0..<15 {
                let carry = a[i] >> 17
                a[i] &= Self.mask
                if i == 14 { a[0] += carry * 19 } else { a[i + 1] += carry }
            }
        }
        if a[0] >= Self.modulus[0], a.dropFirst().allSatisfy({ $0 == Self.mask }) {
            a[0] -= Self.modulus[0]
            for i in 1..<15 { a[i] = 0 }
        }
        limbs = a
    }

    init(bytes: Data) {
        var words = [UInt64](repeating: 0, count: 15)
        for i in 0..<255 {
            words[i/17] |= UInt64((bytes[i/8] >> (i%8)) & 1) << (i%17)
        }
        self.init(words)
    }

    var encoded: Data {
        var out = Data(repeating: 0, count: 32)
        for i in 0..<255 { out[i/8] |= UInt8((limbs[i/17] >> (i%17)) & 1) << (i%8) }
        return out
    }

    static func + (a: Self, b: Self) -> Self { Self(zip(a.limbs, b.limbs).map(+)) }
    static prefix func - (a: Self) -> Self { Self(zip(modulus, a.limbs).map { 2 * $0 - $1 }) }
    static func * (a: Self, b: Self) -> Self {
        var result = [UInt64](repeating: 0, count: 15)
        for i in 0..<15 {
            for j in 0..<15 {
                result[(i+j)%15] += a.limbs[i] * b.limbs[j] * (i+j >= 15 ? 19 : 1)
            }
        }
        return Self(result)
    }

    // Exponent is 2^bits - k.
    func power(bits: Int, subtract k: Int) -> Self {
        var y = Self(1)
        for i in (0..<bits).reversed() {
            y = y * y
            if i >= 8 || ((k-1) >> i) & 1 == 0 { y = y * self }
        }
        return y
    }

    var mapped: Data {
        let a = Self(486662)
        let x = -a * (Self(1) + Self(2) * self * self).power(bits: 255, subtract: 21)
        let y2 = x * (x * x + a * x + Self(1))
        return (y2.power(bits: 254, subtract: 10) == Self(1) ? x : -a + -x).encoded
    }
}

nonisolated struct Pairing {
    private let key = NoiseXX.Key()
    let share: Data
    let sid: Data

    // Every field in this profile is shorter than 128 bytes.
    private static func pack(_ items: Data...) -> Data {
        items.reduce(into: Data()) { $0.append(UInt8($1.count)); $0.append($1) }
    }

    static func generator(code: String, sid: Data) -> Data {
        let head = pack(Data("CPace255".utf8), Data(code.utf8))
        let block = head + Data(repeating: 0, count: 127 - head.count)
        let digest = SHA512.hash(data: block + pack(Data("Towa/1".utf8), sid))
        return Field(bytes: Data(digest.prefix(32))).mapped
    }

    init(code: String, hash: Data, attempt: UInt8) throws {
        guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else { throw LinkError.wrongCode }
        sid = hash + Data([attempt])
        let point = Self.generator(code: code, sid: sid)
        share = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: point)).withUnsafeBytes { Data($0) }
    }

    private func proofKey(remote: Data, viewer: Data, hostShare: Data) throws -> SymmetricKey {
        guard remote.count == 32 else { throw LinkError.malformed }
        let secret = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: remote)).withUnsafeBytes { Data($0) }
        let transcript = Self.pack(Data("CPace255_ISK".utf8), sid, secret, viewer, Data("viewer".utf8), hostShare, Data("host".utf8))
        return SymmetricKey(data: SHA512.hash(data: transcript))
    }

    #if os(macOS)
    func challenge(viewer: Data) throws -> (Data, SymmetricKey) {
        let key = try proofKey(remote: viewer, viewer: viewer, hostShare: share)
        return (Data(HMAC<SHA256>.authenticationCode(for: Data("Towa/1 pairing host".utf8), using: key)), key)
    }

    static func confirm(_ tag: Data, key: SymmetricKey) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Data("Towa/1 pairing viewer".utf8), using: key)
    }
    #endif

    func verify(host: Data, tag: Data) throws -> Data {
        let proofKey = try proofKey(remote: host, viewer: share, hostShare: host)
        guard HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Data("Towa/1 pairing host".utf8), using: proofKey) else { throw LinkError.wrongCode }
        return Data(HMAC<SHA256>.authenticationCode(for: Data("Towa/1 pairing viewer".utf8), using: proofKey))
    }
}

/// 进入输码页就等服务器消息。输入第六位只发送份额，不另开读取任务。
actor ViewerPairing {
    private let hash: Data
    private let attempt: UInt8
    private var exchange: Pairing?

    init(hash: Data, attempt: UInt8) {
        self.hash = hash
        self.attempt = attempt
    }

    func share(code: String) throws -> AuthPacket {
        guard exchange == nil else { throw LinkError.rejected }
        let value = try Pairing(code: code, hash: hash, attempt: attempt)
        exchange = value
        return AuthPacket(t: "pair1", y: value.share)
    }

    func proof(receive: @Sendable () async throws -> AuthPacket) async throws -> AuthPacket {
        let challenge = try await receive().checked()
        guard let exchange, challenge.t == "pair2", let y = challenge.y, let tag = challenge.tag else {
            throw LinkError.rejected
        }
        #if DEBUG && os(iOS)
        LinkTrace.shared.record("pairing challengeReceived")
        #endif
        return try AuthPacket(t: "pair3", tag: exchange.verify(host: y, tag: tag))
    }
}
