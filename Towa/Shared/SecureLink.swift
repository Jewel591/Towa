import CryptoKit
import Foundation
import Network

extension NWError {
    /// 系统错误描述可能包含主机名和地址。诊断只保留错误域和编号。
    nonisolated var networkDiagnostic: String {
        switch self {
        case .dns(let value): return "dns=\(value)"
        case .posix(let value): return "posix=\(value.rawValue)"
        case .tls(let value): return "tls=\(value)"
        case .wifiAware(let value): return "wifiAware=\(value)"
        @unknown default: return "unknown"
        }
    }
}

nonisolated struct AuthPacket: Codable {
    var t: String
    var n: UInt8?
    var y: Data?
    var tag: Data?

    func checked() throws -> Self {
        guard t != "pairingCancelled" else { throw LinkError.endedAtMac }
        guard t != "pairingExpired" else { throw LinkError.pairingExpired }
        guard t != "busy" else { throw LinkError.hostBusy }
        guard t != "storageFailed" else { throw LinkError.hostPairingStorage }
        return self
    }
}

nonisolated enum LinkError: Error {
    case updateMac, updateViewer
    case pairingRead, pairingWrite, hostPairingStorage, hostBusy, pairingExpired
    case closed, malformed, wrongCode, rejected, missingVideo, captureDenied, endedAtMac, sharingStopped, accessRevoked
    /// 对端身份与配对时保存的不一致：Mac 重装或重置了 Towa，或同名的另一台 Mac。重试无法恢复，只能重新配对。
    case identityChanged
}

nonisolated struct WireCipher {
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(_ bytes: Data) { key = SymmetricKey(data: bytes) }

    private mutating func next() throws -> AES.GCM.Nonce {
        guard counter < .max else { throw LinkError.closed }
        defer { counter += 1 }
        return try AES.GCM.Nonce(data: Data(repeating: 0, count: 4) + withUnsafeBytes(of: counter.bigEndian) { Data($0) })
    }

    mutating func seal(_ data: Data, ad: Data = Data()) throws -> Data {
        let nonce = try next()
        let box = try AES.GCM.seal(data, using: key, nonce: nonce, authenticating: ad)
        return box.ciphertext + box.tag
    }

    mutating func open(_ data: Data, ad: Data = Data()) throws -> Data {
        guard data.count >= 16 else { throw LinkError.malformed }
        let box = try AES.GCM.SealedBox(nonce: next(), ciphertext: data.dropLast(16), tag: data.suffix(16))
        return try AES.GCM.open(box, using: key, authenticating: ad)
    }
}

/// Application protocol versions are carried inside the authenticated Noise payloads.
/// An empty responder payload or a viewer without this field means the original Towa v1.
nonisolated struct DesktopVersions: Codable {
    let minimum: Int
    let maximum: Int
    static let original = Self(minimum: 1, maximum: 1)
    static let supported = Self(minimum: 1, maximum: 1)

    static func negotiate(mac: Self, viewer: Self) throws -> Int {
        guard mac.minimum > 0, viewer.minimum > 0, mac.minimum <= mac.maximum,
              viewer.minimum <= viewer.maximum else { throw LinkError.malformed }
        if mac.maximum < viewer.minimum { throw LinkError.updateMac }
        if viewer.maximum < mac.minimum { throw LinkError.updateViewer }
        return min(mac.maximum, viewer.maximum)
    }
}

/// 仅供两端对照已配对的手机或平板。授权与撤销始终使用完整公钥。
nonisolated enum ViewerIdentifier {
    static func shortID(publicKey: Data) -> String {
        SHA256.hash(data: publicKey).prefix(4).map { String(format: "%02X", $0) }.joined()
    }
}

