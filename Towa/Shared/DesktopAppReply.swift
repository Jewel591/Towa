import Foundation

/// Mac 应用列表中的一项。图标是 Base64 编码的 PNG，只在应用新出现或进程变化时附带。
nonisolated struct DesktopApp: Codable, Equatable, Identifiable, Sendable {
    let bundle: String
    let name: String
    let icon: String?
    let front: Bool
    var id: String { bundle }
}

/// 应用窗口列表中的一行。`id` 是本次连接内的窗口编号。
nonisolated struct DesktopWindow: Codable, Equatable, Identifiable, Sendable {
    let id: Int
    let title: String
    let minimized: Bool
    let elsewhere: Bool
    let front: Bool
    /// 旧版主机不带以下两项。
    var movable: Bool?
    var fullScreen: Bool?
}

/// Mac 发往手机的应用与窗口回执，对应 `apps` 与 `appWindows` 两种记录。
/// 列表是 msg 中的第二层 JSON。缩略图与列表分包到达，code 是窗口编号。
nonisolated enum DesktopAppReply: Equatable, Sendable {
    nonisolated struct WindowList: Codable, Equatable, Sendable {
        let bundle: String
        let windows: [DesktopWindow]
        var reason: String?
        var request: Int?
    }

    case installed(Int, [InstalledApp])
    case icon(Int, String, Data)
    case apps([DesktopApp])
    case activation(String, Int, Bool)
    case windows(WindowList)
    case picture(String, Int, Data)
    case unavailable(String, Int)
    case raiseFailed(String, Int, request: Int? = nil)
    case movement(String, Int, Bool, request: Int? = nil)

    /// 缺少必需字段的记录返回 nil，接收方忽略。
    init?(_ update: DesktopUpdate) {
        guard let message = update.msg else { return nil }
        switch (update.t, update.kind) {
        case ("apps", "activated"), ("apps", "activateFailed"):
            guard let id = update.t0 else { return nil }
            self = .activation(message, id, update.kind == "activated")
        case ("apps", "installed"):
            guard let request = update.t0, let items = try? JSONDecoder().decode([InstalledApp].self, from: Data(message.utf8)) else { return nil }
            self = .installed(request, items)
        case ("apps", "icon"):
            guard let request = update.t0, let image = update.img else { return nil }
            self = .icon(request, message, image)
        case ("apps", "list"):
            guard let apps = try? JSONDecoder().decode([DesktopApp].self, from: Data(message.utf8)) else { return nil }
            self = .apps(apps)
        case ("appWindows", "list"):
            guard let list = try? JSONDecoder().decode(WindowList.self, from: Data(message.utf8)) else { return nil }
            self = .windows(list)
        case ("appWindows", "unavailable"):
            guard let id = update.code else { return nil }
            self = .unavailable(message, id)
        case ("appWindows", "picture"):
            guard let id = update.code, let image = update.img else { return nil }
            self = .picture(message, id, image)
        case ("appWindows", "moved"), ("appWindows", "moveFailed"):
            guard let id = update.code else { return nil }
            self = .movement(message, id, update.kind == "moved", request: update.t0)
        case ("appWindows", "raiseFailed"):
            guard let id = update.code else { return nil }
            self = .raiseFailed(message, id, request: update.t0)
        default: return nil
        }
    }

    /// 线上记录。列表编码失败时 msg 缺省，接收方按缺少字段忽略。
    var record: DesktopUpdate {
        switch self {
        case .installed(let request, let items):
            DesktopUpdate(t: "apps", kind: "installed", t0: request, msg: Self.json(items))
        case .icon(let request, let bundle, let image):
            DesktopUpdate(t: "apps", kind: "icon", t0: request, img: image, msg: bundle)
        case .apps(let apps): DesktopUpdate(t: "apps", kind: "list", msg: Self.json(apps))
        case .activation(let bundle, let request, let success):
            DesktopUpdate(t: "apps", kind: success ? "activated" : "activateFailed", t0: request, msg: bundle)
        case .windows(let list): DesktopUpdate(t: "appWindows", kind: "list", msg: Self.json(list))
        case .picture(let bundle, let id, let image):
            DesktopUpdate(t: "appWindows", kind: "picture", img: image, msg: bundle, code: id)
        case .unavailable(let bundle, let id): DesktopUpdate(t: "appWindows", kind: "unavailable", msg: bundle, code: id)
        case .raiseFailed(let bundle, let id, let request):
            DesktopUpdate(t: "appWindows", kind: "raiseFailed", t0: request, msg: bundle, code: id)
        case .movement(let bundle, let id, let success, let request):
            DesktopUpdate(t: "appWindows", kind: success ? "moved" : "moveFailed", t0: request, msg: bundle, code: id)
        }
    }

    private static func json(_ value: some Encodable) -> String? {
        (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }
}
