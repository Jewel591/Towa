import AppKit
import ScreenCaptureKit

/// 列表顺序与最近使用顺序分开。前台变化仅发送元数据，新进程补发图标。
struct RunningApps {
    struct Entry: Equatable {
        let bundle: String
        let name: String
        let pid: pid_t
        let front: Bool
    }

    private(set) var previous: [Entry]?
    struct Update {
        let entries: [Entry]
        let needsIcon: Set<String>
    }

    mutating func update(_ running: [Entry], requested: Bool, full: Bool) -> Update? {
        var entries = [Entry]()
        var positions = [String: Int]()
        for app in running where !app.bundle.isEmpty {
            if let index = positions[app.bundle] {
                if app.front { entries[index] = app }
            } else {
                positions[app.bundle] = entries.count
                entries.append(app)
            }
        }
        guard requested || previous != entries else { return nil }
        let last = Dictionary(uniqueKeysWithValues: (previous ?? []).map { ($0.bundle, $0.pid) })
        previous = entries
        return Update(entries: entries, needsIcon: Set(entries.compactMap {
            full || last[$0.bundle] != $0.pid ? $0.bundle : nil
        }))
    }
}

enum WorkspaceReceipt {
    static func activation(for event: DesktopInput, success: Bool) -> DesktopAppReply? {
        guard let request = event.t0, let bundle = event.msg else { return nil }
        return .activation(bundle, request, success)
    }

    static func message(for event: DesktopInput, success: Bool) -> DesktopAppReply? {
        if event.t == "apps", event.kind == "activate" || event.kind == "launch" {
            return activation(for: event, success: success)
        }
        guard event.t == "appWindows", let id = event.code, let bundle = event.msg else { return nil }
        switch event.kind {
        case "moveHere": return .movement(bundle, id, success, request: event.t0)
        case "raise" where !success: return .raiseFailed(bundle, id, request: event.t0)
        default: return nil
        }
    }
}

@MainActor enum ActivationCheck {
    /// activate() 只代表请求已经发出。等系统确认实际焦点，超时后不重放按键。
    static func confirm(matches: () -> Bool, recover: () -> Void = {}, pause: () async throws -> Void) async -> Bool {
        for tick in 0..<16 {
            if matches() { return true }
            if tick == 3 { recover() }
            do { try await pause() } catch { return false }
        }
        return matches()
    }
}

/// 同一进程内以标题和逻辑坐标做双向唯一匹配。首次绑定后不允许把卡片转给另一个窗口。
struct PreviewBinding {
    struct Geometry {
        let title: String
        let frame: CGRect

        func coincides(_ other: Self) -> Bool {
            abs(frame.minX - other.frame.minX) <= 1 && abs(frame.minY - other.frame.minY) <= 1 &&
            abs(frame.width - other.frame.width) <= 1 && abs(frame.height - other.frame.height) <= 1
        }
    }

    private var pinned: [Int: CGWindowID] = [:]

    static func uniqueSource(for row: Geometry, in sources: [CGWindowID: Geometry]) -> CGWindowID? {
        let matches = sources.filter { $0.value.title == row.title && row.coincides($0.value) }
        return matches.count == 1 ? matches.first?.key : nil
    }

    mutating func restore(_ id: Int, captureID: CGWindowID) {
        guard !pinned.values.contains(captureID) else { return }
        pinned[id] = captureID
    }

    /// 已有预览时核对同一窗口号。尚未收到预览时，焦点之外还须有唯一的同进程在屏窗口。
    func visible(_ id: Int, target: Geometry, onScreen: [CGWindowID: Geometry]) -> Bool {
        if let key = pinned[id] { return onScreen[key]?.coincides(target) == true }
        let candidates = onScreen.values.filter { target.coincides($0) }
        if let only = candidates.first, candidates.count == 1 {
            return target.title.isEmpty || only.title.isEmpty || only.title == target.title
        }
        return !target.title.isEmpty && candidates.filter { $0.title == target.title }.count == 1
    }

