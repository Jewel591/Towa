import AppKit
import OSLog
import ApplicationServices

/// All coordinates use the same top-left global display space as CGEvent.
struct WindowFitGeometry: Equatable {
    let display: CGRect
    let available: CGRect

    init(display: CGRect, visible: CGRect) {
        self.display = display
        self.available = visible.intersection(display)
    }

    static func global(_ appKitFrame: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: appKitFrame.minX, y: primaryHeight - appKitFrame.maxY,
               width: appKitFrame.width, height: appKitFrame.height)
    }

    func target(canvas: CGSize, scale: WindowContentScale = .standard) -> CGRect? {
        guard canvas.width > 0, canvas.height > 0, !available.isEmpty else { return nil }
        let limit = min(available.width / canvas.width, available.height / canvas.height)
        let factor: CGFloat
        switch scale {
        case .largerText:
            let minimum = max(320 / canvas.width, 240 / canvas.height)
            factor = min(limit, max(minimum, min(limit, 1) * 6 / 7))
        case .standard: factor = min(limit, 1)
        case .moreSpace: factor = min(limit, 8.0 / 7)
        }
        let width = floor(canvas.width * factor), height = floor(canvas.height * factor)
        guard width >= 320, height >= 240 else { return nil }
        return centered(CGSize(width: width, height: height))
    }

    func centered(_ size: CGSize) -> CGRect? {
        guard size.width <= available.width, size.height <= available.height else { return nil }
        return CGRect(x: floor(available.midX - size.width / 2), y: floor(available.midY - size.height / 2),
                      width: size.width, height: size.height)
    }

    func region(_ frame: CGRect) -> CGRect? {
        guard !frame.isEmpty, display.contains(frame) else { return nil }
        return CGRect(x: (frame.minX - display.minX) / display.width,
                      y: (frame.minY - display.minY) / display.height,
                      width: frame.width / display.width, height: frame.height / display.height)
    }
}

/// A manually moved window is no longer managed, even when switching away and back.
struct FittedWindow {
    let original: CGRect
    var applied: CGRect
    var target: CGRect
    var relinquished = false
    var captureID: CGWindowID?
    // 当前目标以外只保留上一个受限目标。命中时仅预测位置，尺寸仍向应用请求原值。
    private var alternate: (target: CGRect, actual: CGSize)?

    init(original: CGRect, applied: CGRect, target: CGRect) {
        self.original = original
        self.applied = applied
        self.target = target
    }

    mutating func request(_ next: CGRect, geometry: WindowFitGeometry) -> CGRect {
        var request = next
        if let alternate, alternate.target == next, let centered = geometry.centered(alternate.actual) {
            request.origin = centered.origin
        }
        alternate = target != .zero && applied.size != target.size ? (target, applied.size) : nil
        target = next
        return request
    }

    mutating func owns(_ current: CGRect) -> Bool {
        if !Self.matches(current, applied) { relinquished = true }
        return !relinquished
    }

    static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 &&
        abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }
}

@MainActor final class WindowFit {
    struct Window {
        let id: AnyHashable
        let read: () -> CGRect?
        let apply: (CGRect) -> Void
        var identify: ((CGRect) -> CGWindowID?)?
    }

    private let focused: () -> Window?
    private let geometry: () -> WindowFitGeometry?
    private var publish: (CGRect?, Bool) -> Void
    var hasLayout: Bool { !managed.isEmpty }

    func captureID(for id: AnyHashable) -> CGWindowID? { managed[id]?.1.captureID }

    func captureID(for element: AXUIElement) -> CGWindowID? {
        captureID(for: WindowIdentity(element: element))
    }
    var hasSelection: Bool { !following && hasLayout }

    func rebind(_ publish: @escaping (CGRect?, Bool) -> Void) {
        self.publish = publish
        published = nil
    }
    private var managed: [AnyHashable: (Window, FittedWindow)] = [:]
    private var canvas: CGSize?
    private var published: CGRect?
    private var following = false
    private var contentScale = WindowContentScale.standard
    private var released = Set<AnyHashable>()

    init(focused: @escaping () -> Window?, geometry: @escaping () -> WindowFitGeometry?,
         publish: @escaping (CGRect?, Bool) -> Void) {
        self.focused = focused
        self.geometry = geometry
        self.publish = publish
    }

    func handle(_ event: DesktopInput) {
        guard event.down == true, let w = event.w, let h = event.h,
              (1...4096).contains(w), (1...4096).contains(h) else { restore(); return }
        let scale = event.windowScale.flatMap(WindowContentScale.init(rawValue:)) ?? .standard
        set(CGSize(width: w, height: h), follow: event.kind == "follow", scale: scale)
    }

