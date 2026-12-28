import CryptoKit
import Foundation
import Security
import Network
import CoreGraphics

nonisolated struct HostBinding {
    let account: String
    let credentials: Data
    let legacyAccount: String?
    var viewerKey: NoiseXX.Key {
        get throws { try NoiseXX.Key(rawRepresentation: credentials.prefix(32)) }
    }

    var viewerID: String {
        get throws { try ViewerIdentifier.shortID(publicKey: viewerKey.publicKey.rawRepresentation) }
    }

    var peer: Data { Data(credentials.suffix(32)) }
    var draftID: String { "\0towa.peer." + peer.base64EncodedString() }
    var fingerprint: Data { Data(SHA256.hash(data: peer)) }
    var archivedName: String { account + " · " + fingerprint.prefix(5).map { String(format: "%02x", $0) }.joined() }

    static func resolve(peer: Data, exact: Self?, repairing: Bool = false,
                        lookup: (Data) throws -> Self?) throws -> Self? {
        if let exact {
            if exact.peer == peer { return exact }
            guard repairing else { throw LinkError.identityChanged }
        }
        return try lookup(peer)
    }
}

nonisolated struct HostIdentity {
    let account: String
    var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "org.towa.community.Host.v1", kSecAttrAccount as String: account]
    }

    /// 仅在打开某台 Mac 的详情时读取它的配对。密钥不进入界面模型。
    @concurrent static func viewerID(for host: String) async throws -> String? {
        try Self(account: host).binding()?.viewerID
    }

    func load() throws -> Data? { try binding()?.credentials }

    func binding() throws -> HostBinding? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecReturnAttributes as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let row = item as? [String: Any],
              let data = row[kSecValueData as String] as? Data, data.count == 64 else { throw LinkError.pairingRead }
        // 旧版凭据没有标记，唯一可信的旧草稿索引是该凭据当时的账户名。
        let legacy: String?
        if let metadata = row[kSecAttrGeneric as String] as? Data {
            legacy = metadata.count > 1 ? String(data: metadata.dropFirst(), encoding: .utf8) : nil
        } else { legacy = account }
        return HostBinding(account: account, credentials: data, legacyAccount: legacy)
    }

    /// 先查属性，再逐项读取凭据。密码项不支持同时请求全部匹配项和密码数据。
    static func previousBinding(peer: Data) throws -> HostBinding? {
        for item in try accounts() {
            if let binding = try Self(account: item.host).binding(), binding.peer == peer { return binding }
        }
        return nil
    }

    func save(_ bytes: Data) throws {
        var q = query
        q[kSecValueData as String] = bytes
        q[kSecAttrComment as String] = Data(bytes.suffix(32)).base64EncodedString()
        q[kSecAttrGeneric as String] = Data([1])
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw LinkError.pairingWrite }
    }

    static func rename(_ binding: HostBinding, to name: String) throws {
        let old = Self(account: binding.account)
        guard try old.load() == binding.credentials else { throw LinkError.identityChanged }
        let changes: [String: Any] = [
            kSecAttrAccount as String: name,
            kSecAttrComment as String: binding.peer.base64EncodedString(),
            kSecAttrGeneric as String: Data([1]) + Data((binding.legacyAccount ?? "").utf8)
        ]
        guard SecItemUpdate(old.query as CFDictionary, changes as CFDictionary) == errSecSuccess else { throw LinkError.pairingWrite }
    }

    /// 删除这台 Mac 的配对身份。只在用户主动忘记这台 Mac 时调用，之后再连接会重新走配对码流程。
    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw LinkError.rejected }
    }
}

nonisolated extension HostMessage {
    /// 结束本次连接的消息。旧版主机的未知结束原因按用户在 Mac 上结束处理。
    var terminalError: LinkError? {
        switch self {
        case .endedAtMac(let reason):
            switch reason {
            case "sharingStopped": .sharingStopped
            case "accessRevoked": .accessRevoked
            default: .endedAtMac
            }
        case .captureDenied: .captureDenied
        case .bye: .rejected
        default: nil
        }
    }
}

/// 一条配对记录。配对身份只存在钥匙串里，配对时间取钥匙串条目的创建时间。
nonisolated struct MacPairing: Identifiable, Equatable, Sendable {
    let host: String
    let pairedAt: Date?
    var historyID: String? = nil
    var id: String { host }
}

extension HostIdentity {
    static func recordPairings() throws -> [MacPairing] {
        try accounts().map { original in
            var pairing = original
            // 早期独立版本没有写入公开身份属性。仅为这种条目读取已有凭据。
            if pairing.historyID == nil {
                pairing.historyID = try Self(account: pairing.host).binding()?.peer.base64EncodedString()
            }
            return pairing
        }
    }
    /// 钥匙串里全部已配对的 Mac。
    nonisolated static func accounts() throws -> [MacPairing] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "org.towa.community.Host.v1",
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var items: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = items as? [[String: Any]] else { throw LinkError.pairingRead }
        return try rows.map { row in
            guard let host = row[kSecAttrAccount as String] as? String else { throw LinkError.pairingRead }
            return MacPairing(host: host, pairedAt: row[kSecAttrCreationDate as String] as? Date,
                              historyID: row[kSecAttrComment as String] as? String)
        }
    }
}

nonisolated struct DirectTarget: Identifiable, Equatable, Sendable {
    let address: DirectAddress
    let account: String
    enum Trust: Sendable, Equatable {
        case new
        case paired
        case pinned(Data)
    }
    let trust: Trust
    var id: String { address.label }

    func check(_ credentials: Data?) throws {
        switch trust {
        case .new:
            guard credentials == nil else { throw LinkError.identityChanged }
        case .paired:
            guard credentials?.count == 64 else { throw LinkError.identityChanged }
        case .pinned(let fingerprint):
            guard let credentials, credentials.count == 64,
                  Data(SHA256.hash(data: credentials.suffix(32))) == fingerprint else { throw LinkError.identityChanged }
        }
    }

    func verified(with key: Data) -> Self? {
        guard key.count == 32 else { return nil }
        let digest = Data(SHA256.hash(data: key))
        if case .pinned(let expected) = trust, digest != expected { return nil }
        return Self(address: address, account: account, trust: .pinned(digest))
    }
}
