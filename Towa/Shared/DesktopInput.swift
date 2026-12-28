import Foundation

/// 仅表示整屏采集状态。系统没有为每个窗口提供内容保护判定。
nonisolated enum DesktopCaptureState: String, Sendable {
    case available, blank, suspended, stopped
}

/// 按原字符发送，避免键盘布局和输入法改变编程符号。
nonisolated enum DesktopSymbol: String, CaseIterable, Sendable {
    case slash = "/", dollar = "$", at = "@", hash = "#", bang = "!", backtick = "`"
    case backslash = "\\", pipe = "|", tilde = "~", colon = ":", ampersand = "&", star = "*"

    func event(bundle: String) -> DesktopInput {
        ViewerMessage.appShortcut(.init(symbol: rawValue, bundle: bundle)).record
    }
}

nonisolated struct DesktopInput: Codable, Sendable, Equatable {
    static let textByteLimit = 65_536
    let t: String
    var kind: String?
    var x: Double?
    var y: Double?
    var button: Int?
    var dx: Double?
    var dy: Double?
    var code: Int?
    var down: Bool?
    var mods: Int?
    var msg: String?
    var t0: Int?
    var w, h, scale, hz: Int?
    var fps, kbps, v: Int?
    /// 降档请求附带的视频积压估计（毫秒），与 kbps 一起供主机计算排空所需的目标。
    var age: Int?
    var generation: Int?
    var textPriority: Bool?
    var windowIDs: [Int]?
    var windowScale: String?
    var usageSubtitle: Bool?
    var layoutID: String?
    var picture: PictureTiming?
    /// 手机能按 `videoSource` 显示只覆盖部分屏幕的画面。旧版不带，主机继续整屏采集。
    var windowCrop: Bool?
    // 仅在按下回车时存在未确认正文的情况下携带。抬键始终按原路径释放。
    var afterText: Int?
    var submit: Bool?
    var macDesktop, cableOnly, match5K, lossless: Bool?
    /// 观看端能重建无损条带，以及条带内按单元复用的像素。旧版不带。
    var bandFrames, bandCells: Bool?
    var virtualKey, scrollPhase, momentumPhase: Int?
    /// 观看设备的机型代号，只随 hello 发送。旧版不带。
    var deviceModel: String?

    var isReturnPress: Bool {
        (code == 40 || code == 88) && ((t == "key" && down == true) || t == "appShortcut")
    }

    static let bringWindows = ViewerMessage.windows("bring").record

    static var monotonicMicros: Int { Int(DispatchTime.now().uptimeNanoseconds / 1_000) }

    static func heartbeat() -> Self {
        ViewerMessage.ping(sentAt: monotonicMicros).record
    }

    func packet() throws -> Data {
        try Data([0x10]) + JSONEncoder().encode(self)
    }

    static func key(_ code: Int, mods: Int = 0) -> [Self] {
        [true, false].map { ViewerMessage.key(usage: code, down: $0, modifiers: mods).record }
    }

    static func pointer(_ kind: String, _ p: CGPoint, button: Int = 0) -> Self {
        ViewerMessage.pointer(phase: kind, x: p.x, y: p.y, button: button).record
    }

    static func normalized(_ p: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: min(1, max(0, p.x / size.width)), y: min(1, max(0, p.y / size.height)))
    }
}

nonisolated struct ClickSequence {
    private var previous: (CGPoint, TimeInterval)?

    mutating func click(at point: CGPoint, time: TimeInterval, size: CGSize, button: Int) -> [DesktopInput] {
        var target = point
        if button == 0, let (last, stamp) = previous, time - stamp <= 0.32,
           hypot((last.x - point.x) * size.width, (last.y - point.y) * size.height) <= 6 {
            target = last
            previous = nil
        } else {
            previous = button == 0 ? (point, time) : nil
        }
        return ["down", "up"].map { .pointer($0, target, button: button) }
    }
}

nonisolated enum WindowContentScale: String, Sendable {
    case largerText, standard, moreSpace
}

