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
            prepare: @Sendable (VideoMode, HEVCEncoder.Profile) -> VTCompressionSession? = { HEVCEncoder.prepareSession($0, $1) }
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

    func available(allowOthers: Bool) -> [DesktopDisplay] {
        allowOthers ? items : items.filter(\.main)
    }

    static func physical() async throws -> Self {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let screens = content.displays
        return HostScreens(items: PhysicalDisplays.available(screens)) { target, encoder, sound, callbacks in
            guard let display = screens.first(where: { $0.displayID == target.id }) else { throw LinkError.missingVideo }
            return try ScreenStream(display: display, bounds: target.bounds, encoder: encoder, sound: sound,
                                    firstBuffer: callbacks.firstBuffer, fail: callbacks.fail)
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
    func permitsOutput(_ generation: Int, allowOthers: Bool, primary: () -> UInt32?) -> Bool {
        guard let catalog, catalog.generation == generation else { return false }
        return allowOthers || (!switching && catalog.selected == primary())
    }
}
