import CoreGraphics
import Foundation

/// Mac 发往手机的 0x10 控制记录。字段名与类型沿用旧版主机发送的键，旧版手机按同一结构解码。
/// 未设置的字段不写入记录；旧版手机对缺省与 null 一视同仁。
nonisolated struct DesktopUpdate: Codable, Equatable, Sendable {
    var t: String
    var kind: String?
    var mirrored: Bool?
    var t0: Int?
    var encodeMS, writeMS, replaced: Int?
    var x, y, hx, hy: Double?
    var visible: Bool?
    /// 图片以 Base64 文本传输。
    var img: Data?
    var msg: String?
    var code: Int?
    var w, h: Double?
    var fps, kbps: Int?
    /// videoSettings 中新版主机的降档级数。
    var depth: Int?
    var captureFPS, encodeFPS: Double?
    var captureState: String?
    /// videoSource 的画面像素尺寸与所在显示器的点尺寸。
    var pw, ph, dw, dh: Double?

    func packet() throws -> Data {
        try Data([0x10]) + JSONEncoder().encode(self)
    }
}

/// Mac 发往手机的控制消息。线上仍以 `DesktopUpdate` 记录传输，每种 `t` 对应一个分支。
/// 旧版主机可能缺省的字段保持可选，接收方的取舍仍写在各自的处理处。
nonisolated enum HostMessage: Equatable, Sendable {
    // 连接
    /// 逗号分隔的 `HostCapability` 原值。
    case capabilities(String?)
    /// 原因缺省表示用户在 Mac 上结束共享。
    case endedAtMac(reason: String?)
    case captureDenied
    /// 旧版主机的拒绝通知。
    case bye(reason: String?)
    case pong(Pong)
    case viewerResumed(pauseID: Int?)
    // 画面与显示器
    case videoSettings(VideoSettings)
    /// 显示器目录的 JSON 文本。displayChanged 表示画面已切换，需要等待新画面。
    case displayList(String?)
    case displayChanged(String?)
    case screens(arrangement: String?, mirrored: Bool?)
    case windowRegion(WindowRegion)
    /// 之后到达的该尺寸画面覆盖的屏幕范围。仅发给声明 `windowCrop` 的手机。
    case videoSource(VideoSource)
    case cursor(Cursor)
    // 声音与麦克风
    case sound(requestID: Int?, state: String?)
    case microphone(requestID: Int?, state: String?)
    case dictation(requestID: Int?, state: String?)
    // 文字与编辑
    case caret(requestID: Int?, status: String?)
    /// Mac 键盘焦点所在文本框占屏幕的比例范围，缺省表示焦点不在文本框中。旧版手机忽略，旧版主机不发送。
    case textFocus(CGRect?)
    case selection(requestID: Int?, result: String?, text: String?)
    case textReceipt(requestID: Int?, result: String?)
    /// `list` 携带导航快照的 JSON 文本，其余为 `NavigationResult` 原值。
    case navigation(kind: String?, payload: String?, requestID: Int?)
    /// 用量的 JSON 文本，缺省表示清除。
    case codexUsage(String?)
    // 应用与窗口
    case app(DesktopAppReply)
    /// 本版本不认识的类型或缺少必需字段的应用回执。保留原记录，接收方忽略。
    case unknown(DesktopUpdate)

    nonisolated struct Pong: Equatable, Sendable {
        var sentAt: Int?
        var encodeMS, writeMS, replaced: Int?
        /// `DesktopCaptureState` 原值。
        var captureState: String?
        /// 同一编码器两个采样点之间的速率。首个回复不带。
        var captureFPS, encodeFPS: Double?
    }

    nonisolated struct VideoSettings: Equatable, Sendable {
        var fps: Int?
        var width, height: Double?
        var depth: Int?
        var kbps: Int?
    }

    nonisolated struct WindowRegion: Equatable, Sendable {
        /// `active`、`off` 或 `resumeSelected`。
        var state: String?
        var x, y, width, height: Double?

        init(state: String?, x: Double? = nil, y: Double? = nil, width: Double? = nil, height: Double? = nil) {
            self.state = state
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        init(state: String, frame: CGRect?) {
            self.init(state: state, x: frame.map { Double($0.minX) }, y: frame.map { Double($0.minY) },
                      width: frame.map { Double($0.width) }, height: frame.map { Double($0.height) })
        }

        /// 只有 active 且落在画面内的归一化范围有效。
        var frame: CGRect? {
            guard state == "active", let x, let y, let width, let height, width > 0, height > 0, x >= 0, y >= 0,
                  x + width <= 1.000001, y + height <= 1.000001 else { return nil }
            return CGRect(x: x, y: y, width: width, height: height)
        }
    }

    nonisolated struct VideoSource: Equatable, Sendable {
        /// 画面在所在显示器内的归一化范围。
        var x, y, width, height: Double?
        /// 画面像素尺寸，手机按它把范围对应到收到的帧。
        var pixelWidth, pixelHeight: Double?
        /// 显示器的点尺寸，手机据此还原整块屏幕的比例。
        var displayWidth, displayHeight: Double?

        init(frame: CGRect, pixels: CGSize, display: CGSize) {
            x = Double(frame.minX)
            y = Double(frame.minY)
            width = Double(frame.width)
            height = Double(frame.height)
            pixelWidth = Double(pixels.width)
            pixelHeight = Double(pixels.height)
            displayWidth = Double(display.width)
            displayHeight = Double(display.height)
        }

        init(x: Double?, y: Double?, width: Double?, height: Double?, pixelWidth: Double?, pixelHeight: Double?,
             displayWidth: Double?, displayHeight: Double?) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.displayWidth = displayWidth
            self.displayHeight = displayHeight
        }

        /// 范围须落在屏幕内，尺寸须为正。
        var frame: CGRect? {
            guard let x, let y, let width, let height, width > 0, height > 0, x >= -0.000001, y >= -0.000001,
                  x + width <= 1.000001, y + height <= 1.000001 else { return nil }
            return CGRect(x: x, y: y, width: width, height: height)
        }

        var pixels: CGSize? {
            guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else { return nil }
            return CGSize(width: pixelWidth, height: pixelHeight)
        }

        var display: CGSize? {
            guard let displayWidth, let displayHeight, displayWidth > 0, displayHeight > 0 else { return nil }
            return CGSize(width: displayWidth, height: displayHeight)
        }
    }

    nonisolated struct Cursor: Equatable, Sendable {
        var sequence: Int?
        var visible: Bool?
        /// 光标在画面内时的归一化位置。
        var x, y: Double?
        /// 旧版主机随位置附带的光标图与热点。
        var image: Data?
        var hotspotX, hotspotY: Double?
    }
}

