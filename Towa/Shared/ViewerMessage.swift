import Foundation

/// 手机发往 Mac 的控制消息。线上仍以 `DesktopInput` 记录传输，每种 `t` 对应一个分支。
/// 旧版本手机可能缺省的字段保持可选，接收方的取舍仍写在各自的处理处。
/// 显示器代次由输入队列写入记录，不属于单条消息；只有画面进度自带代次。
nonisolated enum ViewerMessage: Equatable, Sendable {
    // 连接与画面
    case hello(ViewerHello)
    case bye(reason: String?)
    case ping(sentAt: Int?)
    case viewerActive(pauseID: Int?, active: Bool?)
    case keyframe
    case bitrate(BitrateRequest)
    case pictureReady(PictureTiming?)
    case pictureProgress(PictureTiming?, generation: Int?)
    case canvas(width: Int?, height: Int?, scale: Int?, refreshRate: Int?)
    // 声音与麦克风
    case sound(requestID: Int?, enable: Bool?, codec: String? = nil)
    case microphone(requestID: Int?, active: Bool?, mode: String? = nil)
    case dictate(requestID: Int?)
    // 键鼠
    case key(usage: Int?, down: Bool?, modifiers: Int? = nil, afterText: Int? = nil)
    case pointer(phase: String?, x: Double?, y: Double?, button: Int? = nil, sequence: Int? = nil)
    case scroll(x: Double?, y: Double?, dx: Double?, dy: Double?)
    case magnify(phase: String?, x: Double?, y: Double?, delta: Double?)
    case rotate(phase: String?, x: Double?, y: Double?, delta: Double?)
    case cursorSync(trackpad: Bool?, sequence: Int? = nil)
    // 文字与编辑
    /// `submit` 表示写入后由 Mac 在同一窗口按一次回车。旧版主机不声明 `textSubmit`，手机不携带。
    case text(String?, requestID: Int?, submit: Bool? = nil)
    case selection(requestID: Int?)
    case caret(CaretRequest)
    case appShortcut(AppShortcut)
    case macShortcut(action: String?, bundle: String? = nil)
    case navigation(kind: String?, press: String?, requestID: Int?)
    // 显示器、窗口与应用
    case selectDisplay(id: Int?)
    case screens(String?)
    case windows(String?)
    case fitWindow(FitWindowRequest)
    case restoreWindows
    case apps(AppsRequest)
    case appWindows(AppWindowsRequest)
    case media(String?)
    /// 本版本不认识的类型。保留原记录，接收方按旧规则处理。
    case unknown(DesktopInput)

    nonisolated struct ViewerHello: Equatable, Sendable {
        /// 新版手机声明按物理显示器编号，旧版不带。
        var physicalDisplays: Bool
        var device: String?
        var width, height, scale, refreshRate: Int?
        var fps, kbps, version: Int?
        var textPriority: Bool?
        var usageSubtitle: Bool?
        var layoutID: String?
        var windowCrop: Bool? = nil
        /// 机型代号，如 iPhone18,2。旧版不带。
        var deviceModel: String? = nil
    }

    nonisolated struct BitrateRequest: Equatable, Sendable {
        /// `low` 降一级，其余升一级。
        var kind: String?
        /// 新版手机附带最近一秒实收码率，0 表示尚无统计。旧版不带。
        var receivedKbps: Int?
        var backlogMS: Int?
        /// 系统受限路径（低数据模式）下的降档请求。
        var constrained = false
    }

    nonisolated struct CaretRequest: Equatable, Sendable {
        /// `begin`、`end` 或 `CaretUnit` 原值。
        var kind: String?
        var bundle: String?
        var steps: Int?
        var extend: Bool?
        var requestID: Int?
    }

    nonisolated struct AppShortcut: Equatable, Sendable {
        var usage: Int?
        var modifiers: Int?
        /// `DesktopSymbol` 原值。存在时按字符输入，不使用按键。
        var symbol: String?
        var bundle: String?
        var afterText: Int?
    }

    nonisolated struct FitWindowRequest: Equatable, Sendable {
        var enabled: Bool?
        var follow = false
        var width, height: Int?
        var contentScale: String?
    }

    nonisolated struct AppsRequest: Equatable, Sendable {
        var kind: String?
        /// 应用标识。列表请求以 `cached` 表示手机已有列表，主机不必完整重建。
        var bundle: String?
        var requestID: Int?
        /// 启动请求的编号。
        var launchID: Int?
    }

    nonisolated struct AppWindowsRequest: Equatable, Sendable {
        var kind: String?
        var bundle: String?
        var requestID: Int?
        var windowID: Int?
        var windowIDs: [Int]?
    }
}

