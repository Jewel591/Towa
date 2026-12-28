import AppKit
import ScreenCaptureKit
import VideoToolbox

/// 枚举结果与创建采集流共用同一次系统快照，避免显示器变化时按旧索引打开新屏。
@MainActor struct HostScreens {
    struct Callbacks {
        let firstBuffer: @Sendable () -> Void
        let output: HEVCEncoder.Output
        let fail: @Sendable (LinkLifetime.Reason) -> Void

        // 首次创建硬件编码器可能耗时数百毫秒。保持按需创建，让主线程仍可停止共享。
        @concurrent func makeEncoder(
            mode: VideoMode,
            prepare: @escaping @Sendable (VideoMode, HEVCEncoder.Profile) -> VTCompressionSession? = { HEVCEncoder.prepareSession($0, $1) }
        ) async throws -> HEVCEncoder {
            try HEVCEncoder(mode: mode, prepare: prepare, output: output, fail: { fail(.encodingFailed) })
        }

        init(clock: @escaping @Sendable () -> ContinuousClock.Instant,
             firstBuffer: @escaping @MainActor @Sendable (ContinuousClock.Instant) -> Void,
             output: @escaping @MainActor @Sendable (ContinuousClock.Instant, [Data], @escaping @Sendable () -> Void) -> Void,
             fail: @escaping @MainActor @Sendable (LinkLifetime.Reason) -> Void) {
            // 在采集和编码队列上取时。切回主线程后再计时会抹掉同步编码占用的时间。
            self.firstBuffer = {
                let captured = clock()
                Task { @MainActor in firstBuffer(captured) }
            }
            self.output = { packets, done in
                let encoded = clock()
                Task { @MainActor in output(encoded, packets, done) }
            }
            self.fail = { reason in Task { @MainActor in fail(reason) } }
        }
    }

    let items: [DesktopDisplay]
    var prepare: @MainActor (VideoMode, Callbacks) async throws -> HEVCEncoder = { mode, callbacks in
        try await callbacks.makeEncoder(mode: mode)
    }
    let open: @MainActor (DesktopDisplay, HEVCEncoder, SystemSound, Callbacks) throws -> any HostCapture

    /// `granted` 是主机主动提供的 5K 屏。它的开关就是对这一块屏的授权，不连带开放其他副屏。
    func available(allowOthers: Bool, granted: UInt32? = nil) -> [DesktopDisplay] {
        allowOthers ? items : items.filter { $0.main || $0.id == granted }
    }

    static func physical() async throws -> Self {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let screens = content.displays
        return HostScreens(items: PhysicalDisplays.available(screens)) { target, encoder, sound, callbacks in
            guard let display = screens.first(where: { $0.displayID == target.id }) else { throw LinkError.missingVideo }
            return try ScreenStream(display: display, bounds: target.bounds, encoder: encoder, sound: sound,
                                    output: callbacks.output, firstBuffer: callbacks.firstBuffer, fail: callbacks.fail)
        }
    }
}

@MainActor protocol HostCapture: AnyObject {
    var encoder: HEVCEncoder { get }
    var bounds: CGRect { get }
    var soundAvailable: Bool { get }
    func setSound(_ id: Int?, opus: Bool, reply: @escaping @MainActor @Sendable (Bool) -> Void)
    func setViewerPaused(_ paused: Bool)
    func setReduced(_ enabled: Bool) -> Bool
    func navigationGlyphs(_ frames: [String: CGRect]) async -> [String: Data]
    var crop: CGRect? { get }
    func pixels(for crop: CGRect?) -> CGSize
    func setCrop(_ crop: CGRect?)
    func acknowledge(_ id: Int)
    func acknowledgeBands(_ id: Int)
    func repair()
    func start() async throws
    func stop()
}

extension ScreenStream: HostCapture {}

@MainActor enum PhysicalDisplays {
    // screens 首项是系统主屏。每次读取当前列表，不缓存，也不跟随键盘焦点所在的 NSScreen.main。
    private static func id(_ screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func primaryID() -> UInt32? {
        NSScreen.screens.first.flatMap { id($0) }
    }

    static func available(_ screens: [SCDisplay]) -> [DesktopDisplay] {
        let current = NSScreen.screens
        guard let primary = current.first, let main = id(primary) else { return [] }
        let ids = Set(screens.map(\.displayID))
        return current.compactMap { screen -> DesktopDisplay? in
            guard let id = Self.id(screen) else { return nil }
            guard ids.contains(id), id == main || CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay else { return nil }
            let bounds = CGDisplayBounds(id)
            guard !bounds.isEmpty else { return nil }
            return DesktopDisplay(id: id, name: screen.localizedName, bounds: bounds,
                                  scale: screen.backingScaleFactor, main: id == main)
        }.sorted { a, b in
            if a.main != b.main { return a.main }
            if a.bounds.minX != b.bounds.minX { return a.bounds.minX < b.bounds.minX }
            return a.id < b.id
        }
    }
}

/// 连接期间让主屏镜像 5K 屏，原有窗口随主屏进入 5K 画面。
/// 改动只在本进程内有效，正常结束时按快照恢复，进程意外退出时由系统撤销。
@MainActor struct DesktopMirror {
    private struct Saved {
        let id: UInt32
        let master: UInt32
        let origin: CGPoint
        let mode: CGDisplayMode?
    }
    private let target: UInt32
    private let saved: [Saved]

