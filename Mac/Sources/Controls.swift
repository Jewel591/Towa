import AppKit
import ApplicationServices

/// 同一会话的 AX 遍历串行执行，结果移交主线程后不再在扫描端持有。
actor NavigationScanner {
    private let read: @Sendable () -> Controls

    init(_ read: @escaping @Sendable () -> Controls) { self.read = read }

    func scan() -> sending Controls? {
        guard !Task.isCancelled else { return nil }
        let result = read()
        return Task.isCancelled ? nil : result
    }
}

struct Controls {
    let window: AXUIElement?
    var items: [NavigationItem] = []
    var buttons: [String: AXUIElement] = [:]
    var reason: NavigationEmptyReason?
    var iconFrames: [String: CGRect] = [:]
    var sidebar: SidebarToggle?
    var app: String?
    /// 侧边栏已折叠，按钮来自上次展开时的记录，当前窗口中没有对应控件。
    var recalled = false

    func matches(_ other: Controls) -> Bool {
        items == other.items && window == other.window && reason == other.reason
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, key as CFString, &value)
        return value
    }

    private static func position(_ element: AXUIElement) -> CGPoint? {
        var p = CGPoint.zero
        guard let value = attribute(element, "AXPosition"), CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cgPoint, &p) else { return nil }
        return p
    }

    // Codex 方形按钮和 Claude 模式切换键居中。Claude 宽行只取文字起点之前的图标栏。
    static func iconFrame(_ button: CGRect, labelX: CGFloat?) -> CGRect? {
        guard (24...48).contains(button.height) else { return nil }
        let center: CGFloat
        if (24...48).contains(button.width), button.width / button.height <= 1.5 {
            center = button.midX
        } else if let labelX, button.width > 60, (32...56).contains(labelX - button.minX) {
            center = (button.minX + labelX) / 2
        } else { return nil }
        let side = min(button.height, button.width, labelX.map { $0 - button.minX } ?? button.width)
        return CGRect(x: center - side / 2, y: button.midY - side / 2, width: side, height: side)
    }

    /// 用网页内容自带的搜索取出全部控件。逐层遍历常在到达目标之前用完数量上限，
    /// 按坐标查询在 Claude 中会返回上一次查询的结果，两者都不可靠。
    private static func search(in window: AXUIElement) -> [(element: AXUIElement, role: String, frame: CGRect)] {
        // Codex 把标题栏按钮排在整个聊天列表之后，上限要容得下列表。
        let query: [String: Any] = ["AXSearchKey": "AXControlSearchKey", "AXDirection": "AXDirectionNext",
                                    "AXResultsLimit": 1000, "AXImmediateDescendantsOnly": false]
        var queue = [window], visited = 0
        var pages: [(element: AXUIElement, frame: CGRect)] = []
        while visited < min(queue.count, 60), !Task.isCancelled {
            let element = queue[visited]
            visited += 1
            if attribute(element, "AXRole") as? String == "AXWebArea" {
                pages.append((element, WindowFit.frame(of: element) ?? .zero))
            } else {
                queue += attribute(element, "AXChildren") as? [AXUIElement] ?? []
            }
        }
        for index in mainPages(pages.map(\.frame)) {
            var found: CFTypeRef?
            AXUIElementCopyParameterizedAttributeValue(pages[index].element, "AXUIElementsForSearchPredicate" as CFString, query as CFDictionary, &found)
            let controls = (found as? [AXUIElement] ?? []).compactMap { control -> (AXUIElement, String, CGRect)? in
                guard let role = attribute(control, "AXRole") as? String, ["AXButton", "AXRadioButton"].contains(role),
                      let frame = WindowFit.frame(of: control), !frame.isEmpty else { return nil }
                return (control, role, frame)
            }
            if !controls.isEmpty { return controls }
        }
        return []
    }

    /// 应用内置浏览器打开的网页也是网页内容，后台标签页同样在内，且可能排在前面。应用自身的界面铺满窗口，面积最大。
    static func mainPages(_ frames: [CGRect]) -> [Int] {
        let areas = frames.map { $0.width * $0.height }
        return areas.indices.filter { areas[$0] == areas.max() }
    }

    private static func label(_ element: AXUIElement, where matches: (String) -> Bool) -> String? {
        ["AXDescription", "AXTitle", "AXHelp"].lazy.compactMap { attribute(element, $0) as? String }.first(where: matches)
    }

    static func scan(_ app: NSRunningApplication? = NSWorkspace.shared.frontmostApplication) -> Controls {
        guard AXIsProcessTrusted() else { return Controls(window: nil, reason: .permission) }
        guard let app, let bundle = app.bundleIdentifier?.lowercased(),
              ["com.openai.codex", "com.anthropic.claudefordesktop"].contains(bundle) else {
            return Controls(window: nil, reason: .unsupportedApp)
        }
        let codex = bundle == "com.openai.codex"
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        guard let focused = attribute(root, "AXFocusedWindow"), CFGetTypeID(focused) == AXUIElementGetTypeID() else { return Controls(window: nil, reason: .noFocusedWindow) }
        let window = focused as! AXUIElement
        guard let area = WindowFit.frame(of: window) else { return Controls(window: window, reason: .noGeometry) }
        let controls = search(in: window)
        // 窗口重排或刚切换时网页内容可能暂时取不到，与「没有可用按钮」分开。
        guard !controls.isEmpty else { return Controls(window: window, reason: .scanLimit) }
        var result = Controls(window: window)
        result.app = bundle
        var found: [(CGRect, NavigationItem, AXUIElement)] = []
        for (element, role, frame) in controls {
            guard !Task.isCancelled else { break }
            let x = frame.minX - area.minX, y = frame.minY - area.minY
            // 右侧面板也有同名按钮，只取左半边标题栏一行内的。
            if result.sidebar == nil, role == "AXButton", frame.midY - area.minY < 50, frame.midX < area.midX,
               let name = label(element, where: SidebarToggle.identify), attribute(element, "AXEnabled") as? Bool != false {
                result.sidebar = SidebarToggle(label: name, frame: frame)
                result.buttons[SidebarToggle.id] = element
                continue
            }
            let tab = !codex && role == "AXRadioButton" && x < 420 && y >= 0 && y < 45
            guard tab || (role == "AXButton" && x >= 0 && x < 50 && y >= 40 && y < 520),
                  attribute(element, "AXEnabled") as? Bool != false,
                  let name = label(element, where: { name in
                      NavigationItem.identify(name, codex: codex).map { tab == ["chat", "code", "cowork"].contains($0) } == true
                  }), let id = NavigationItem.identify(name, codex: codex) else { continue }
            let selected = (attribute(element, "AXARIACurrent") as? String) == "page" ||
                attribute(element, "AXSelected") as? Bool == true ||
                (tab && attribute(element, "AXValue") as? Int == 1)
            found.append((frame, NavigationItem(id: id, label: name, selected: selected), element))
        }
        for (frame, item, button) in found.sorted(by: { ($0.0.minY, $0.0.minX) < ($1.0.minY, $1.0.minX) }) {
            guard result.buttons[item.id] == nil else { continue }
            result.items.append(item)
            result.buttons[item.id] = button
            var labelX: CGFloat?
            if !codex, frame.width > 60, frame.height >= 24,
               let first = (attribute(button, "AXChildren") as? [AXUIElement])?.first {
                labelX = position(first)?.x
            }
            result.iconFrames[item.id] = iconFrame(frame, labelX: labelX)
        }
        if result.items.isEmpty { result.reason = .noMatches }
        return result
    }
}