nonisolated extension HostMessage {
    init(_ r: DesktopUpdate) {
        switch r.t {
        case "capabilities": self = .capabilities(r.msg)
        case "endedAtMac": self = .endedAtMac(reason: r.kind)
        case "captureDenied": self = .captureDenied
        case "bye": self = .bye(reason: r.kind)
        case "pong":
            self = .pong(Pong(sentAt: r.t0, encodeMS: r.encodeMS, writeMS: r.writeMS, replaced: r.replaced,
                              captureState: r.captureState, captureFPS: r.captureFPS, encodeFPS: r.encodeFPS))
        case "viewerResumed": self = .viewerResumed(pauseID: r.t0)
        case "videoSettings":
            self = .videoSettings(VideoSettings(fps: r.fps, width: r.w, height: r.h, depth: r.depth, kbps: r.kbps))
        case "displayList": self = .displayList(r.msg)
        case "displayChanged": self = .displayChanged(r.msg)
        case "screens": self = .screens(arrangement: r.kind, mirrored: r.mirrored)
        case "windowRegion": self = .windowRegion(WindowRegion(state: r.kind, x: r.x, y: r.y, width: r.w, height: r.h))
        case "videoSource":
            self = .videoSource(VideoSource(x: r.x, y: r.y, width: r.w, height: r.h, pixelWidth: r.pw, pixelHeight: r.ph,
                                            displayWidth: r.dw, displayHeight: r.dh))
        case "cursor":
            self = .cursor(Cursor(sequence: r.t0, visible: r.visible, x: r.x, y: r.y, image: r.img,
                                  hotspotX: r.hx, hotspotY: r.hy))
        case "sound": self = .sound(requestID: r.t0, state: r.kind)
        case "mic": self = .microphone(requestID: r.t0, state: r.kind)
        case "dictation": self = .dictation(requestID: r.t0, state: r.kind)
        case "caret": self = .caret(requestID: r.t0, status: r.kind)
        case "textFocus":
            if r.kind == "on", let x = r.x, let y = r.y, let w = r.w, let h = r.h {
                self = .textFocus(CGRect(x: x, y: y, width: w, height: h))
            } else { self = .textFocus(nil) }
        case "selection": self = .selection(requestID: r.t0, result: r.kind, text: r.msg)
        case "textReceipt": self = .textReceipt(requestID: r.t0, result: r.kind)
        case "navigation": self = .navigation(kind: r.kind, payload: r.msg, requestID: r.t0)
        case "codexUsage": self = .codexUsage(r.msg)
        case "apps", "appWindows": self = DesktopAppReply(r).map(HostMessage.app) ?? .unknown(r)
        default: self = .unknown(r)
        }
    }

    /// 线上记录。
    var record: DesktopUpdate {
        switch self {
        case .capabilities(let list): DesktopUpdate(t: "capabilities", msg: list)
        case .endedAtMac(let reason): DesktopUpdate(t: "endedAtMac", kind: reason)
        case .captureDenied: DesktopUpdate(t: "captureDenied")
        case .bye(let reason): DesktopUpdate(t: "bye", kind: reason)
        case .pong(let p):
            DesktopUpdate(t: "pong", t0: p.sentAt, encodeMS: p.encodeMS, writeMS: p.writeMS, replaced: p.replaced,
                          captureFPS: p.captureFPS, encodeFPS: p.encodeFPS, captureState: p.captureState)
        case .viewerResumed(let id): DesktopUpdate(t: "viewerResumed", t0: id)
        case .videoSettings(let s):
            DesktopUpdate(t: "videoSettings", w: s.width, h: s.height, fps: s.fps, kbps: s.kbps, depth: s.depth)
        case .displayList(let catalog): DesktopUpdate(t: "displayList", msg: catalog)
        case .displayChanged(let catalog): DesktopUpdate(t: "displayChanged", msg: catalog)
        case .screens(let arrangement, let mirrored): DesktopUpdate(t: "screens", kind: arrangement, mirrored: mirrored)
        case .windowRegion(let r): DesktopUpdate(t: "windowRegion", kind: r.state, x: r.x, y: r.y, w: r.width, h: r.height)
        case .videoSource(let s):
            DesktopUpdate(t: "videoSource", x: s.x, y: s.y, w: s.width, h: s.height,
                          pw: s.pixelWidth, ph: s.pixelHeight, dw: s.displayWidth, dh: s.displayHeight)
        case .cursor(let c):
            DesktopUpdate(t: "cursor", t0: c.sequence, x: c.x, y: c.y, hx: c.hotspotX, hy: c.hotspotY,
                          visible: c.visible, img: c.image)
        case .sound(let id, let state): DesktopUpdate(t: "sound", kind: state, t0: id)
        case .microphone(let id, let state): DesktopUpdate(t: "mic", kind: state, t0: id)
        case .dictation(let id, let state): DesktopUpdate(t: "dictation", kind: state, t0: id)
        case .caret(let id, let status): DesktopUpdate(t: "caret", kind: status, t0: id)
        case .textFocus(let field):
            DesktopUpdate(t: "textFocus", kind: field == nil ? "off" : "on", x: field.map { Double($0.minX) }, y: field.map { Double($0.minY) },
                          w: field.map { Double($0.width) }, h: field.map { Double($0.height) })
        case .selection(let id, let result, let text): DesktopUpdate(t: "selection", kind: result, t0: id, msg: text)
        case .textReceipt(let id, let result): DesktopUpdate(t: "textReceipt", kind: result, t0: id)
        case .navigation(let kind, let payload, let id): DesktopUpdate(t: "navigation", kind: kind, t0: id, msg: payload)
        case .codexUsage(let usage): DesktopUpdate(t: "codexUsage", msg: usage)
        case .app(let reply): reply.record
        case .unknown(let record): record
        }
    }

    func packet() throws -> Data { try record.packet() }
}