nonisolated extension ViewerMessage {
    init(_ r: DesktopInput) {
        switch r.t {
        case "hello":
            self = .hello(ViewerHello(physicalDisplays: r.kind == "physicalDisplays", device: r.msg,
                                      width: r.w, height: r.h, scale: r.scale, refreshRate: r.hz,
                                      fps: r.fps, kbps: r.kbps, version: r.v, textPriority: r.textPriority,
                                      usageSubtitle: r.usageSubtitle, layoutID: r.layoutID, windowCrop: r.windowCrop,
                                      deviceModel: r.deviceModel))
        case "bye": self = .bye(reason: r.kind)
        case "ping": self = .ping(sentAt: r.t0)
        case "viewerActive": self = .viewerActive(pauseID: r.t0, active: r.down)
        case "keyframe": self = .keyframe
        case "data":
            self = .bitrate(BitrateRequest(kind: r.kind, receivedKbps: r.kbps, backlogMS: r.age,
                                           constrained: r.msg == "constrained"))
        case "pictureReady": self = .pictureReady(r.picture)
        case "pictureProgress": self = .pictureProgress(r.picture, generation: r.generation)
        case "canvas": self = .canvas(width: r.w, height: r.h, scale: r.scale, refreshRate: r.hz)
        case "sound": self = .sound(requestID: r.t0, enable: r.down, codec: r.kind)
        case "mic": self = .microphone(requestID: r.t0, active: r.down, mode: r.kind)
        case "dictate": self = .dictate(requestID: r.t0)
        case "key": self = .key(usage: r.code, down: r.down, modifiers: r.mods, afterText: r.afterText)
        case "pointer": self = .pointer(phase: r.kind, x: r.x, y: r.y, button: r.button, sequence: r.t0)
        case "scroll": self = .scroll(x: r.x, y: r.y, dx: r.dx, dy: r.dy)
        case "magnify": self = .magnify(phase: r.kind, x: r.x, y: r.y, delta: r.dx)
        case "rotate": self = .rotate(phase: r.kind, x: r.x, y: r.y, delta: r.dx)
        case "cursorSync": self = .cursorSync(trackpad: r.down, sequence: r.t0)
        case "text": self = .text(r.msg, requestID: r.t0, submit: r.submit)
        case "selection": self = .selection(requestID: r.t0)
        case "caret":
            self = .caret(CaretRequest(kind: r.kind, bundle: r.msg, steps: r.code, extend: r.down, requestID: r.t0))
        case "appShortcut":
            self = .appShortcut(AppShortcut(usage: r.code, modifiers: r.mods, symbol: r.kind, bundle: r.msg,
                                            afterText: r.afterText))
        case "macShortcut": self = .macShortcut(action: r.kind, bundle: r.msg)
        case "navigation": self = .navigation(kind: r.kind, press: r.msg, requestID: r.t0)
        case "selectDisplay": self = .selectDisplay(id: r.code)
        case "screens": self = .screens(r.kind)
        case "windows": self = .windows(r.kind)
        case "fitWindow":
            self = .fitWindow(FitWindowRequest(enabled: r.down, follow: r.kind == "follow", width: r.w, height: r.h,
                                               contentScale: r.windowScale))
        case "restoreWindows": self = .restoreWindows
        case "apps": self = .apps(AppsRequest(kind: r.kind, bundle: r.msg, requestID: r.t0, launchID: r.code))
        case "appWindows":
            self = .appWindows(AppWindowsRequest(kind: r.kind, bundle: r.msg, requestID: r.t0, windowID: r.code,
                                                 windowIDs: r.windowIDs))
        case "media": self = .media(r.kind)
        default: self = .unknown(r)
        }
    }

    /// 线上记录。显示器代次由发送方另行写入。
    var record: DesktopInput {
        switch self {
        case .hello(let h):
            DesktopInput(t: "hello", kind: h.physicalDisplays ? "physicalDisplays" : nil, msg: h.device,
                         w: h.width, h: h.height, scale: h.scale, hz: h.refreshRate, fps: h.fps, kbps: h.kbps,
                         v: h.version, textPriority: h.textPriority, usageSubtitle: h.usageSubtitle,
                         layoutID: h.layoutID, windowCrop: h.windowCrop, deviceModel: h.deviceModel)
        case .bye(let reason): DesktopInput(t: "bye", kind: reason)
        case .ping(let sentAt): DesktopInput(t: "ping", t0: sentAt)
        case .viewerActive(let id, let active): DesktopInput(t: "viewerActive", down: active, t0: id)
        case .keyframe: DesktopInput(t: "keyframe")
        case .bitrate(let b):
            DesktopInput(t: "data", kind: b.kind, msg: b.constrained ? "constrained" : nil, kbps: b.receivedKbps,
                         age: b.backlogMS)
        case .pictureReady(let timing): DesktopInput(t: "pictureReady", picture: timing)
        case .pictureProgress(let timing, let generation):
            DesktopInput(t: "pictureProgress", generation: generation, picture: timing)
        case .canvas(let w, let h, let scale, let hz): DesktopInput(t: "canvas", w: w, h: h, scale: scale, hz: hz)
        case .sound(let id, let enable, let codec): DesktopInput(t: "sound", kind: codec, down: enable, t0: id)
        case .microphone(let id, let active, let mode): DesktopInput(t: "mic", kind: mode, down: active, t0: id)
        case .dictate(let id): DesktopInput(t: "dictate", t0: id)
        case .key(let usage, let down, let mods, let afterText):
            DesktopInput(t: "key", code: usage, down: down, mods: mods, afterText: afterText)
        case .pointer(let phase, let x, let y, let button, let sequence):
            DesktopInput(t: "pointer", kind: phase, x: x, y: y, button: button, t0: sequence)
        case .scroll(let x, let y, let dx, let dy): DesktopInput(t: "scroll", x: x, y: y, dx: dx, dy: dy)
        case .magnify(let phase, let x, let y, let delta):
            DesktopInput(t: "magnify", kind: phase, x: x, y: y, dx: delta)
        case .rotate(let phase, let x, let y, let delta):
            DesktopInput(t: "rotate", kind: phase, x: x, y: y, dx: delta)
        case .cursorSync(let trackpad, let sequence): DesktopInput(t: "cursorSync", down: trackpad, t0: sequence)
        case .text(let text, let id, let submit): DesktopInput(t: "text", msg: text, t0: id, submit: submit)
        case .selection(let id): DesktopInput(t: "selection", t0: id)
        case .caret(let c):
            DesktopInput(t: "caret", kind: c.kind, code: c.steps, down: c.extend, msg: c.bundle, t0: c.requestID)
        case .appShortcut(let s):
            DesktopInput(t: "appShortcut", kind: s.symbol, code: s.usage, mods: s.modifiers, msg: s.bundle,
                         afterText: s.afterText)
        case .macShortcut(let action, let bundle): DesktopInput(t: "macShortcut", kind: action, msg: bundle)
        case .navigation(let kind, let press, let id): DesktopInput(t: "navigation", kind: kind, msg: press, t0: id)
        case .selectDisplay(let id): DesktopInput(t: "selectDisplay", code: id)
        case .screens(let kind): DesktopInput(t: "screens", kind: kind)
        case .windows(let kind): DesktopInput(t: "windows", kind: kind)
        case .fitWindow(let f):
            DesktopInput(t: "fitWindow", kind: f.follow ? "follow" : nil, down: f.enabled, w: f.width, h: f.height,
                         windowScale: f.contentScale)
        case .restoreWindows: DesktopInput(t: "restoreWindows")
        case .apps(let a): DesktopInput(t: "apps", kind: a.kind, code: a.launchID, msg: a.bundle, t0: a.requestID)
        case .appWindows(let a):
            DesktopInput(t: "appWindows", kind: a.kind, code: a.windowID, msg: a.bundle, t0: a.requestID,
                         windowIDs: a.windowIDs)
        case .media(let kind): DesktopInput(t: "media", kind: kind)
        case .unknown(let record): record
        }
    }

    /// 直接操作 Mac 前台的消息。收到后结束正文光标绑定，并停止按住说话的听写。
    /// `activate` 是旧版手机的应用切换类型，本版本只保留这一副作用。
    var takesFocus: Bool {
        switch self {
        case .key, .appShortcut, .macShortcut, .text, .navigation, .pointer: true
        case .unknown(let record): record.t == "activate"
        default: false
        }
    }
}
