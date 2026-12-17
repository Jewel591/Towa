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
        guard let origin = position(window) else { return Controls(window: window, reason: .noGeometry) }
        var found: [(CGPoint, NavigationItem, AXUIElement)] = []
        var visited = 0
        var limited = false
        func visit(_ element: AXUIElement, depth: Int) {
            guard !Task.isCancelled else { return }
            guard depth < 30, visited < 350 else { limited = true; return }
            visited += 1
            if let p = position(element) {
                let x = p.x - origin.x, y = p.y - origin.y
                guard x < 420, y < 520, x < 55 || y < 45 else { return }
                let role = attribute(element, "AXRole") as? String
                let tab = !codex && role == "AXRadioButton" && y >= 0 && y < 45
                let button = role == "AXButton" && x >= 0 && x < 50 && y >= 40
                if tab || button {
                    guard attribute(element, "AXEnabled") as? Bool != false else { return }
                    for field in ["AXDescription", "AXTitle", "AXHelp"] {
                        guard let label = attribute(element, field) as? String,
                              let id = NavigationItem.identify(label, codex: codex),
                              tab == ["chat", "code", "cowork"].contains(id) else { continue }
                        let selected = (attribute(element, "AXARIACurrent") as? String) == "page" ||
                            attribute(element, "AXSelected") as? Bool == true ||
                            (tab && attribute(element, "AXValue") as? Int == 1)
                        found.append((p, NavigationItem(id: id, label: label, selected: selected), element))
                        break
                    }
                    return
                }
            }
            for child in attribute(element, "AXChildren") as? [AXUIElement] ?? [] {
                visit(child, depth: depth + 1)
            }
        }
        visit(window, depth: 0)
        var result = Controls(window: window)
        for (point, item, button) in found.sorted(by: { ($0.0.y, $0.0.x) < ($1.0.y, $1.0.x) }) {
            guard result.buttons[item.id] == nil else { continue }
            result.items.append(item)
            result.buttons[item.id] = button
            var size = CGSize.zero
            guard let value = attribute(button, "AXSize"), CFGetTypeID(value) == AXValueGetTypeID(),
                  AXValueGetValue(value as! AXValue, .cgSize, &size) else { continue }
            let frame = CGRect(origin: point, size: size)
            var labelX: CGFloat?
            if !codex, size.width > 60, size.height >= 24,
               let first = (attribute(button, "AXChildren") as? [AXUIElement])?.first {
                labelX = position(first)?.x
            }
            result.iconFrames[item.id] = iconFrame(frame, labelX: labelX)
        }
        if result.items.isEmpty { result.reason = limited ? .scanLimit : .noMatches }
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

    func message(id: Int) -> [String: Any] {
        var reply: [String: Any] = ["t": "selection", "t0": id]
        switch self {
        case .text(let value): reply["kind"] = "text"; reply["msg"] = value
        case .unavailable: reply["kind"] = "unavailable"
        case .oversized: reply["kind"] = "oversized"
        }
        return reply
    }
}

/// 仅保留当前授权期间已经下发的控件和对应版本。
struct NavigationFeed {
    private var current: Controls?
    private var token: UUID?
    private(set) var deferredScan = false

    mutating func suspend() {
        current = nil
        token = nil
        deferredScan = false
    }

    func perform(_ press: NavigationPress, fresh: Controls, action: (AXUIElement) -> Bool) -> NavigationResult {
        guard press.token == token, let current, current.matches(fresh),
              let button = fresh.buttons[press.id] else { return .stale }
        return action(button) ? .performed : .failed
    }

    func unchanged(_ next: Controls) -> Bool {
        current?.matches(next) == true && current?.iconFrames == next.iconFrames
    }

    mutating func publish(_ next: Controls, force: Bool = false, glyphs: [String: Data] = [:]) -> NavigationSnapshot? {
        // 窗口重排时辅助功能树可能暂时不完整。仅保留一轮显示，点击始终用新扫描核对。
        if !force, !deferredScan, next.reason == .scanLimit, let current,
           !current.items.isEmpty, let window = current.window, window == next.window {
            deferredScan = true
            return nil
        }
        deferredScan = false
        guard force || !unchanged(next) else { return nil }
        current = next
        let nextToken = UUID()
        token = nextToken
        var items = next.items
        for index in items.indices { items[index].glyph = glyphs[items[index].id] }
        return NavigationSnapshot(token: nextToken, items: items, reason: next.reason)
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
              ["AXTextField", "AXTextArea", "AXComboBox"].contains(role),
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
