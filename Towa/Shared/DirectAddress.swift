import Foundation
import Network

nonisolated struct DirectAddress: Hashable, Sendable {
    static let defaultPort: UInt16 = 51482
    let host: String
    let port: UInt16

    var endpoint: NWEndpoint {
        .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
    }

    var label: String {
        let name = host.contains(":") ? "[\(host)]" : host
        return "\(name):\(port)"
    }

    /// Tailscale 分配的地址：IPv4 `100.64.0.0/10`、IPv6 `fd7a:115c:a1e0::/48`，或 MagicDNS 的 `ts.net` 名称。
    /// `100.64.0.0/10` 也是运营商级 NAT 的共享地址段；用户输入或保存到手机的地址落在该段时，几乎只可能来自 Tailscale。
    /// Mac 列举本机网卡时另需核对接口，见 `ConnectionAddresses`。
    var isTailscale: Bool {
        if let v4 = IPv4Address(host) {
            let bytes = [UInt8](v4.rawValue)
            return bytes[0] == 100 && bytes[1] & 0xC0 == 64
        }
        if let v6 = IPv6Address(host) {
            return [UInt8](v6.rawValue).prefix(6).elementsEqual([0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0])
        }
        return host == "ts.net" || host.hasSuffix(".ts.net")
    }

    init?(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 263, text.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { return nil }
        var name = text
        var suffix: Substring?
        if text.hasPrefix("[") {
            guard let end = text.firstIndex(of: "]") else { return nil }
            name = String(text[text.index(after: text.startIndex)..<end])
            guard IPv6Address(name) != nil else { return nil }
            let rest = text[text.index(after: end)...]
            if !rest.isEmpty {
                guard rest.first == ":" else { return nil }
                suffix = rest.dropFirst()
            }
        } else if let index = text.firstIndex(of: ":"), index == text.lastIndex(of: ":") {
            name = String(text[..<index])
            suffix = text[text.index(after: index)...]
        }
        if let suffix {
            guard suffix.allSatisfy(\.isNumber), let number = UInt16(suffix), number > 0 else { return nil }
            port = number
        } else { port = Self.defaultPort }

        if let v6 = IPv6Address(name), !name.contains("%") {
            host = v6.debugDescription
        } else if let v4 = IPv4Address(name) {
            host = v4.debugDescription
        } else {
            if name.hasSuffix(".") { name.removeLast() }
            let labels = name.split(separator: ".", omittingEmptySubsequences: false)
            guard !name.isEmpty, name.utf8.count <= 253, name.contains(where: \.isLetter),
                  labels.allSatisfy({ label in
                      (1...63).contains(label.count) && label.first != "-" && label.last != "-"
                          && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
                  }) else { return nil }
            host = name.lowercased()
        }
    }
}
