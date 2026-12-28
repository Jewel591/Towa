import Foundation
import Observation

/// 成功连接过的地址。每条都绑定对方的身份，配对被移除后不再列出。
@MainActor @Observable final class DirectBook {
    private struct Entry: Codable {
        let address: String
        let account: String
        let fingerprint: Data
    }
    private var entries: [Entry]
    private let write: (Data) -> Void

    init(read: () -> Data? = { nil }, write: @escaping (Data) -> Void = { _ in }) {
        entries = read().flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        self.write = write
    }

    func targets(paired: [MacPairing]) -> [DirectTarget] {
        let names = Set(paired.map(\.host))
        return entries.compactMap { entry in
            guard names.contains(entry.account), let address = DirectAddress(entry.address) else { return nil }
            return DirectTarget(address: address, account: entry.account, trust: .pinned(entry.fingerprint))
        }
    }

    func rename(_ names: [Data: String]) {
        guard !names.isEmpty else { return }
        entries = entries.map { entry in
            guard let name = names[entry.fingerprint] else { return entry }
            return Entry(address: entry.address, account: name, fingerprint: entry.fingerprint)
        }
        save()
    }

    func remember(_ target: DirectTarget) {
        guard case .pinned(let digest) = target.trust else { return }
        entries.removeAll { $0.address == target.id }
        entries.insert(Entry(address: target.id, account: target.account, fingerprint: digest), at: 0)
        save()
    }

    func forget(address: String) {
        entries.removeAll { $0.address == address }
        save()
    }

    func forget(account: String) {
        entries.removeAll { $0.account == account }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) { write(data) }
    }
}

nonisolated extension DirectTarget {
    /// 用户输入地址后要连接的目标。选了已配对的 Mac 就核对它的身份，否则按新设备配对，不沿用已有账户。
    static func resolve(_ address: DirectAddress, account: String?, saved: [DirectTarget], pairings: [MacPairing],
                        unique: () -> String) -> Self {
        if let account {
            return saved.first { $0.address == address && $0.account == account }
                ?? Self(address: address, account: account, trust: .paired)
        }
        let used = pairings.contains { $0.host == address.label }
        return Self(address: address, account: used ? address.label + " · " + unique() : address.label, trust: .new)
    }

    /// 输入的地址以前用过时，预先选中当时的 Mac。
    static func account(for address: DirectAddress, saved: [DirectTarget], pairings: [MacPairing]) -> String? {
        saved.first { $0.address == address }?.account ?? pairings.first { $0.host == address.label }?.host
    }
}
