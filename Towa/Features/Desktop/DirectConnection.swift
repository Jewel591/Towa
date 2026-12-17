import SwiftUI
import CryptoKit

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

struct DirectConnectionForm: View {
    let pairings: [MacPairing]
    let saved: [DirectTarget]
    let connect: (DirectAddress, String?) -> Void
    @State private var address = ""
    @State private var account: String?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Host Name or IP Address", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().focused($focused)
                        .submitLabel(.go).onSubmit(submit)
                    if !pairings.isEmpty {
                        Picker("Mac", selection: $account) {
                            Text("Pair a New Mac").tag(String?.none)
                            ForEach(pairings) { item in Text(verbatim: item.host).tag(Optional(item.host)) }
                        }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("On your Mac, open Towa and find Connection Addresses. For a paired Mac, select its name to verify its identity.")
                        Text("Away from home, enter the Mac’s Tailscale address while Tailscale is on for both devices.")
                    }
                }
            }
            .navigationTitle("Connect by Address")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect", action: submit).disabled(DirectAddress(address) == nil)
                }
            }
            .onAppear { focused = true }
            .onChange(of: address) { _, value in
                if let parsed = DirectAddress(value), let target = saved.first(where: { $0.address == parsed }) {
                    account = target.account
                }
            }
        }
    }

    private func submit() {
        guard let parsed = DirectAddress(address) else { return }
        connect(parsed, account)
        dismiss()
    }
}