extension Controls {
    static func selectedText() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        guard let value = attribute(root, "AXFocusedUIElement"),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let field = value as! AXUIElement
        AXUIElementSetMessagingTimeout(field, 0.15)
        guard attribute(field, "AXSubrole") as? String != "AXSecureTextField",
              let text = attribute(field, "AXSelectedText") as? String,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let current = attribute(root, "AXFocusedUIElement"), CFEqual(field, current) else { return nil }
        return text
    }
}

enum SelectionReply: Equatable {
    case text(String), unavailable, oversized

    static func read(allowed: @autoclosure () -> Bool, using selection: () -> String?) -> Self {
        guard allowed(), let value = selection(), allowed(), !value.isEmpty else { return .unavailable }
        guard value.utf8.count <= DesktopInput.textByteLimit else { return .oversized }
        return .text(value)
    }

    func message(id: Int) -> HostMessage {
        switch self {
        case .text(let value): .selection(requestID: id, result: "text", text: value)
        case .unavailable: .selection(requestID: id, result: "unavailable", text: nil)
        case .oversized: .selection(requestID: id, result: "oversized", text: nil)
        }
    }
}

/// 仅保留当前授权期间已经下发的控件和对应版本。
struct NavigationFeed {
    private var current: Controls?
    private var token: UUID?
    private(set) var deferredScan = false
    private(set) var glyphs: [String: Data] = [:]