nonisolated struct NoiseXX {
    private struct Viewer: Codable {
        let knows: Bool
        let versions: DesktopVersions?
    }
    private let versions: DesktopVersions
    private(set) var negotiated = DesktopVersions.original.maximum
    typealias Key = Curve25519.KeyAgreement.PrivateKey
    private let ephemeral = Key()
    private var chain: Data
    private(set) var hash: Data
    /// A short, per-handshake trace identifier. Never export the key or full transcript hash.
    var diagnosticID: String { hash.prefix(6).map { String(format: "%02x", $0) }.joined() }
    private var cipher: WireCipher?
    private(set) var peer = Data()

    init(versions: DesktopVersions = .supported) {
        self.versions = versions
        var name = Data("Noise_XX_25519_AESGCM_SHA256".utf8)
        name.append(Data(repeating: 0, count: 32 - name.count))
        chain = name
        hash = Data(SHA256.hash(data: name + Data("Towa/1".utf8)))
    }

    private mutating func mix(_ bytes: Data) { hash = Data(SHA256.hash(data: hash + bytes)) }

    private func derive(_ secret: Data) -> (Data, Data) {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: chain, outputByteCount: 64)
        return key.withUnsafeBytes { (Data($0.prefix(32)), Data($0.suffix(32))) }
    }

    private mutating func exchange(_ key: Key, _ remote: Data) throws {
        let secret = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: remote))
        let (ck, k) = derive(secret.withUnsafeBytes { Data($0) })
        chain = ck
        cipher = WireCipher(k)
    }

    mutating func first() -> Data {
        let bytes = ephemeral.publicKey.rawRepresentation
        mix(bytes)
        mix(Data())
        return Data([0x54, 1]) + bytes
    }

    mutating func finish(_ reply: Data, identity: Key, knownHost: Data?) throws -> (Data, WireCipher, WireCipher) {
        try finish(reply) { peer in
            if let knownHost, peer != knownHost { throw LinkError.identityChanged }
            return (identity, knownHost != nil)
        }
    }

    mutating func finish(_ reply: Data, select: (Data) throws -> (Key, Bool)) throws -> (Data, WireCipher, WireCipher) {
        guard reply.starts(with: [0x54, 1]), reply.count >= 98 else { throw LinkError.malformed }
        let re = Data(reply.dropFirst(2).prefix(32))
        mix(re)
        try exchange(ephemeral, re)
        let encrypted = Data(reply.dropFirst(34).prefix(48))
        guard var c = cipher else { throw LinkError.malformed }
        peer = try c.open(encrypted, ad: hash)
        mix(encrypted)
        let (identity, knows) = try select(peer)
        try exchange(ephemeral, peer)
        let body = Data(reply.dropFirst(82))
        guard var es = cipher else { throw LinkError.malformed }
        let payloadBytes = try es.open(body, ad: hash)
        let mac = payloadBytes.isEmpty ? DesktopVersions.original : try JSONDecoder().decode(DesktopVersions.self, from: payloadBytes)
        negotiated = try DesktopVersions.negotiate(mac: mac, viewer: versions)
        mix(body)
        let pub = try es.seal(identity.publicKey.rawRepresentation, ad: hash)
        mix(pub)
        try exchange(identity, re)
        guard var se = cipher else { throw LinkError.malformed }
        let hello = try JSONEncoder().encode(Viewer(knows: knows, versions: versions))
        let payload = try se.seal(hello, ad: hash)
        mix(payload)
        let (tx, rx) = derive(Data())
        return (Data([0x54, 1]) + pub + payload, WireCipher(tx), WireCipher(rx))
    }
    #if os(macOS)
    mutating func answer(_ first: Data, identity: Key) throws -> Data {
        guard first.count == 34, first.starts(with: [0x54, 1]) else { throw LinkError.malformed }
        let remote = Data(first.dropFirst(2))
        mix(remote)
        mix(Data())
        let local = ephemeral.publicKey.rawRepresentation
        mix(local)
        try exchange(ephemeral, remote)
        guard var ee = cipher else { throw LinkError.malformed }
        let encrypted = try ee.seal(identity.publicKey.rawRepresentation, ad: hash)
        mix(encrypted)
        try exchange(identity, remote)
        guard var es = cipher else { throw LinkError.malformed }
        let body = try es.seal(JSONEncoder().encode(versions), ad: hash)
        mix(body)
        cipher = es
        return Data([0x54, 1]) + local + encrypted + body
    }

    mutating func accept(_ third: Data) throws -> (WireCipher, WireCipher, Bool) {
        guard third.starts(with: [0x54, 1]), (66...4096).contains(third.count),
              var es = cipher else { throw LinkError.malformed }
        let encrypted = Data(third.dropFirst(2).prefix(48))
        peer = try es.open(encrypted, ad: hash)
        mix(encrypted)
        try exchange(ephemeral, peer)
        guard var se = cipher else { throw LinkError.malformed }
        let body = Data(third.dropFirst(50))
        let info = try JSONDecoder().decode(Viewer.self, from: se.open(body, ad: hash))
        negotiated = try DesktopVersions.negotiate(mac: versions, viewer: info.versions ?? .original)
        mix(body)
        let (rx, tx) = derive(Data())
        return (WireCipher(tx), WireCipher(rx), info.knows)
    }
    #endif
}