    static func onScreen(pid: pid_t) -> [CGWindowID: Geometry] {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        var result: [CGWindowID: Geometry] = [:]
        for row in info as? [[String: Any]] ?? [] {
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let raw = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: raw as CFDictionary), !frame.isEmpty else { continue }
            result[id] = .init(title: row[kCGWindowName as String] as? String ?? "", frame: frame)
        }
        return result
    }

    func needsMatching(_ ids: Set<Int>) -> Bool { ids.contains { pinned[$0] == nil } }

    mutating func resolve(_ id: Int, rows: [Int: Geometry], sources: [CGWindowID: Geometry]) -> CGWindowID? {
        guard let row = rows[id] else { return nil }
        if let previous = pinned[id] {
            guard let source = sources[previous], row.coincides(source) else { return nil }
            return previous
        }
        guard let key = Self.uniqueSource(for: row, in: sources), let source = sources[key],
              !pinned.values.contains(key),
              !rows.contains(where: { $0.key != id && $0.value.title == source.title && source.coincides($0.value) })
        else { return nil }
        pinned[id] = key
        return key
    }
}

@MainActor enum PreviewLoop {
    static func run(live: Bool, pause: (Int) async throws -> Void, refresh: () async -> Bool) async {
        do {
            if live { try await pause(100) }
            while !Task.isCancelled {
                guard await refresh(), live, !Task.isCancelled else { return }
                try await pause(700)
            }
        } catch { return }
    }
}

@MainActor final class Workspace {
    private let library: ApplicationLibrary?
    private var index = ApplicationIndex()
    private var libraryTask: Task<Void, Never>?
    private var launchTask: Task<Void, Never>?
    private let link: HostLink
    private let onScreen: (pid_t) -> [CGWindowID: PreviewBinding.Geometry]
    private let scanner: NavigationScanner
    private let glyphs: ([String: CGRect]) async -> [String: Data]
    private var navigationTask: Task<Void, Never>?
    private let textFocus: @Sendable () -> TextFocus?
    private var textFocusTask: Task<Void, Never>?
    private var textFocusFeed = TextFocusFeed()
    private let allowed: () -> Bool
    private let refreshLayout: () -> Void
    private let follow: (UInt32) -> Void
    var catalog: DisplayCatalog?
    var windowAccess = SharedWindowAccess()
    func permitsFocusedWindow() -> Bool {
        windowAccess.contains { focusedWindow().flatMap(WindowFit.frame(of:)) }
    }
    weak var windowFit: WindowFit?
    let moves: WindowMoves
    private var navigation = NavigationFeed()
    private let memory: NavigationMemory
    private var recalledPress: Task<Void, Never>?
    private var roster = RunningApps()
    private var dock = DockOrder()
    private var dockItems: [String] = []
    private var windows: [Int: (String, AXUIElement)] = [:]
    private var preview: Task<Void, Never>?
    private var previewRequest: Int?
    private var previewPID: pid_t?
    private var binding = PreviewBinding()
    private var watched = Set<Int>()
    private var sentPictures = [Int: Data]()
    private var nextID = 0
    private var voiceWindow: AXUIElement?
    private var voiceStop: Task<Void, Never>?
    private let record: (String) -> Void

    init(link: HostLink, library: ApplicationLibrary?, scan: @escaping @Sendable () -> Controls,
         textFocus: @escaping @Sendable () -> TextFocus? = { nil },
         glyphs: @escaping ([String: CGRect]) async -> [String: Data] = { _ in [:] }, memory: NavigationMemory = NavigationMemory(),
         onScreen: @escaping (pid_t) -> [CGWindowID: PreviewBinding.Geometry], allowed: @escaping () -> Bool, record: @escaping (String) -> Void, moves: WindowMoves,
         refreshLayout: @escaping () -> Void, follow: @escaping (UInt32) -> Void) {
        self.moves = moves
        self.refreshLayout = refreshLayout
        self.follow = follow
        self.library = library
        self.link = link
        scanner = NavigationScanner(scan)
        self.textFocus = textFocus
        self.glyphs = glyphs
        self.memory = memory
        self.onScreen = onScreen
        self.allowed = allowed
        self.record = record
    }