    mutating func suspend() {
        current = nil
        token = nil
        glyphs = [:]
        deferredScan = false
    }

    func perform(_ press: NavigationPress, fresh: Controls, action: (AXUIElement) -> Bool) -> NavigationResult {
        guard press.token == token, let current, let button = fresh.buttons[press.id] else { return .stale }
        // 侧边栏按钮单独识别，其余导航本轮是否扫描完整不影响它。
        guard press.id == SidebarToggle.id
                ? current.window == fresh.window && current.sidebar?.label == fresh.sidebar?.label
                : current.matches(fresh) else { return .stale }
        return action(button) ? .performed : .failed
    }

    /// 点按的是折叠后保留的按钮时，返回手机当时看到的状态。
    func recalled(_ press: NavigationPress) -> Controls? {
        guard press.token == token, let current, current.recalled,
              current.items.contains(where: { $0.id == press.id }) else { return nil }
        return current
    }

    func unchanged(_ next: Controls) -> Bool {
        current?.matches(next) == true && current?.iconFrames == next.iconFrames && current?.sidebar == next.sidebar
    }

    mutating func publish(_ next: Controls, force: Bool = false, glyphs: [String: Data] = [:], screen: CGRect = .zero) -> NavigationSnapshot? {
        // 窗口重排时辅助功能树可能暂时不完整。仅保留一轮显示，点击始终用新扫描核对。
        if !force, !deferredScan, next.reason == .scanLimit, let current,
           !current.items.isEmpty, let window = current.window, window == next.window {
            deferredScan = true
            return nil
        }
        deferredScan = false
        guard force || !unchanged(next) else { return nil }
        current = next
        self.glyphs = glyphs
        let nextToken = UUID()
        token = nextToken
        var items = next.items
        for index in items.indices { items[index].glyph = glyphs[items[index].id] }
        let sidebar = next.sidebar.flatMap { toggle in
            toggle.frame.portion(of: screen).map { SidebarToggle(label: toggle.label, frame: $0) }
        }
        return NavigationSnapshot(token: nextToken, items: items, reason: next.reason, sidebar: sidebar)
    }
}

enum TextFocus: Equatable, Sendable {
    /// 焦点不在文本框中。
    case none
    /// 文本框露出窗口的部分及所属窗口，全局屏幕坐标。
    case field(CGRect, window: CGRect?)
}

/// 只在焦点进入、离开文本框或文本框移动时通知手机。读取超时沿用上次结果，避免按钮闪烁。
struct TextFocusFeed {
    private var last: CGRect?