    /// 主屏和正在镜像主屏的显示器一起改为镜像 5K 屏，其他副屏不动。
    nonisolated static func members(main: UInt32, target: UInt32, mirrors: [UInt32: UInt32]) -> [UInt32] {
        guard main != target else { return [] }
        return mirrors.keys.filter { $0 != target && ($0 == main || mirrors[$0] == main) }.sorted()
    }

    init?(onto target: UInt32) {
        var ids = [UInt32](repeating: 0, count: 32), count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return nil }
        let online = ids.prefix(Int(count)).filter { $0 != target }
        let mirrors = Dictionary(uniqueKeysWithValues: online.map { ($0, CGDisplayMirrorsDisplay($0)) })
        self.target = target
        // 恢复时副屏也要回到原位，因此记录全部显示器。
        saved = online.map { Saved(id: $0, master: mirrors[$0] ?? kCGNullDirectDisplay,
                                   origin: CGDisplayBounds($0).origin, mode: CGDisplayCopyDisplayMode($0)) }
        let members = Self.members(main: CGMainDisplayID(), target: target, mirrors: mirrors)
        guard !members.isEmpty else { return }
        let applied = Self.configure { config in
            members.allSatisfy { CGConfigureDisplayMirrorOfDisplay(config, $0, target) == .success }
                && CGConfigureDisplayOrigin(config, target, 0, 0) == .success
        }
        guard applied else { return nil }
    }

    func restore() {
        let online = saved.filter { CGDisplayIsOnline($0.id) != 0 }
        guard online.contains(where: { CGDisplayMirrorsDisplay($0.id) == target }) else { return }
        _ = Self.configure { config in
            for item in online {
                CGConfigureDisplayMirrorOfDisplay(config, item.id, item.master)
                guard item.master == kCGNullDirectDisplay else { continue }
                if let mode = item.mode { CGConfigureDisplayWithDisplayMode(config, item.id, mode, nil) }
                CGConfigureDisplayOrigin(config, item.id, Int32(item.origin.x), Int32(item.origin.y))
            }
            // 5K 屏随后就会移除，先让出主屏的位置。
            let edge = online.map { $0.origin.x + CGFloat($0.mode?.width ?? 0) }.max() ?? 0
            CGConfigureDisplayOrigin(config, target, Int32(edge), 0)
            return true
        }
    }

    private static func configure(_ change: (CGDisplayConfigRef) -> Bool) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard change(config) else { CGCancelDisplayConfiguration(config); return false }
        return CGCompleteDisplayConfiguration(config, .forAppOnly) == .success
    }
}

/// 使用完整物理布局确定窗口归属，避免把跨屏窗口的可见边缘当作授权。
struct SharedWindowAccess {
    var inventory: DisplayCatalog?
    var permitted = Set<UInt32>()
    var unrestricted: Bool {
        guard let inventory, !inventory.items.isEmpty else { return false }
        return inventory.items.allSatisfy { permitted.contains($0.id) }
    }

    func allowedOwner(of frame: CGRect) -> UInt32? {
        guard let id = inventory?.owner(of: frame), permitted.contains(id) else { return nil }
        return id
    }

    // ScreenCaptureKit 抓整窗。哪怕主要部分属于共享屏幕，也不能传出另一屏的像素。
    func permitsPreview(of frame: CGRect) -> Bool {
        guard allowedOwner(of: frame) != nil, let inventory else { return false }
        return !inventory.items.contains { display in
            let overlap = display.bounds.intersection(frame)
            return !permitted.contains(display.id) && !overlap.isNull && overlap.width > 0 && overlap.height > 0
        }
    }

    func contains(_ focusedFrame: () -> CGRect?) -> Bool {
        unrestricted || focusedFrame().flatMap(allowedOwner(of:)) != nil
    }
}

extension DisplayCatalog {
    /// Use global logical coordinates. On an exact split, stay on the current screen.
    func owner(of frame: CGRect) -> UInt32? {
        var best: UInt32?
        var area: CGFloat = 0
        for item in items {
            let rect = item.bounds.intersection(frame)
            guard !rect.isEmpty else { continue }
            let overlap = rect.width * rect.height
            if overlap > area || (overlap == area && item.id == selected) {
                best = item.id
                area = overlap
            }
        }
        return best
    }
}

extension DisplayRoute {
    func permitsOutput(_ generation: Int, allowOthers: Bool, granted: UInt32? = nil, primary: () -> UInt32?) -> Bool {
        guard let catalog, catalog.generation == generation else { return false }
        return allowOthers || (!switching && (catalog.selected == granted || catalog.selected == primary()))
    }
}