/// 同一加密连接内短暂离开。计时以接收方单调时钟为准，重复请求不能延长期限。
nonisolated struct ViewerPause {
    static let limit: Duration = .seconds(8)
    private(set) var id: Int?
    private var deadline: ContinuousClock.Instant?
    var paused: Bool { id != nil }

    func expired(at now: ContinuousClock.Instant) -> Bool {
        deadline.map { now >= $0 } ?? false
    }

    mutating func begin(id: Int, at now: ContinuousClock.Instant, sustained: Bool = false) -> Bool {
        guard !paused else { return false }
        self.id = id
        deadline = sustained ? nil : now + Self.limit
        return true
    }

    mutating func resume(id: Int, at now: ContinuousClock.Instant) -> Bool {
        guard self.id == id, !expired(at: now) else { return false }
        self = Self()
        return true
    }

    static func event(id: Int, active: Bool) -> DesktopInput {
        ViewerMessage.viewerActive(pauseID: id, active: active).record
    }
}

nonisolated enum ViewerExit: String, Sendable {
    case user, background, disappeared, videoSettings, reconnecting

    var event: DesktopInput { ViewerMessage.bye(reason: rawValue).record }
}

/// 只传搜索所需的名称与应用标识，安装路径留在主机。
nonisolated struct InstalledApp: Codable, Identifiable, Sendable, Equatable {
    let bundle: String
    let name: String
    let alias: String
    var id: String { bundle }

    func matches(_ query: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || [name, alias, bundle].contains { $0.localizedStandardContains(text) }
    }
}

nonisolated struct CodexUsage: Codable, Equatable, Sendable {
    let usedPercent: Int
    let windowDurationMins: Int
    let resetsAt: Int?

    func valid(at now: Date) -> Bool {
        (0...100).contains(usedPercent) && (1...525_600).contains(windowDurationMins)
            && (resetsAt.map { Double($0) > now.timeIntervalSince1970 } ?? true)
    }
}

nonisolated enum CaretUnit: String, Sendable {
    case character, word, line

    var modifiers: Int {
        switch self {
        case .character: 0
        case .word: 4
        case .line: 8
        }
    }
}

/// 系统保留组合通过会话内的菜单发往 Mac，避免占用 iOS 自己的快捷键。
nonisolated enum MacShortcut: String, CaseIterable {
    case switchApps, spotlight, focusDock, nextWindow, minimizeWindow, closeWindow

    var targetsApp: Bool {
        switch self {
        case .switchApps, .spotlight, .focusDock: false
        case .nextWindow, .minimizeWindow, .closeWindow: true
        }
    }

    var usage: Int {
        switch self {
        case .switchApps: 43
        case .spotlight: 44
        case .focusDock: 60
        case .nextWindow: 53
        case .minimizeWindow: 16
        case .closeWindow: 26
        }
    }

    var modifier: Int { self == .focusDock ? 2 : 8 }

    func request(front: String?) -> DesktopInput? {
        if targetsApp && (front ?? "").isEmpty { return nil }
        return ViewerMessage.macShortcut(action: rawValue, bundle: targetsApp ? front : nil).record
    }
}

/// 手机端相对同一轮等待起点计时。图层就绪只代表可以显示，无法证明用户已看见。
nonisolated struct PictureTiming: Codable, Sendable, Equatable {
    enum Reason: String, Codable, Sendable { case initial, display, resume }
    enum Stage: String, Sendable { case received, enqueued, renderer, ready }
    let reason: Reason
    private(set) var received, enqueued, renderer, ready: Int?

    mutating func mark(_ stage: Stage, ms: Int) -> Bool {
        guard ms >= 0 else { return false }
        switch stage {
        case .received where received == nil: received = ms
        case .enqueued where enqueued == nil && received.map({ $0 <= ms }) == true: enqueued = ms
        case .renderer where renderer == nil && enqueued.map({ $0 <= ms }) == true: renderer = ms
        case .ready where ready == nil && renderer.map({ $0 <= ms }) == true: ready = ms
        default: return false
        }
        return true
    }

    var summary: String {
        func value(_ time: Int?) -> String { time.map(String.init) ?? "-" }
        return "reason=\(reason.rawValue) receivedMs=\(value(received)) enqueuedMs=\(value(enqueued)) " +
            "rendererMs=\(value(renderer)) readyMs=\(value(ready))"
    }
}