    /// 辅助功能查询可能等待前台应用，放在主线程之外，上一次未返回时不重复发起。
    func refreshTextFocus() {
        guard textFocusTask == nil else { return }
        textFocusTask = Task { [weak self, textFocus] in
            let next = await Task.detached { textFocus() }.value
            guard let self else { return }
            textFocusTask = nil
            guard allowed(), link.authorized, let screen = catalog?.current?.bounds,
                  let message = textFocusFeed.change(next, in: screen, access: windowAccess) else { return }
            record("text focus \(message == .textFocus(nil) ? "off" : "on")")
            link.control(message)
        }
    }

    private func cancelScan() {
        navigationTask?.cancel()
        navigationTask = nil
    }

    func suspendNavigation() {
        cancelScan()
        recalledPress?.cancel()
        navigation.suspend()
        record("navigation suspended")
    }

    func refreshNavigation(force: Bool = false) {
        // 点按折叠的按钮时侧边栏会短暂展开，完成后再刷新。
        guard recalledPress == nil, force || navigationTask == nil else { return }
        cancelScan()
        navigationTask = Task { [weak self, scanner] in
            guard let scanned = await scanner.scan(), !Task.isCancelled, let self else { return }
            let result = memory.recall(scanned)
            // 与已发布的状态一致才记录，避免记下侧边栏动画途中的部分按钮。
            if navigation.unchanged(result) { memory.remember(result, glyphs: navigation.glyphs) }
            var verified = false
            var icons = result.recalled ? memory.glyphs(for: result) : [:]
            if allowed(), link.authorized, !result.iconFrames.isEmpty, force || !navigation.unchanged(result) {
                // 等待前台窗口绘制，避免用切换前缓存的画面。未变化的轮询不读取像素。
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let fresh = await scanner.scan(), !Task.isCancelled else { return }
                guard fresh.matches(result), fresh.iconFrames == result.iconFrames else {
                    navigationTask = nil
                    return
                }
                verified = true
                if allowed(), link.authorized { icons = await glyphs(result.iconFrames) }
                guard !Task.isCancelled else { return }
            }
            navigationTask = nil
            guard allowed(), link.authorized else { return }
            publishNavigation(result, force: force, glyphs: icons)
            // 两次扫描一致的按钮发布后立即记录，用户随即折叠侧边栏也能保留。
            if verified, navigation.unchanged(result) { memory.remember(result, glyphs: icons) }
        }
    }

    private func publishNavigation(_ result: Controls, force: Bool, glyphs: [String: Data]) {
        let permitted = windowAccess.contains { result.window.flatMap(WindowFit.frame(of:)) }
        let visible = permitted ? result : Controls(window: nil, reason: .unsupportedApp)
        guard let state = navigation.publish(visible, force: force, glyphs: permitted ? glyphs : [:],
                                             screen: catalog?.current?.bounds ?? .zero) else {
            if navigation.deferredScan { record("navigation scanLimit deferred") }
            return
        }
        guard let data = try? JSONEncoder().encode(state) else { return }
        link.control(.navigation(kind: "list", payload: String(decoding: data, as: UTF8.self), requestID: nil))
        record("navigation count=\(state.items.count) glyphs=\(glyphs.count) state=\(state.reason?.rawValue ?? "available") sidebar=\(state.sidebar != nil)")
    }

    private func reply(_ result: NavigationResult, to requestID: Int?) {
        record("navigation press=\(result.rawValue)")
        if let requestID { link.control(.navigation(kind: result.rawValue, payload: nil, requestID: requestID)) }
    }