    static func message(_ region: CGRect?, enabled: Bool) -> [String: Any] {
        var update: [String: Any] = ["t": "windowRegion", "kind": enabled ? "active" : "off"]
        if let region {
            update["x"] = region.minX
            update["y"] = region.minY
            update["w"] = region.width
            update["h"] = region.height
        }
        return update
    }

    func set(_ size: CGSize?, follow: Bool = false, scale: WindowContentScale = .standard) {
        guard let size else { restore(); return }
        if following && !follow {
            let selected = focused()?.id
            for id in managed.keys where id != selected { releaseWindow(id) }
        }
        following = follow
        contentScale = scale
        canvas = size
        refresh(force: true)
    }

    func refresh(force: Bool = false) {
        guard let canvas else { return }
        var region: CGRect?
        defer {
            if managed.isEmpty && !following { self.canvas = nil }
            if force || published != region {
                published = region
                publish(region, following || !managed.isEmpty)
            }
        }
        // 保留本次会话中其他窗口的实际布局，切回时只核对尺寸和所有权。
        let front = focused()
        guard let geometry = geometry(), let target = geometry.target(canvas: canvas, scale: contentScale),
              let window = front, !released.contains(window.id),
              following || managed.isEmpty || managed[window.id] != nil,
              let current = window.read(), geometry.display.contains(CGPoint(x: current.midX, y: current.midY)) else { return }
        var saved = managed[window.id]?.1 ?? FittedWindow(original: current, applied: current, target: .zero)
        if !saved.owns(current), following {
            released.insert(window.id)
            managed[window.id] = nil
            return
        }
        // #14 D13。程序坞变化可能只移动居中点。沿用上次写入的目标作为比较基准，
        // 不累积微小偏移。最小尺寸受限时，要检查实际窗口是否仍全部可见。
        let roundingOnly = saved.target.size == target.size && FittedWindow.matches(saved.target, target)
            && geometry.available.contains(saved.applied)
        if !saved.relinquished, saved.target != target, !roundingOnly {
            // #14 G07。跟随会把同名窗口移到完全相同的边界。只在首次接管前辨认一次，
            // 窗口号随原有布局一起保留和释放，不保留窗口内容。
            if saved.target == .zero { saved.captureID = window.identify?(current) }
            let request = saved.request(target, geometry: geometry)
            window.apply(request)
            saved.applied = window.read() ?? request
            // 首次遇到尺寸限制或原约束改变时，再按实际尺寸校正一次。
            if (request.origin != target.origin || saved.applied.size != target.size),
               let centered = geometry.centered(saved.applied.size),
               !FittedWindow.matches(saved.applied, centered) {
                window.apply(centered)
                saved.applied = window.read() ?? centered
            }
        }
        managed[window.id] = (window, saved)
        region = geometry.region(saved.relinquished ? current : saved.applied)
    }

    private func releaseWindow(_ id: AnyHashable) {
        guard let (window, saved) = managed.removeValue(forKey: id) else { return }
        guard let now = window.read() else { return }
        guard !saved.relinquished, FittedWindow.matches(now, saved.applied) else {
            released.insert(window.id)
            return
        }
        if !FittedWindow.matches(now, saved.original) { window.apply(saved.original) }
    }

    func restoreMoves(_ moves: WindowMoves) {
        guard moves.hasMoves else { return }
        let moved = managed.keys.filter { moves.contains($0) }
        guard !moved.isEmpty else {
            moves.restore()
            return
        }
        if following {
            for id in moved { releaseWindow(id) }
            moves.restore()
            refresh(force: true)
        } else {
            restore()
            moves.restore()
        }
    }

    func restore() {
        guard canvas != nil else { return }
        canvas = nil
        for id in managed.keys { releaseWindow(id) }
        following = false
        released.removeAll()
        published = nil
        publish(nil, false)
    }
}

private struct WindowIdentity: Hashable {
    let element: AXUIElement
    static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}

extension WindowFit {
    static func screenGeometry(_ bounds: CGRect) -> WindowFitGeometry? {
        let screens = NSScreen.screens
        guard let height = screens.first?.frame.height,
              let screen = screens.first(where: { WindowFitGeometry.global($0.frame, primaryHeight: height) == bounds })
        else { return nil }
        return WindowFitGeometry(display: bounds, visible: WindowFitGeometry.global(screen.visibleFrame, primaryHeight: height))
    }

