import Foundation
import Network

enum ConnectionAddresses {
    struct Entry: Hashable, Sendable {
        let label: String
        /// 离开局域网后仍可用的 Tailscale 地址。
        let tailscale: Bool
    }

    static func current(port: UInt16) -> [Entry] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(first) }
        var interfaces: [(name: String, host: String)] = []
        for node in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let info = node.pointee
            guard info.ifa_flags & UInt32(IFF_UP | IFF_LOOPBACK) == UInt32(IFF_UP),
                  let address = info.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let host = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            interfaces.append((String(cString: info.ifa_name), host))
        }
        return arrange(interfaces, port: port)
    }

    /// Tailscale 地址排在最前，其余先 IPv4 后 IPv6。
    /// Tailscale 的 IPv6 前缀 `fd7a:115c:a1e0::/48` 是专用的，直接认定。
    /// `100.64.0.0/10` 还被运营商级 NAT 和其他 VPN 使用（例如 Cloudflare 客户端在 utun 上分配 `100.96.0.0/12`），
    /// 所以只有同一接口上也有 Tailscale IPv6 地址时才认定。
    static func arrange(_ interfaces: [(name: String, host: String)], port: UInt16) -> [Entry] {
        var addresses: [(name: String, address: DirectAddress)] = []
        for (name, host) in interfaces {
            if let ipv6 = IPv6Address(host), ipv6.isLinkLocal { continue }
            if let ipv4 = IPv4Address(host), ipv4.isLinkLocal { continue }
            let text = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
            if let address = DirectAddress(text) { addresses.append((name, address)) }
        }
        let tailnet = Set(addresses.filter { $0.address.isTailscale && $0.address.host.contains(":") }.map(\.name))
        var entries: [String: Entry] = [:]
        for (name, address) in addresses {
            let tailscale = address.isTailscale && tailnet.contains(name)
            let known = entries[address.label]?.tailscale ?? false
            entries[address.label] = Entry(label: address.label, tailscale: tailscale || known)
        }
        return entries.values.sorted { lhs, rhs in
            if lhs.tailscale != rhs.tailscale { return lhs.tailscale }
            let lhsV6 = lhs.label.hasPrefix("["), rhsV6 = rhs.label.hasPrefix("[")
            if lhsV6 != rhsV6 { return rhsV6 }
            return lhs.label < rhs.label
        }
    }
}