    /// 展开与恢复需要等待应用重排，放在独立任务中，不阻塞后续输入。
    private func pressRecalled(_ id: String, in shown: Controls, requestID: Int?) {
        let previous = recalledPress
        let task = Task { [weak self, scanner] in
            await previous?.value
            guard let self else { return }
            guard !Task.isCancelled, allowed(), link.authorized, permitsFocusedWindow() else { return reply(.unavailable, to: requestID) }
            let settled = await RecalledPress(id: id, window: shown.window, scan: { await scanner.scan() }, press: { [weak self] button in
                guard let self, allowed(), link.authorized, let window = shown.window, focusedWindow() == window else { return false }
                return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            }, pause: { try await Task.sleep(for: .milliseconds(100)) }, report: { [weak self] in self?.reply($0, to: requestID) }).run()
            if let settled { memory.remember(settled) }
        }
        recalledPress = task
        Task { [weak self] in
            await task.value
            guard let self, recalledPress == task else { return }
            recalledPress = nil
            refreshNavigation(force: true)
        }
    }

    private func activate(_ app: NSRunningApplication, target: (id: Int, window: AXUIElement)? = nil) async -> Bool {
        let window = target?.window
        func valid() -> Bool { !Task.isCancelled && link.authorized && allowed() && !app.isTerminated }
        func front() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier }
        func raiseWindow() {
            guard let window else { return }
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        guard valid(), window.map({ w in windowAccess.contains { WindowFit.frame(of: w) } }) != false else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        if app.isHidden { app.unhide() }
        // 主机常驻后台，普通 activate 请求可能被系统忽略。通过已授权的辅助功能直接指定前台进程。
        let status = front() ? AXError.success :
            AXUIElementSetAttributeValue(root, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        raiseWindow()
        var fallback = false
        let success = await ActivationCheck.confirm(matches: {
            guard valid(), front() else { return false }
            guard permitsFocusedWindow() else { return false }
            guard let target else { return true }
            guard focusedWindow() == target.window, value(target.window, "AXMinimized") as? Bool != true,
                  let frame = WindowFit.frame(of: target.window), windowAccess.allowedOwner(of: frame) != nil else { return false }
            let title = value(target.window, "AXTitle") as? String ?? ""
            return binding.visible(target.id, target: .init(title: title, frame: frame),
                                   onScreen: onScreen(app.processIdentifier))
        }, recover: {
            guard valid() else { return }
            fallback = true
            if !front(), let url = app.bundleURL {
                // 仅使用本机进程的应用地址。异步请求，原有焦点确认期限不变。
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                config.createsNewApplicationInstance = false
                NSWorkspace.shared.openApplication(at: url, configuration: config, completionHandler: nil)
            }
            raiseWindow()
        }, pause: {
            guard valid() else { throw LinkError.closed }
            try await Task.sleep(for: .milliseconds(50))
        })
        // #14 G04。应用、启动、提起和移窗共用此处。先更新取景再发激活回执，
        // 避免手机继续使用上个窗口的触控坐标，直到下一次周期检查。
        if success && valid() { refreshLayout() }
        record("activation window=\(window != nil) ax=\(status.rawValue) fallback=\(fallback) confirmed=\(success)")
        return success
    }

    private func reportActivation(_ event: DesktopInput, success: Bool) {
        guard link.authorized, allowed(), let receipt = WorkspaceReceipt.activation(for: event, success: success) else { return }
        refreshApps(requested: true)
        link.control(.app(receipt))
    }

    private func closeLibrary() {
        libraryTask?.cancel()
        libraryTask = nil
        index = ApplicationIndex()
    }

    private func listInstalled(_ request: Int) {
        guard let library else { return }
        closeLibrary()
        libraryTask = Task { [weak self] in
            let entries = await library.scan()
            guard !Task.isCancelled, let self, allowed(), link.authorized else { return }
            link.control(.app(.installed(request, index.replace(entries, request: request))))
        }
    }

    private func launch(_ event: DesktopInput) {
        guard let library, let bundle = event.msg, let request = event.code, event.t0 != nil,
              let entry = index.resolve(bundle, request: request) else {
            reportActivation(event, success: false)
            return
        }
        closeLibrary()
        // 冷启动不会阻塞心跳、停止共享或其他控制消息。
        launchTask?.cancel()
        launchTask = Task { [weak self] in
            guard let self, !Task.isCancelled, allowed(), link.authorized else { return }
            let target: NSRunningApplication?
            if let running = application(bundle) {
                target = running
            } else {
                target = try? await library.open(entry)
            }
            guard !Task.isCancelled, allowed(), link.authorized else { return }
            guard let target, target.bundleIdentifier == bundle else {
                reportActivation(event, success: false)
                return
            }
            let success = await activate(target)
            if !Task.isCancelled { reportActivation(event, success: success) }
        }
    }

    /// 应用、窗口、导航与旧版启动台消息。回执沿用原记录，按原字段回复手机。
    func perform(_ message: ViewerMessage, record event: DesktopInput) async {
        switch message {
        case .apps(let request): await performApps(request, record: event)
        case .appWindows(let request): await performWindows(request, record: event)
        case .navigation(let kind, let payload, let requestID) where kind == "press":
            guard let data = payload?.data(using: .utf8), let press = try? JSONDecoder().decode(NavigationPress.self, from: data) else { return }
            cancelScan()
            if let shown = navigation.recalled(press) {
                pressRecalled(press.id, in: shown, requestID: requestID)
                return
            }
            guard let fresh = await scanner.scan(), link.authorized else { return }
            let result: NavigationResult
            if allowed() && permitsFocusedWindow() {
                result = navigation.perform(press, fresh: fresh) { button in
                    guard let expected = fresh.window, focusedWindow() == expected else { return false }
                    return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
                }
            } else {
                result = .unavailable
            }
            reply(result, to: requestID)
            if result != .unavailable { refreshNavigation(force: result != .performed) }
        case .media(let kind) where kind == "weTypeSettings":
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: WeTypeVoice.bundle) else { return }
            _ = try? await NSWorkspace.shared.openApplication(at: app.appending(path: "Contents/MacOS/WeTypeSettings.app"),
                                                              configuration: NSWorkspace.OpenConfiguration())
        case .media(let kind) where kind == "launchpad":
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
        default: break
        }
    }

