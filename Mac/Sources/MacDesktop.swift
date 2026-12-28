import AppKit
import Foundation
import IOKit
import Network

/// 仅在所有桥成员都来自系统雷雳 IP 驱动时标记为雷雳。
enum CablePath {
    static func bridges(_ inventory: String, ports: Set<String>) -> Set<String> {
        var members = [String: Set<String>]()
        var name = ""
        for line in inventory.split(separator: "\n") {
            if !line.first!.isWhitespace {
                name = String(line.prefix(while: { $0 != ":" }))
            } else {
                let fields = line.split(whereSeparator: \.isWhitespace)
                if fields.count > 1, fields.first == "member:" { members[name, default: []].insert(String(fields[1])) }
            }
        }
        return Set(members.keys.filter { members[$0]!.isSubset(of: ports) })
    }

    @concurrent static func current() async -> Set<String> {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleThunderboltIPPort"), &iterator) == 0 else { return [] }
        defer { IOObjectRelease(iterator) }
        var ports = Set<String>()
        while true {
            let port = IOIteratorNext(iterator)
            guard port != 0 else { break }
            defer { IOObjectRelease(port) }
            if let name = IORegistryEntrySearchCFProperty(port, kIOServicePlane, "BSD Name" as CFString,
                kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively)) as? String { ports.insert(name) }
        }
        guard !ports.isEmpty else { return [] }
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        task.arguments = ["-a"]
        task.standardOutput = pipe
        do { try task.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return bridges(String(decoding: data, as: UTF8.self), ports: ports)
    }

    static func matches(_ path: NWPath?, interfaces: Set<String>) -> Bool {
        guard let path, path.status == .satisfied, !path.usesInterfaceType(.wifi) else { return false }
        return path.availableInterfaces.contains { interfaces.contains($0.name) && path.usesInterfaceType($0.type) }
    }
}

/// 局域网中发现的同一台 Mac 只有一项。发现雷雳路径时绑定该接口，否则由系统选择本地网络路径。
/// 按地址连接的 Mac 另列一项，一律按普通网络处理，不与发现到的同名 Mac 混淆。
struct MacDestination: Identifiable, Sendable {
    let name: String
    let type: String
    let domain: String
    var interface: NWInterface?
    /// 主机正在提供 Towa 5K 屏。只用于决定请求哪块屏，授权仍由主机核对。
    let fiveK: Bool
    /// 对方广播的完整机型，如 Mac mini (2024)，用于选设备图。
    var model = ""
    /// 用户输入的地址与须核对的配对身份。
    var direct: DirectTarget?
    var id: String { direct.map { "\0address." + $0.id } ?? name }
    var wired: Bool { interface != nil }
    var endpoint: NWEndpoint { direct?.address.endpoint ?? .service(name: name, type: type, domain: domain, interface: interface) }
    /// 名称以外另需显示的地址。名称就是地址时不重复。
    var address: String? { direct.flatMap { $0.id == name ? nil : $0.id } }
    var overNetwork: Self {
        var copy = self
        copy.interface = nil
        return copy
    }
}

/// 看到过桌面后，连接失败时是否继续重连。
struct ReconnectRule {
    private var busyRetries = 0

    /// 对方释放旧连接前会回复占用，因此允许再试几次，超过后视为确有其他设备在使用。
    mutating func expectBusy() { busyRetries = 3 }
    mutating func reset() { busyRetries = 0 }

    mutating func allows(_ error: Error) -> Bool {
        let link = error as? LinkError
        if link == .closed || error is NWError {
            // 本机先察觉断开时，对方仍保留着这台 Mac 的旧连接。
            expectBusy()
            return true
        }
        guard link == .hostBusy, busyRetries > 0 else { return false }
        busyRetries -= 1
        return true
    }
}

extension MacDestination {
    init(_ target: DirectTarget) {
        self.init(name: target.account, type: "", domain: "", interface: nil, fiveK: false, direct: target)
    }
}

@MainActor final class MacDiscovery {
    private var browser: NWBrowser?
    private var token = UUID()
    private let interfaces: @Sendable () async -> Set<String>
    private let makeBrowser: @MainActor () -> NWBrowser

    init(interfaces: @escaping @Sendable () async -> Set<String>, makeBrowser: @escaping @MainActor () -> NWBrowser) {
        self.interfaces = interfaces
        self.makeBrowser = makeBrowser
    }

    func stop() {
        token = UUID()
        browser?.cancel()
        browser = nil
    }