    mutating func change(_ next: TextFocus?, in screen: CGRect, access: SharedWindowAccess) -> HostMessage? {
        guard let next, !screen.isEmpty else { return nil }
        var field: CGRect?
        // 与导航和按键使用同一窗口授权。跨屏窗口属于未共享屏幕时，不发送它的焦点。
        if case .field(let frame, let window) = next, access.contains({ window }) { field = frame.portion(of: screen) }
        guard field != last else { return nil }
        last = field
        return .textFocus(field)
    }
}

extension Controls {
    /// 仅读取焦点的角色和位置，不读取内容。密码框也算文本框。应用未及时响应时返回 nil。
    static func textFocus() -> TextFocus? {
        guard AXIsProcessTrusted() else { return nil }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return TextFocus.none }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        var focus: CFTypeRef?
        let found = AXUIElementCopyAttributeValue(root, "AXFocusedUIElement" as CFString, &focus)
        guard found != .cannotComplete else { return nil }
        guard found == .success, let focus, CFGetTypeID(focus) == AXUIElementGetTypeID() else { return TextFocus.none }
        let field = focus as! AXUIElement
        AXUIElementSetMessagingTimeout(field, 0.15)
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, "AXRole" as CFString, &role) != .cannotComplete else { return nil }
        guard textRoles.contains(role as? String ?? ""), var frame = WindowFit.frame(of: field) else { return TextFocus.none }
        // 终端的文本区包含全部回滚内容，远大于窗口，只取露出的部分。
        var owner: CGRect?
        if let window = attribute(field, "AXWindow"), CFGetTypeID(window) == AXUIElementGetTypeID(),
           let visible = WindowFit.frame(of: window as! AXUIElement) {
            owner = visible
            frame = frame.intersection(visible)
        }
        return frame.isEmpty ? TextFocus.none : .field(frame, window: owner)
    }

    private static let textRoles: Set = ["AXTextField", "AXTextArea", "AXComboBox"]

    /// 焦点在按钮、链接等控件上，或位于确认框、存储面板内，此时回车会执行默认操作。读不到焦点的应用按普通输入处理。
    static func confirmsOnReturn(_ app: pid_t) -> Bool {
        let root = AXUIElementCreateApplication(app)
        AXUIElementSetMessagingTimeout(root, 0.15)
        guard let focus = attribute(root, "AXFocusedUIElement"), CFGetTypeID(focus) == AXUIElementGetTypeID() else { return false }
        let element = focus as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.15)
        // 确认框内的文本框自身仍是文本框，要连同所属窗口和表单一起判断。
        let owners = ["AXTopLevelUIElement", "AXWindow"].compactMap { key -> AXUIElement? in
            guard let owner = attribute(element, key), CFGetTypeID(owner) == AXUIElementGetTypeID() else { return nil }
            return (owner as! AXUIElement)
        }
        return confirms(([element] + owners).map {
            (attribute($0, "AXRole") as? String, attribute($0, "AXSubrole") as? String)
        })
    }

    /// 依次为焦点控件及其所属窗口的角色与子角色。
    static func confirms(_ chain: [(role: String?, subrole: String?)]) -> Bool {
        chain.contains { confirms(role: $0.role, subrole: $0.subrole) }
    }

    private static func confirms(role: String?, subrole: String?) -> Bool {
        ["AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXSheet"].contains(role ?? "") ||
            ["AXDialog", "AXSystemDialog"].contains(subrole ?? "")
    }
}

struct CaretTarget: Equatable {
    let pid: pid_t
    let window: AXUIElement
    let field: AXUIElement
}

/// 只在多批按键期间监听焦点。逐批同步查询会让正在处理按键的编辑器超时。
@MainActor private final class DraftFocus {
    private var observer: AXObserver?
    private(set) var changed = false

    init(pid: pid_t) {
        var created: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<DraftFocus>.fromOpaque(context).takeUnretainedValue().changed = true
            }
        }, &created) == .success, let created else { return }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.05)
        let context = Unmanaged.passUnretained(self).toOpaque()
        // 有些应用只提供窗口通知，未提供辅助功能通知时仍核对前台进程。
        for name in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification] {
            AXObserverAddNotification(created, root, name as CFString, context)
        }
        observer = created
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }

    isolated deinit {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }
}