    private func performApps(_ request: ViewerMessage.AppsRequest, record event: DesktopInput) async {
        switch request.kind {
        case "installed":
            if let id = request.requestID { listInstalled(id) }
        case "dismiss": closeLibrary()
        case "icon":
            guard let id = request.requestID, let bundle = request.bundle,
                  let entry = index.resolve(bundle, request: id), let library,
                  let image = icon(library.icon(entry.url)) else { return }
            link.control(.app(.icon(id, bundle, image)))
        case "launch": launch(event)
        case "list": refreshApps(requested: true, full: request.bundle != "cached")
        case "activate":
            guard let app = application(request.bundle) else { reportActivation(event, success: false); return }
            let confirmed = await activate(app)
            reportActivation(event, success: confirmed)
        default: break
        }
    }

    private func performWindows(_ request: ViewerMessage.AppWindowsRequest, record event: DesktopInput) async {
        switch request.kind {
        case "list": listWindows(request.bundle ?? "", request: request.requestID)
        case "watch":
            guard let id = request.requestID, let ids = request.windowIDs, let bundle = request.bundle,
                  windows.values.first?.0 == bundle else { return }
            watch(ids, bundle: bundle, request: id)
        case "done": stop()
        case "moveHere":
            guard let id = request.windowID, let bundle = request.bundle else { return }
            defer { stop() }
            var success = false
            if let catalog, event.generation == catalog.generation,
               let ids = request.windowIDs, ids.first == id, let app = application(bundle),
               let (owner, window) = windows[id], owner == bundle,
               moves.move(ids: ids, bundle: bundle, catalog: catalog) {
                success = await activate(app, target: (id, window))
            }
            if success { refreshApps(requested: true) }
            if let receipt = WorkspaceReceipt.message(for: event, success: success) { link.control(.app(receipt)) }
        case "raise":
            guard let id = request.windowID, let bundle = request.bundle else { return }
            defer { stop() }
            if let (owner, window) = windows[id], owner == bundle, let app = application(bundle) {
                if await activate(app, target: (id, window)) {
                    reportActivation(event, success: true)
                    if let frame = WindowFit.frame(of: window), let catalog,
                       let id = windowAccess.allowedOwner(of: frame), id != catalog.selected { follow(id) }
                    return
                }
            }
            if let receipt = WorkspaceReceipt.message(for: event, success: false) { link.control(.app(receipt)) }
        default: break
        }
    }