    func start(own: @escaping @MainActor @Sendable () -> String?, publish: @escaping @MainActor @Sendable ([MacDestination], Bool) -> Void) {
        stop()
        let browser = makeBrowser()
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor [weak self, weak browser] in
                guard let self, let browser, browser === self.browser else { return }
                let revision = UUID()
                self.token = revision
                let bridges = await self.interfaces()
                guard revision == self.token else { return }
                var found = [String: MacDestination]()
                for result in results {
                    guard case .service(let name, let type, let domain, _) = result.endpoint, name != own() else { continue }
                    let cable = result.interfaces.first { bridges.contains($0.name) }
                    // 同名服务可能按接口分成多条结果，已找到雷雳路径时不被普通路径覆盖。
                    if found[name]?.wired == true && cable == nil { continue }
                    var fiveK = false, model = ""
                    if case .bonjour(let record) = result.metadata {
                        fiveK = record.dictionary[MacDesktop.highResolution] == "1"
                        model = record.dictionary["model"] ?? ""
                    }
                    found[name] = MacDestination(name: name, type: type, domain: domain, interface: cable, fiveK: fiveK, model: model)
                }
                publish(found.values.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }, false)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let browser, browser === self?.browser else { return }
                switch state {
                case .failed, .waiting: publish([], true)
                default: break
                }
            }
        }
        browser.start(queue: DispatchQueue(label: "Towa.BrowseMac"))
    }
}

/// 观看窗口离开与回到眼前时的会话状态。系统会重复通知，只在状态真正改变时给出动作。
struct DesktopPresence {
    enum Action: Equatable {
        /// 雷雳会话的视频不间断，只告知主机窗口是否可见。
        case leave, enter
        /// 暂停主机视频，回来后用同一编号恢复。
        case pause(Int), resume(Int)
    }

    private var held: Int?
    private var away = false
    private var resuming = false
    /// 从暂停到主机确认恢复，途中的画面与声音都已作废。
    var streaming: Bool { held == nil }
    var active: Bool { streaming && !away }

    /// `continuous` 表示视频可在后台继续，`pausable` 表示主机支持暂停。
    mutating func update(visible: Bool, continuous: Bool, pausable: Bool, now: Int) -> Action? {
        if visible {
            if away { away = false; return .enter }
            guard let held, !resuming else { return nil }
            resuming = true
            return .resume(held)
        }
        guard active else { return nil }
        if continuous { away = true; return .leave }
        guard pausable else { return nil }
        held = now
        return .pause(now)
    }

    /// 主机已按编号恢复视频。旧编号无效。
    mutating func resumed(_ id: Int?) -> Bool {
        guard let id, id == held else { return false }
        held = nil
        resuming = false
        return true
    }
}

enum MacDesktop {
    static let wired = "thunderbolt"
    static let highResolution = "desktop5K"
    static let available = "macDesktop"
    /// 雷雳会话的窗口可见性。既是主机声明的能力，也是观看端发送的消息类型。
    static let visibility = "desktopVisible"
    /// 主机所共享屏幕的壁纸。既是主机声明的能力，也是观看端的请求与主机答复的消息类型。
    static let wallpaper = "desktopWallpaper"
    static let hostVersions = DesktopVersions(minimum: 1, maximum: 2)
    static let extended = DesktopVersions(minimum: 2, maximum: 2)

    static func hello(wired: Bool, fiveK: Bool, lossless: Bool = false) -> DesktopInput {
        var input = DesktopInput(t: "hello", kind: "physicalDisplays", msg: "Mac",
            w: fiveK ? 5120 : 3840, h: fiveK ? 2880 : 2160, scale: 2, hz: 60, fps: 60,
            kbps: fiveK ? 200_000 : 40_000, v: fiveK ? 2 : 1)
        input.macDesktop = true
        input.deviceModel = DeviceModel.identifier
        input.cableOnly = wired
        input.match5K = fiveK
        if wired && fiveK { input.bandFrames = true; input.bandCells = true }
        input.lossless = lossless && fiveK
        return input
    }

    /// 指针停在画面顶部中间时呼出工具栏。范围要窄，避免妨碍点按对方菜单栏。
    static func summonsControls(_ p: CGPoint, view: CGSize) -> Bool {
        p.y >= view.height - 3 && p.y <= view.height + 1 && abs(p.x - view.width / 2) <= 150
    }

    /// 雷雳会话中断后只自动恢复雷雳。改走局域网须由用户选择。
    static func mayReconnect(wired: Bool, cable: Bool) -> Bool { cable || !wired }

    /// 画面每秒最多更新的次数，取主机提供的与观看屏幕能显示的较低者。
    static func rate(host: Int?, screen: Int?) -> Int? {
        guard let host, host > 0 else { return nil }
        guard let screen, screen > 0 else { return host }
        return min(host, screen)
    }

    static func canShare(_ id: UInt32, in permitted: [DesktopDisplay]) -> Bool {
        permitted.contains { $0.id == id && $0.bounds.size == CGSize(width: 2560, height: 1440) && $0.scale == 2 }
    }

    static func point(_ p: CGPoint, view: CGSize, image: CGSize, clamp: Bool) -> CGPoint? {
        guard image.width > 0, image.height > 0, view.width > 0, view.height > 0 else { return nil }
        let scale = min(view.width / image.width, view.height / image.height)
        let w = image.width * scale, h = image.height * scale
        let x = (p.x - (view.width - w) / 2) / w, y = 1 - (p.y - (view.height - h) / 2) / h
        guard clamp || ((0...1).contains(x) && (0...1).contains(y)) else { return nil }
        return CGPoint(x: min(1, max(0, x)), y: min(1, max(0, y)))
    }
}