extension Controls {
    @MainActor static func draftFocus(frontmost: @escaping () -> NSRunningApplication?) -> () -> Bool {
        guard let pid = frontmost()?.processIdentifier else { return { false } }
        let focus = DraftFocus(pid: pid)
        return { !focus.changed && frontmost()?.processIdentifier == pid }
    }

    /// 不读取编辑器正文，不修改剪贴板。只向明确支持写入选区的原焦点发送一次。
    static func replaceSelection(_ text: String) -> Bool {
        replaceSelection(text, frontmost: { NSWorkspace.shared.frontmostApplication })
    }

    static func replaceSelection(_ text: String, frontmost: () -> NSRunningApplication?) -> Bool {
        guard let target = caretTarget(nil, frontmost: frontmost) else { return false }
        var writable = DarwinBoolean(false)
        let key = kAXSelectedTextAttribute as CFString
        guard AXUIElementIsAttributeSettable(target.field, key, &writable) == .success,
              writable.boolValue, caretTarget(nil, frontmost: frontmost) == target else { return false }
        return AXUIElementSetAttributeValue(target.field, key, text as CFString) == .success
    }

    /// 仅读取焦点身份、角色和选区范围。密码框及不提供编辑焦点的应用保留普通方向键。
    static func caretTarget(_ bundle: String?) -> CaretTarget? {
        caretTarget(bundle, frontmost: { NSWorkspace.shared.frontmostApplication })
    }

    static func caretTarget(_ bundle: String?, frontmost: () -> NSRunningApplication?) -> CaretTarget? {
        guard let app = frontmost(),
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              bundle == nil || app.bundleIdentifier == bundle else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        guard let window = attribute(root, "AXFocusedWindow"), CFGetTypeID(window) == AXUIElementGetTypeID(),
              let focus = attribute(root, "AXFocusedUIElement"), CFGetTypeID(focus) == AXUIElementGetTypeID() else { return nil }
        let field = focus as! AXUIElement
        AXUIElementSetMessagingTimeout(field, 0.15)
        guard let role = attribute(field, "AXRole") as? String,
              textRoles.contains(role),
              attribute(field, "AXSubrole") as? String != "AXSecureTextField",
              let range = attribute(field, "AXSelectedTextRange"), CFGetTypeID(range) == AXValueGetTypeID(),
              AXValueGetType(range as! AXValue) == .cfRange,
              frontmost()?.processIdentifier == app.processIdentifier,
              let current = attribute(root, "AXFocusedUIElement"), CFEqual(field, current) else { return nil }
        return CaretTarget(pid: app.processIdentifier, window: window as! AXUIElement, field: field)
    }
}

struct CaretBinding<Target: Equatable> {
    private var binding: (id: Int, target: Target)?

    mutating func handle(_ event: DesktopInput, allowed: Bool, focus: (String?) -> Target?,
                         send: (DesktopInput) -> Void) -> String? {
        guard let id = event.t0 else { return nil }
        if event.kind == "end" {
            if binding?.id == id { binding = nil }
            return nil
        }
        if event.kind == "begin" {
            binding = nil
            guard allowed, let target = focus(event.msg) else { return "unavailable" }
            binding = (id, target)
            return "ready"
        }
        guard let active = binding, active.id == id else { return "changed" }
        guard allowed, let kind = event.kind, let unit = CaretUnit(rawValue: kind),
              let count = event.code, (-4...4).contains(count), count != 0,
              let extend = event.down, focus(nil) == active.target else {
            binding = nil
            return "changed"
        }
        let keys = DesktopInput.key(count > 0 ? 79 : 80, mods: unit.modifiers | (extend ? 1 : 0))
        for _ in 0..<abs(count) { keys.forEach(send) }
        return nil
    }
}