    private func focusedWindow() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        guard let window = value(root, "AXFocusedWindow"), CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return (window as! AXUIElement)
    }

    /// 正文即将写入或回车即将按下时的前台窗口。
    func returnTarget() -> ReturnTarget {
        var target = ReturnTarget(app: NSWorkspace.shared.frontmostApplication?.processIdentifier, window: focusedWindow())
        target.confirms = target.app.map(Controls.confirmsOnReturn) ?? false
        return target
    }

    func beginVoiceDictation(id: Int) {
        voiceStop?.cancel()
        let window = focusedWindow()
        let status = window.map { pressDictation(in: $0) } ?? "noMenuItem"
        if status == "started" { voiceWindow = window }
        link.control(.dictation(requestID: id, state: status))
    }

    func endVoiceDictation() {
        guard let window = voiceWindow else { return }
        voiceWindow = nil
        // Menu state may trail the start request. Never synthesize Escape into another editor.
        guard focusedWindow() == window else { return }
        if pressDictation(in: window, stopping: true) == "stopped" { return }
        voiceStop = Task { [weak self] in
            for _ in 0..<4 {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                guard let self, self.focusedWindow() == window else { return }
                if self.pressDictation(in: window, stopping: true) == "stopped" { return }
            }
        }
    }

    private func pressDictation(in window: AXUIElement, stopping: Bool = false) -> String {
        guard let item = menuItem(stopping: stopping) else { return "noMenuItem" }
        guard focusedWindow() == window else { return "focusChanged" }
        guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { return "notAllowed" }
        return stopping ? "stopped" : "started"
    }

    private func menuItem(stopping: Bool) -> AXUIElement? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        guard let bar = value(root, "AXMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
        for entry in children(bar as! AXUIElement) {
            guard let title = value(entry, "AXTitle") as? String, ["编辑", "編輯", "Edit"].contains(title) else { continue }
            for menu in children(entry) {
                for item in children(menu) {
                    guard let name = value(item, "AXTitle") as? String,
                          DictationMenu.matches(name, stopping: stopping),
                          value(item, "AXEnabled") as? Bool != false else { continue }
                    return item
                }
            }
        }
        return nil
    }

    private func children(_ item: AXUIElement) -> [AXUIElement] {
        value(item, "AXChildren") as? [AXUIElement] ?? []
    }

    private func value(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
        var field: CFTypeRef?
        AXUIElementCopyAttributeValue(item, key as CFString, &field)
        return field
    }

    private var applications: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }
    }

    private func application(_ bundle: String?) -> NSRunningApplication? {
        guard let bundle else { return nil }
        return applications.first { $0.bundleIdentifier == bundle }
    }

    private func icon(_ image: NSImage) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 72,
            pixelsHigh: 72, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        image.draw(in: CGRect(x: 0, y: 0, width: 72, height: 72))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    func refreshApps(requested: Bool = false, full: Bool = false) {
        guard requested || roster.previous != nil else { return }
        let running = applications
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let entries = running.compactMap { app -> RunningApps.Entry? in
            guard let id = app.bundleIdentifier else { return nil }
            return .init(bundle: id, name: app.localizedName ?? id, pid: app.processIdentifier,
                         front: app.processIdentifier == front)
        }
        // 轮询时只在应用增减后重读 Dock。手机展开应用栏会主动请求，此时取最新排列。
        if requested || Set(entries.map(\.bundle)) != Set((roster.previous ?? []).map(\.bundle)) {
            dockItems = dock.read() ?? dockItems
        }
        let ordered = DockOrder.sort(entries, by: dockItems)
        guard let update = roster.update(ordered, requested: requested, full: full) else { return }
        let rows = update.entries.map { entry -> DesktopApp in
            var image: String?
            if update.needsIcon.contains(entry.bundle), let app = running.first(where: { $0.processIdentifier == entry.pid }) {
                image = app.icon.flatMap(icon)?.base64EncodedString()
            }
            return DesktopApp(bundle: entry.bundle, name: entry.name, icon: image, front: entry.front)
        }
        link.control(.app(.apps(rows)))
    }

    private func listWindows(_ bundle: String, request: Int?) {
        stop()
        var rows: [DesktopWindow] = []
        defer { link.control(.app(.windows(.init(bundle: bundle, windows: rows, request: request)))) }
        guard let app = application(bundle), AXIsProcessTrusted() else {
            return
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        let focused = value(root, "AXFocusedWindow")
        previewPID = app.processIdentifier
        previewRequest = request
        for window in value(root, "AXWindows") as? [AXUIElement] ?? [] {
            let frame = WindowFit.frame(of: window)
            let owner = frame.flatMap(windowAccess.allowedOwner(of:))
            guard owner != nil || (frame == nil && windowAccess.unrestricted) else { continue }
            let title = value(window, "AXTitle") as? String ?? ""
            nextID += 1
            windows[nextID] = (bundle, window)
            // 新请求仍分配新行号。绑定只提供候选，取图和提起仍检查进程、窗口号与当前边界。
            if let captureID = windowFit?.captureID(for: window) {
                binding.restore(nextID, captureID: captureID)
            }
            let minimized = value(window, "AXMinimized") as? Bool == true
            let fullScreen = value(window, "AXFullScreen") as? Bool == true
            var movable = false
            if !minimized, !fullScreen, let catalog, let owner, owner != catalog.selected,
               let adjustable = WindowFit.adjustableWindow(window) {
                movable = moves.offer(adjustable, id: nextID, bundle: bundle, catalog: catalog)
            }
            rows.append(DesktopWindow(id: nextID, title: title, minimized: minimized,
                                      elsewhere: owner != nil && owner != catalog?.selected,
                                      front: focused.map { CFEqual($0, window) } ?? false,
                                      movable: movable, fullScreen: fullScreen))
        }
        if request == nil { watch(Array(windows.keys), bundle: bundle, request: nil) }
    }

    private func watch(_ ids: [Int], bundle: String, request: Int?) {
        guard request == previewRequest, let pid = previewPID else { return }
        let wanted = Set(ids.filter { windows[$0]?.0 == bundle })
        guard wanted != watched else { return }
        preview?.cancel()
        watched = wanted
        sentPictures = sentPictures.filter { wanted.contains($0.key) }
        guard !wanted.isEmpty else { return }
        preview = Task { [weak self] in
            await PreviewLoop.run(live: request != nil, pause: { try await Task.sleep(for: .milliseconds($0)) }) {
                guard self?.allowed() == true else { return false }
                let running = self?.application(bundle)?.processIdentifier == pid
                let content = running ? try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) : nil
                guard !Task.isCancelled, self?.allowed() == true else { return false }
                await self?.refreshPictures(content?.windows ?? [], pid: pid, bundle: bundle)
                return running
            }
        }
    }

    private func refreshPictures(_ visible: [SCWindow], pid: pid_t, bundle: String) async {
        var sources = [CGWindowID: PreviewBinding.Geometry]()
        var captures = [CGWindowID: SCWindow]()
        for window in visible where window.owningApplication?.processID == pid && window.windowLayer == 0 {
            guard !window.frame.isEmpty, windowAccess.permitsPreview(of: window.frame) else { continue }
            sources[window.windowID] = .init(title: window.title ?? "", frame: window.frame)
            captures[window.windowID] = window
        }
        var rows = [Int: PreviewBinding.Geometry]()
        let matching = binding.needsMatching(watched)
        for (id, (_, item)) in windows where matching || watched.contains(id) {
            guard let frame = WindowFit.frame(of: item), windowAccess.permitsPreview(of: frame),
                  value(item, "AXMinimized") as? Bool != true else { continue }
            rows[id] = .init(title: matching ? value(item, "AXTitle") as? String ?? "" : "", frame: frame)
        }
        for id in watched.sorted() {
            guard !Task.isCancelled, allowed() else { return }
            var picture: Data?
            if let key = binding.resolve(id, rows: rows, sources: sources), let window = captures[key] {
                let config = SCStreamConfiguration()
                let scale = min(480 / window.frame.width, 720 / window.frame.height)
                config.width = max(1, Int(window.frame.width * scale))
                config.height = max(1, Int(window.frame.height * scale))
                config.showsCursor = false
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                guard !Task.isCancelled, allowed() else { return }
                if let image, let item = windows[id]?.1, let frame = WindowFit.frame(of: item),
                   windowAccess.permitsPreview(of: frame), value(item, "AXMinimized") as? Bool != true {
                    picture = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.72])
                }
            }
            guard sentPictures[id] != picture else { continue }
            sentPictures[id] = picture
            await link.sendPreview(.app(picture.map { .picture(bundle, id, $0) } ?? .unavailable(bundle, id)))
        }
    }

    func stop() {
        cancelScan()
        recalledPress?.cancel()
        closeLibrary()
        launchTask?.cancel()
        launchTask = nil
        preview?.cancel()
        preview = nil
        previewPID = nil
        previewRequest = nil
        watched.removeAll()
        sentPictures.removeAll()
        binding = PreviewBinding()
        windows.removeAll()
        moves.clearPreview()
    }

    /// 应用、窗口、窗口适配与导航消息。返回 true 表示窗口移动记录可能变化，协调者需要重新声明能力。
    func receive(_ message: ViewerMessage, _ turn: ViewerTurn, allowsOtherDisplays: Bool) async -> Bool {
        switch message {
        case .restoreWindows:
            guard turn.interactive, turn.identified, moves.hasMoves else { return false }
            windowFit?.restoreMoves(moves)
            return true
        case .apps, .appWindows:
            let moving = if case .appWindows(let request) = message { request.kind == "moveHere" } else { false }
            // 显示器或权限变化时，仍需结束手机上已发出的操作，不刷新应用或窗口列表。
            guard turn.interactive, !moving || (turn.identified && allowsOtherDisplays) else {
                if let receipt = WorkspaceReceipt.message(for: turn.event, success: false) { link.control(.app(receipt)) }
                return false
            }
            await perform(message, record: turn.event)
            return moving
        case .fitWindow:
            if turn.interactive { windowFit?.handle(turn.event) }
        case .navigation(_, _, let requestID) where !turn.interactive:
            if let request = requestID {
                link.control(.navigation(kind: NavigationResult.unavailable.rawValue, payload: nil, requestID: request))
                record("navigation press=unavailable")
            }
        case .navigation, .media:
            if turn.interactive { await perform(message, record: turn.event) }
        default:
            break
        }
        return false
    }
}

enum DictationMenu {
    static func matches(_ name: String, stopping: Bool) -> Bool {
        let labels = stopping ? ["停止听写", "结束听写", "停止聽寫", "結束聽寫", "Stop Dictation", "End Dictation"]
                              : ["开始听写", "開始聽寫", "Start Dictation"]
        return labels.contains { name == $0 || name == $0 + "…" || name == $0 + "..." }
    }
}