// 串行加密和提交不能分离。只有 DesktopSession 持有正在使用的发送计数器。
// 系统完成回调用来报告本批写入结果，下一批不必等它返回。
nonisolated struct StreamSender: Sendable {
    typealias Completion = @Sendable (NWError?) -> Void
    typealias Submit = @Sendable (Data, @escaping Completion) -> Void
    private var cipher: WireCipher
    private let submit: Submit
    private(set) var submitted = 0
    private(set) var pings = 0

    init(cipher: WireCipher, submit: @escaping Submit) {
        self.cipher = cipher
        self.submit = submit
    }

    mutating func sendMic(_ packet: MicPacket, completion: @escaping Completion) throws {
        let record = try cipher.seal(packet.bytes)
        submitted += 1
        submit(DesktopSocket.framed([record]), completion)
    }

    mutating func send(_ events: [DesktopInput], completion: @escaping Completion) throws {
        guard !events.isEmpty else { return }
        let records = try events.map { try cipher.seal($0.packet()) }
        submitted += 1
        if events.contains(where: { $0.t == "ping" }) { pings += 1 }
        submit(DesktopSocket.framed(records), completion)
    }
}

nonisolated final class DesktopSocket: Sendable {
    let connection: NWConnection
    #if DEBUG && os(iOS)
    let dial = DialTrace()
    #endif
    #if os(macOS)
    init(incoming: NWConnection) {
        connection = incoming
        connection.start(queue: DispatchQueue.global(qos: .userInitiated))
    }
    #endif

    init(_ endpoint: NWEndpoint, interface: NWInterface? = nil) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.serviceClass = .interactiveVideo
        parameters.requiredInterface = interface
        connection = NWConnection(to: endpoint, using: parameters)
        #if DEBUG && os(iOS)
        dial.observe(connection)
        #endif
        connection.start(queue: DispatchQueue(label: "Towa.Host", qos: .userInitiated))
    }
    func close() { connection.cancel() }
    deinit { close() }

    func send(_ body: Data) async throws {
        // 握手和流初始化有严格的阶段依赖，仍等待写入结果。
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            submit(Self.framed([body])) { error in
                if let error { reply.resume(throwing: error) } else { reply.resume() }
            }
        }
    }

    static func framed(_ records: [Data]) -> Data {
        var packet = Data()
        for body in records {
            withUnsafeBytes(of: UInt32(body.count).bigEndian) { packet.append(contentsOf: $0) }
            packet.append(body)
        }
        return packet
    }

    func submit(_ packet: Data, completion: @escaping @Sendable (NWError?) -> Void) {
        connection.send(content: packet, completion: .contentProcessed(completion))
    }

    private func exact(_ count: Int) async throws -> Data {
        var bytes = Data()
        while bytes.count < count {
            let remaining = count - bytes.count
            let chunk: Data = try await withCheckedThrowingContinuation { reply in
                connection.receive(minimumIncompleteLength: remaining, maximumLength: remaining) { data, _, _, error in
                    if let error { reply.resume(throwing: error) }
                    else if let data, !data.isEmpty { reply.resume(returning: data) }
                    else { reply.resume(throwing: LinkError.closed) }
                }
            }
            bytes.append(chunk)
        }
        return bytes
    }

    func receive(limit: Int = 16_777_216) async throws -> Data {
        let size = try await exact(4).reduce(0) { ($0 << 8) | Int($1) }
        guard (1...limit).contains(size) else { throw LinkError.malformed }
        return try await exact(size)
    }
}
