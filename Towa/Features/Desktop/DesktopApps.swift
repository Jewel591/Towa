import Foundation
import Observation
import UIKit

nonisolated struct DesktopApp: Decodable, Identifiable, Sendable {
    let bundle: String
    let name: String
    let icon: String?
    let front: Bool
    var id: String { bundle }

    // Mac 上的显示名称可能随版本和语言变化，例如 ChatGPT 与 Codex 共用一个标识。
    private static let tools = [
        "com.openai.codex", "com.anthropic.claudefordesktop", "com.google.chrome",
        "com.google.antigravity",
        "com.apple.dt.xcode", "com.apple.dt.devices", "com.todesktop.230313mzl4w4u92",
        "com.microsoft.vscode", "com.exafunction.windsurf"
    ]

    var toolOrder: Int? { Self.tools.firstIndex(of: bundle.lowercased()) }
}

nonisolated struct DesktopWindow: Decodable, Identifiable, Sendable {
    let id: Int
    let title: String
    let minimized: Bool
    let elsewhere: Bool
    let front: Bool
    var movable: Bool?
    var fullScreen: Bool?
    var canMoveHere: Bool { elsewhere && !minimized && fullScreen != true && movable == true }
}

nonisolated enum DesktopAppReply: Sendable {
    struct WindowList: Decodable, Sendable {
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

    // 列表是 msg 中的第二层 JSON。缩略图与列表分包到达，code 是 Mac 窗口编号。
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
}

extension DesktopInput {
    static let listApps = Self(t: "apps", kind: "list")
    static let allApps = Self(t: "media", kind: "launchpad")
    static let endPreviews = Self(t: "appWindows", kind: "done")
}

@MainActor @Observable final class DesktopApps {
    private let send: ([DesktopInput]) -> Void
    private(set) var apps: [DesktopApp] = []
    private var recent: [String] = []
    var frontmost: DesktopApp? { apps.first(where: \.front) }
    private(set) var icons: [String: UIImage] = [:]
    @ObservationIgnored private var encodedIcons: [String: String] = [:]
    private(set) var expanded = false
    private(set) var preview: DesktopApp?
    private(set) var windows: [DesktopWindow] = []
    private(set) var pictures: [Int: UIImage] = [:]
    private(set) var loading = false
    private(set) var failed = false
    private enum WindowFailure { case move, raise }
    private var windowFailure: WindowFailure?
    var moveFailed: Bool { windowFailure == .move }
    var raiseFailed: Bool { windowFailure == .raise }
    // 移窗会同时激活目标。预览收起后，仍需等本次移动的回执。
    private var moving: Int?
    private var windowReceiptIDs = false
    var movableIDs: [Int] { windows.filter(\.canMoveHere).map(\.id) }
    private(set) var highlighted: Int?
    private(set) var revision = 0
    private(set) var selectionRevision = 0
    var supportsLibrary = false
    private(set) var libraryRequest: Int?
    private(set) var installed: [InstalledApp]?
    private(set) var libraryIcons: [String: UIImage] = [:]
    private var requestedIcons = Set<String>()
    private(set) var launching = false
    var livePreviews = false
    private(set) var previewRequest: Int?
    private var watching = Set<Int>()
    var confirmsActivation = false {
        didSet {
            if !confirmsActivation && moving == nil { activating = nil; activationFailed = false }
        }
    }
    private(set) var activating: String?
    var activationFailed = false
    private var canSelectApp: Bool { activating == nil && !activationFailed }
    var acceptsTyping: Bool { canSelectApp && windowFailure == nil }
    @ObservationIgnored private var raised: (app: DesktopApp, id: Int)?
    @ObservationIgnored private var frames: [Int: CGRect] = [:]

    init(send: @escaping ([DesktopInput]) -> Void) { self.send = send }

    private(set) var isAvailable = true

    func applyCapabilities(_ capabilities: Set<String>) {
        isAvailable = capabilities.contains("control") && capabilities.contains("apps") && !capabilities.contains("viewOnly")
        confirmsActivation = capabilities.contains("activationReceipt")
        windowReceiptIDs = capabilities.contains("windowReceiptIDs")
        livePreviews = capabilities.contains("livePreviews")
        supportsLibrary = capabilities.contains("appLibrary")
        guard !isAvailable else { return }
        // 主机撤权时已停止预览，无需把关闭命令发往只读会话。保留请求序号隔离旧回执。
        clearLibrary()
        clearPreview()
        expanded = false
        raised = nil
        moving = nil
        launching = false
        activating = nil
        activationFailed = false
        apps.removeAll()
        recent.removeAll()
        icons.removeAll()
        encodedIcons.removeAll()
    }

    var stack: [DesktopApp] {
        let recentApps = recent.compactMap { id in apps.first { $0.id == id } }
        return Array((recentApps + apps.filter { !recent.contains($0.id) }).prefix(3))
    }

    var codingTools: [DesktopApp] {
        apps.compactMap { app in app.toolOrder.map { ($0, app) } }
            .sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    func refreshTools() {
        guard !expanded, !loading else { return }
        refresh()
    }

    func refresh() {
        guard isAvailable else { return }
        revision += 1
        loading = apps.isEmpty
        failed = false
        var request = DesktopInput.listApps
        if !apps.isEmpty { request.msg = "cached" }
        send([request])
    }

    func toggle() {
        guard isAvailable, acceptsTyping else { return }
        if expanded { close() }
        else {
            expanded = true
            raised = nil
            refresh()
        }
    }

    func close() {
        dismissLibrary()
        dismissPreview()
        expanded = false
    }

    private func available(_ app: DesktopApp, pinned: Bool) -> Bool {
        canSelectApp && (pinned ? app.toolOrder != nil : expanded) && apps.contains { $0.id == app.id }
    }

    func activate(_ app: DesktopApp, pinned: Bool = false) {
        guard available(app, pinned: pinned), preview?.id != app.id else { return }
        close()
        raised = nil
        let request = beginActivation(app)
        send([DesktopInput(t: "apps", kind: "activate", msg: app.bundle, t0: request)])
    }

    private func beginActivation(_ app: DesktopApp, moving window: Int? = nil) -> Int? {
        launching = false
        selectionRevision += 1
        moving = window
        guard confirmsActivation || window != nil else { return nil }
        activating = app.bundle
        return selectionRevision
    }

    func activationTimedOut(_ request: Int) {
        guard request == selectionRevision, activating != nil else { return }
        if moving != nil {
            finishMovement(success: false)
            return
        }
        activating = nil
        raised = nil
        activationFailed = true
        refresh()
    }

    func openAll() {
        guard isAvailable, acceptsTyping else { return }
        close()
        guard supportsLibrary && confirmsActivation else { send([.allApps]); return }
        revision += 1
        libraryRequest = revision
        send([DesktopInput(t: "apps", kind: "installed", t0: revision)])
    }

    func dismissLibrary() {
        if libraryRequest != nil { send([DesktopInput(t: "apps", kind: "dismiss")]) }
        clearLibrary()
    }

    private func clearLibrary() {
        libraryRequest = nil
        installed = nil
        libraryIcons = [:]
        requestedIcons = []
    }

    func libraryTimedOut(_ request: Int) {
        guard libraryRequest == request, installed == nil else { return }
        installed = []
    }

    func loadIcon(_ item: InstalledApp) {
        guard let request = libraryRequest, icons[item.id] == nil,
              installed?.contains(item) == true, requestedIcons.insert(item.id).inserted else { return }
        send([DesktopInput(t: "apps", kind: "icon", msg: item.id, t0: request)])
    }

    func launch(_ item: InstalledApp) {
        guard acceptsTyping, let request = libraryRequest, installed?.contains(item) == true,
              supportsLibrary, confirmsActivation else { return }
        clearLibrary()
        raised = nil
        selectionRevision += 1
        activating = item.id
        launching = true
        send([DesktopInput(t: "apps", kind: "launch", code: request, msg: item.id, t0: selectionRevision)])
    }

    func showWindows(_ app: DesktopApp, pinned: Bool = false) {
        guard available(app, pinned: pinned) else { return }
        expanded = true
        dismissPreview()
        preview = app
        loading = true
        revision += 1
        previewRequest = livePreviews ? revision : nil
        send([DesktopInput(t: "appWindows", kind: "list", msg: app.bundle, t0: previewRequest)])
    }

    func watch(_ ids: [Int], request: Int?) {
        guard let previewRequest, previewRequest == request, let bundle = preview?.bundle, !loading, !failed else { return }
        let visible = Set(ids)
        let targets = windows.filter { !$0.minimized && visible.contains($0.id) }.map(\.id)
        let next = Set(targets)
        guard next != watching else { return }
        watching = next
        pictures = pictures.filter { next.contains($0.key) }
        send([DesktopInput(t: "appWindows", kind: "watch", msg: bundle, t0: previewRequest, windowIDs: targets)])
    }

    func dismissPreview() {
        if preview != nil { send([.endPreviews]) }
        clearPreview()
    }

    private func clearPreview() {
        preview = nil
        previewRequest = nil
        watching = []
        windowFailure = nil
        windows = []
        pictures = [:]
        frames = [:]
        highlighted = nil
        loading = false
        failed = false
    }

    func moveHere(_ ids: [Int]) {
        guard acceptsTyping, let app = preview, !loading, let first = ids.first,
              ids.count == 1 ? movableIDs.contains(first) : ids == movableIDs else { return }
        let request = beginActivation(app, moving: first)
        highlighted = nil
        loading = true
        revision += 1
        send([DesktopInput(t: "appWindows", kind: "moveHere", code: first, msg: app.bundle, t0: request, windowIDs: ids)])
    }

    func raise(_ id: Int) {
        guard acceptsTyping, !loading, let app = preview, windows.contains(where: { $0.id == id }) else { return }
        raised = (app, id)
        let request = beginActivation(app)
        clearPreview()
        expanded = false
        // Mac 收到 raise 时会终止正在发送的预览。
        send([DesktopInput(t: "appWindows", kind: "raise", code: id, msg: app.bundle, t0: request)])
    }

    func setFrame(_ frame: CGRect, for id: Int) { frames[id] = frame }

    func hover(_ point: CGPoint) {
        highlighted = windows.first { frames[$0.id]?.contains(point) == true }?.id
    }

    func endDrag(_ point: CGPoint) {
        hover(point)
        if let highlighted { raise(highlighted) }
    }

    func timedOut(_ request: Int) {
        guard request == revision, loading, moving == nil else { return }
        loading = false
        failed = true
    }

    private func matchesWindowRequest(_ request: Int?) -> Bool {
        if let request { return request == selectionRevision }
        return !windowReceiptIDs
    }

    private func finishMovement(success: Bool) {
        moving = nil
        activating = nil
        loading = false
        if success {
            clearPreview()
            expanded = false
        } else if preview != nil {
            windowFailure = .move
            failed = true
        } else {
            activationFailed = true
        }
    }

    func accept(_ reply: DesktopAppReply) {
        guard isAvailable else { return }
        switch reply {
        case .installed(let request, let items):
            guard request == libraryRequest, installed == nil else { return }
            var seen = Set<String>()
            installed = items.filter { !$0.bundle.isEmpty && seen.insert($0.bundle).inserted }
        case .icon(let request, let bundle, let data):
            guard request == libraryRequest, requestedIcons.contains(bundle) else { return }
            libraryIcons[bundle] = UIImage(data: data)
        case .activation(let bundle, let request, let success):
            guard moving == nil, activating == bundle, selectionRevision == request else { return }
            activating = nil
            raised = nil
            activationFailed = !success
        case .apps(let items):
            var seen = Set<String>()
            apps = items.filter { !$0.bundle.isEmpty && seen.insert($0.bundle).inserted }
            recent.removeAll { !seen.contains($0) }
            if let front = frontmost {
                recent.removeAll { $0 == front.id }
                recent.insert(front.id, at: 0)
                recent = Array(recent.prefix(3))
            }
            icons = icons.filter { seen.contains($0.key) }
            encodedIcons = encodedIcons.filter { seen.contains($0.key) }
            for app in apps {
                guard let value = app.icon, encodedIcons[app.id] != value,
                      let data = Data(base64Encoded: value), let icon = UIImage(data: data) else { continue }
                icons[app.id] = icon
                encodedIcons[app.id] = value
            }
            if preview == nil { loading = false; failed = false }
        case .windows(let list):
            guard list.bundle == preview?.bundle, list.request == previewRequest else { return }
            loading = false
            failed = list.windows.isEmpty && list.reason?.isEmpty == false
            windows = list.windows
            let ids = Set(windows.map(\.id))
            pictures = pictures.filter { ids.contains($0.key) }
            frames = frames.filter { ids.contains($0.key) }
        case .unavailable(let bundle, let id):
            if bundle == preview?.bundle { pictures[id] = nil }
        case .picture(let bundle, let id, let data):
            guard previewRequest == nil || watching.contains(id) else { return }
            guard bundle == preview?.bundle, windows.contains(where: { $0.id == id }),
                  let image = UIImage(data: data) else { return }
            pictures[id] = image
        case .movement(let bundle, let id, let success, let request):
            guard moving == id, activating == bundle, matchesWindowRequest(request) else { return }
            finishMovement(success: success)
        case .raiseFailed(let bundle, let id, let request):
            guard let raised, raised.id == id, raised.app.bundle == bundle, matchesWindowRequest(request) else { return }
            self.raised = nil
            activating = nil
            expanded = true
            preview = raised.app
            windowFailure = .raise
            failed = true
        }
    }
}
