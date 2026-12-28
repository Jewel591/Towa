import Foundation

/// 与另一台 Mac 之间实际使用的线路。速率是这台 Mac 与线缆、路由器或交换机协商的上限，不是实际传输速度。
struct DesktopLink: Equatable, Sendable {
    enum Kind: Sendable { case thunderbolt, ethernet, wifi, other }
    let kind: Kind
    var megabits: Double?

    /// 从 `ifconfig -v` 的输出中取出一个接口。雷雳网桥取其中已连接的雷雳端口。
    static func parse(_ inventory: String, interface: String) -> Self? {
        struct Port { var type = "", active = false, members = [String](), rate: Double? }
        var ports = [String: Port](), name = ""
        for line in inventory.split(separator: "\n") {
            guard line.first!.isWhitespace else {
                name = String(line.prefix(while: { $0 != ":" }))
                ports[name] = Port()
                continue
            }
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("type: ") { ports[name]?.type = String(text.dropFirst(6)) }
            else if text == "status: active" { ports[name]?.active = true }
            else if text.hasPrefix("member: ") { ports[name]?.members.append(String(text.split(separator: " ")[1])) }
            else if text.hasPrefix("link rate: ") || text.hasPrefix("downlink rate: ") { ports[name]?.rate = limit(text) }
        }
        guard let port = ports[interface] else { return nil }
        let cables = port.members.compactMap { ports[$0] }.filter { $0.active && $0.type.contains("Thunderbolt") }
        if !cables.isEmpty { return Self(kind: .thunderbolt, megabits: cables.compactMap(\.rate).max()) }
        let kind: Kind = port.type.contains("Thunderbolt") ? .thunderbolt : port.type.contains("Wi-Fi") ? .wifi
            : port.type.contains("Ethernet") ? .ethernet : .other
        return Self(kind: kind, megabits: port.rate)
    }

    /// 一行里可能先写有效速率再写上限，取最后一个。
    private static func limit(_ text: String) -> Double? {
        let words = text.split(separator: " ")
        for index in words.indices.dropFirst().reversed() {
            guard let scale = ["Kbps": 0.001, "Mbps": 1, "Gbps": 1000][words[index]], let value = Double(words[index - 1]), value > 0 else { continue }
            return value * scale
        }
        return nil
    }

    func speed(locale: Locale = .current) -> String? {
        guard let megabits else { return nil }
        let large = megabits >= 1000
        let value = (large ? megabits / 1000 : megabits).formatted(.number.precision(.fractionLength(0...(large ? 1 : 0))).locale(locale))
        return value + (large ? " Gb/s" : " Mb/s")
    }

    @concurrent static func current(on interface: String) async -> Self? {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        task.arguments = ["-v", "-a"]
        task.standardOutput = pipe
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return parse(String(decoding: data, as: UTF8.self), interface: interface)
    }
}