    static func frame(of item: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(item, kAXSizeAttribute as CFString, &s) == .success,
              let p, let s, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    private static func get(_ item: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        AXUIElementCopyAttributeValue(item, name as CFString, &result)
        return result
    }

    static func frontWindow(onScreen: @escaping (pid_t) -> [CGWindowID: PreviewBinding.Geometry]) -> Window? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        guard let value = get(root, "AXFocusedWindow"), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        guard var window = adjustableWindow(element) else { return nil }
        let pid = app.processIdentifier
        window.identify = { frame in
            let title = get(element, "AXTitle") as? String ?? ""
            return PreviewBinding.uniqueSource(for: .init(title: title, frame: frame), in: onScreen(pid))
        }
        return window
    }

    // #14 D08。定位和改尺寸之间，AppKit 可能重新启用增强辅助功能。
    // 每次写入前核对一次，整组完成后恢复。VoiceOver 启用时完全不碰该属性。
    static func writeFrame(voiceOver: Bool, enhanced: () -> Bool?, setEnhanced: (Bool) -> Bool,
                           size: () -> Void, position: () -> Void) {
        var suspended = false
        func write(_ change: () -> Void) {
            if !voiceOver, enhanced() == true {
                // AppKit 可能返回 notImplemented 却已改变属性。
                suspended = true
                _ = setEnhanced(false)
            }
            change()
        }
        defer {
            if suspended, !setEnhanced(true), enhanced() != true {
                Logger(subsystem: "org.towa.community.Mac", category: "Host").error("Failed to restore enhanced accessibility after window adjustment")
            }
        }
        write(size)
        write(position)
        write(size)
    }

    static func adjustableWindow(_ item: AXUIElement) -> Window? {
        AXUIElementSetMessagingTimeout(item, 0.15)
        guard get(item, "AXSubrole") as? String == "AXStandardWindow" else { return nil }
        for key in ["AXPosition", "AXSize"] {
            var allowed = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(item, key as CFString, &allowed) == .success, allowed.boolValue else { return nil }
        }
        var pid: pid_t = 0
        let app = AXUIElementGetPid(item, &pid) == .success ? AXUIElementCreateApplication(pid) : nil
        if let app { AXUIElementSetMessagingTimeout(app, 0.15) }
        return Window(id: WindowIdentity(element: item), read: {
            guard get(item, "AXFullScreen") as? Bool != true, get(item, "AXMinimized") as? Bool != true else { return nil }
            return frame(of: item)
        }, apply: { frame in
            var size = frame.size, origin = frame.origin
            guard let dims = AXValueCreate(.cgSize, &size), let point = AXValueCreate(.cgPoint, &origin) else { return }
            let attribute = "AXEnhancedUserInterface"
            writeFrame(voiceOver: NSWorkspace.shared.isVoiceOverEnabled, enhanced: {
                app.flatMap { get($0, attribute) as? Bool }
            }, setEnhanced: { enabled in
                guard let app else { return false }
                return AXUIElementSetAttributeValue(app, attribute as CFString, enabled ? kCFBooleanTrue : kCFBooleanFalse) == .success
            }, size: {
                AXUIElementSetAttributeValue(item, "AXSize" as CFString, dims)
            }, position: {
                AXUIElementSetAttributeValue(item, "AXPosition" as CFString, point)
            })
        })
    }
}

/// 断线期间仅保留窗口归属与原位置，不延长认证、输入或采集的生命周期。
@MainActor final class WindowLayoutGrace {
    @MainActor struct Layout {
        let display: DesktopDisplay
        let fit: WindowFit
        let moves: WindowMoves

        func restore() {
            fit.restore()
            moves.restore()
        }
    }

    let owner: Data
    let id: String
    let deadline: ContinuousClock.Instant
    private var layout: Layout?

    init(owner: Data, id: String, layout: Layout, now: ContinuousClock.Instant) {
        self.owner = owner
        self.id = id
        self.deadline = now + ViewerPause.limit
        self.layout = layout
        layout.fit.rebind { _, _ in }
        layout.moves.clearPreview()
    }

    func claim(owner: Data, id: String?, displays: [DesktopDisplay], now: ContinuousClock.Instant) -> Layout? {
        guard let layout else { return nil }
        guard self.owner == owner, self.id == id, now < deadline, displays.contains(layout.display) else {
            restore()
            return nil
        }
        self.layout = nil
        return layout
    }

    func restore() {
        layout?.restore()
        layout = nil
    }
}
