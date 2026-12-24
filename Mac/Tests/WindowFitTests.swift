import AppKit
import Testing

@MainActor @Suite struct WindowFitTests {
    let bounds = CGRect(x: 0, y: 0, width: 1400, height: 900)
    let visible = CGRect(x: 0, y: 25, width: 1400, height: 800)
    let portrait = CGSize(width: 700, height: 1400)
    let landscape = CGSize(width: 1400, height: 700)

    // #14 D08。同步写入不能把其他应用的增强辅助功能长期关闭，也不能干扰 VoiceOver。
    @Test func scopedAnimationSuppressionPreservesAccessibility() {
        var actions: [String] = []
        func write(_ original: Bool?, voiceOver: Bool = false, reportsSuccess: Bool = true) -> [String] {
            actions = []
            var enabled = original
            WindowFit.writeFrame(voiceOver: voiceOver, enhanced: {
                if voiceOver { Issue.record("VoiceOver 使用期间不得读写增强辅助功能") }
                return enabled
            }, setEnhanced: { value in
                enabled = value
                actions.append(value ? "restore" : "suspend")
                return reportsSuccess
            }, size: { actions.append("size") }, position: { actions.append("position") })
            #expect(enabled == original)
            return actions
        }
        let normal = ["size", "position", "size"]
        let scoped = ["suspend"] + normal + ["restore"]
        #expect(write(true) == scoped)
        #expect(write(true, voiceOver: true) == normal)
        #expect(write(false) == normal)
        #expect(write(nil) == normal)
        #expect(write(true, reportsSuccess: false) == scoped)
    }

    // #14 D08。实机在定位后重新开启增强辅助功能，最后一次调整会播放上一方向的动画。
    @Test func animationCanReturnBetweenPositionAndFinalSize() {
        for original in [true, false] {
            var enabled = original
            var writes: [Bool] = []
            WindowFit.writeFrame(voiceOver: false, enhanced: { enabled }, setEnhanced: {
                enabled = $0
                return false // AppKit 可能已经切换，但报告未实现。
            }, size: {
                writes.append(enabled)
            }, position: {
                writes.append(enabled)
                enabled = true
            })
            #expect(writes == [false, false, false])
            #expect(enabled)
        }
    }

    // #14 D12 位于主屏左上方的显示器，菜单栏和程序坞都应从可用区域排除。
    @Test func appKitCoordinatesUsePrimaryHeightEvenForUpperDisplay() {
        let upper = CGRect(x: -900, y: 900, width: 900, height: 1200)
        let usable = CGRect(x: -900, y: 960, width: 900, height: 1115)
        #expect(WindowFitGeometry.global(upper, primaryHeight: 900) == CGRect(x: -900, y: -1200, width: 900, height: 1200))
        #expect(WindowFitGeometry.global(usable, primaryHeight: 900) == CGRect(x: -900, y: -1175, width: 900, height: 1115))
    }

    @Test func excludesDockAndMenuAndMapsGlobalCoordinates() throws {
        let geometry = WindowFitGeometry(display: bounds, visible: visible)
        let frame = try #require(geometry.target(canvas: portrait))
        #expect(frame == CGRect(x: 500, y: 25, width: 400, height: 800))
        #expect(geometry.region(frame)?.minX == 500.0 / 1400)
        #expect(geometry.region(frame.offsetBy(dx: -600, dy: 0)) == nil)
        #expect(geometry.target(canvas: .zero) == nil)
    }

    @Test func resizeOnlySelectedWindowAndRestoreOnce() {
        let original = CGRect(x: 50, y: 100, width: 800, height: 550)
        var current = original, writes = 0, active = 1
        var updates: [CGRect?] = []
        let fit = WindowFit(focused: {
            WindowFit.Window(id: active, read: { current }, apply: { current = $0; writes += 1 })
        }, geometry: { WindowFitGeometry(display: bounds, visible: visible) }, publish: { rect, _ in updates.append(rect) })
        fit.refresh()
        #expect(writes == 0)
        fit.set(portrait)
        fit.refresh()
        #expect(writes == 1 && updates.count == 1)
        active = 2
        fit.refresh()
        fit.set(landscape)
        #expect(updates.last! == nil && writes == 1)
        active = 1
        fit.refresh()
        #expect(current.size == landscape)
        fit.restore()
        fit.restore()
        #expect(writes == 3 && current == original)
    }

    @Test func respectApplicationMinimumAndManualChanges() {
        var current = CGRect(x: 10, y: 20, width: 900, height: 500)
        var region: CGRect?
        let fit = WindowFit(focused: {
            WindowFit.Window(id: 1, read: { current }, apply: { current = $0; current.size.width = max(600, $0.width) })
        }, geometry: { WindowFitGeometry(display: bounds, visible: visible) }, publish: { rect, _ in region = rect })
        fit.set(portrait)
        #expect(region?.width == 600.0 / 1400)
        current.origin.x += 50
        let userFrame = current
        fit.refresh()
        fit.set(landscape)
        fit.restore()
        #expect(current == userFrame)
    }

    @Test func unavailableTargetDoesNotArmFutureWindows() {
        var available = false, writes = 0, enabled = true
        let fit = WindowFit(focused: {
            available ? WindowFit.Window(id: 1, read: { visible }, apply: { _ in writes += 1 }) : nil
        }, geometry: { WindowFitGeometry(display: bounds, visible: visible) }, publish: { _, active in enabled = active })
        fit.set(portrait)
        available = true
        fit.refresh()
        #expect(!enabled && writes == 0)
    }

    @Test func automaticPortraitKeepsLandscapeDetailForWindowFocus() {
        // #14 聚焦竖屏窗口时仍需传输整块物理屏，不能按手机短边降低采集分辨率。
        func mode(_ w: Int, _ h: Int) -> VideoMode {
            VideoMode(source: bounds.size, request: DesktopInput(t: "hello", w: w, h: h, scale: 2))
        }
        #expect(mode(700, 1400) == mode(1400, 700))
        #expect(mode(700, 1400).width == 2800)
        #expect(VideoMode(source: bounds.size, request: DesktopInput(t: "hello", w: 1280, h: 800, scale: 1)).width == 1280)
    }

    // #14 D13、G04。新应用加入程序坞会让可见区域改变 2 点，已适配窗口无需跟着平移 1 点。
    @Test func returningAfterDockChangeSkipsRoundingButHonorsNewSizeAndPosition() {
        let display = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        var available = CGRect(x: 0, y: 34, width: 1728, height: 999)
        var frame = CGRect(x: 80, y: 80, width: 240, height: 132)
        var writes = 0
        let fit = WindowFit(focused: {
            WindowFit.Window(id: 1, read: { frame }, apply: { frame = $0; writes += 1 })
        }, geometry: { WindowFitGeometry(display: display, visible: available) }, publish: { _, _ in })
        fit.set(CGSize(width: 550, height: 940), follow: true)
        let first = frame
        available.size.height += 2
        fit.refresh()
        #expect(writes == 1 && frame == first)
        available.size.height += 2
        fit.refresh()
        #expect(writes == 2 && frame.minY == first.minY + 2)
        fit.set(CGSize(width: 551, height: 940), follow: true)
        #expect(writes == 3 && frame.width == 551)
    }

    // #14 D13。最小宽度撑开的真实窗口越界时，即使居中位置只差 1 点也需调整。
    @Test func constrainedWindowMustRemainVisibleWhenCenterShiftsOnePoint() {
        var area = CGRect(x: 0, y: 25, width: 720, height: 800)
        var frame = CGRect(x: 0, y: 60, width: 720, height: 320)
        let fit = WindowFit(focused: {
            WindowFit.Window(id: 1, read: { frame }, apply: { frame = $0; frame.size.width = 720 })
        }, geometry: { WindowFitGeometry(display: bounds, visible: area) }, publish: { _, _ in })
        fit.set(portrait, follow: true)
        #expect(frame.minX == 0)
        area.origin.x += 1
        fit.refresh()
        #expect(frame.minX == 1 && area.contains(frame))
    }

    // #14 G07。首次打开预览前已经居中，窗口顺序和请求行号都变了，仍按原窗口身份找图。
    @Test func followIdentifiesEachWindowBeforeItOverlapsAndDropsIDsOnRestore() {
        typealias Row = PreviewBinding.Geometry
        var frames = [CGRect(x: 40, y: 90, width: 420, height: 280),
                      CGRect(x: 550, y: 90, width: 420, height: 280)]
        let originals = frames
        var active = 0
        var probes = [CGRect]()
        let fit = WindowFit(focused: {
            let index = active
            return WindowFit.Window(id: index, read: { frames[index] }, apply: { frames[index] = $0 },
                                    identify: { before in
                probes.append(before)
                let sources: [CGWindowID: Row] = [80: Row(title: "Draft", frame: frames[0]),
                                                  81: Row(title: "Draft", frame: frames[1])]
                return PreviewBinding.uniqueSource(for: Row(title: "Draft", frame: before), in: sources)
            })
        }, geometry: { WindowFitGeometry(display: bounds, visible: visible) }, publish: { _, _ in })
        fit.set(portrait, follow: true)
        active = 1
        fit.refresh()
        fit.rebind { _, _ in }
        fit.refresh()
        #expect(frames[0] == frames[1] && probes == originals)
        #expect(fit.captureID(for: 0) == 80 && fit.captureID(for: 1) == 81)
        fit.restore()
        #expect(fit.captureID(for: 0) == nil && fit.captureID(for: 1) == nil)
        #expect(frames == originals)
    }

    @Test func followKeepsFittedWindowsUntilExitAndHonorsManualMoves() {
        let originals = [CGRect(x: 10, y: 40, width: 830, height: 520),
                         CGRect(x: 20, y: 100, width: 700, height: 600)]
        var frames = originals
        var active: Int?
        var writes = 0
        var enabled = false
        var region: CGRect?
        let fit = WindowFit(focused: {
            guard let id = active else { return nil }
            return WindowFit.Window(id: id, read: { frames[id] }, apply: { frames[id] = $0; writes += 1 })
        }, geometry: { WindowFitGeometry(display: bounds, visible: visible) },
           publish: { region = $0; enabled = $1 })
        fit.set(portrait, follow: true)
        #expect(enabled && region == nil && writes == 0)
        active = 0
        fit.refresh()
        fit.refresh()
        #expect(writes == 1 && frames[0].size == CGSize(width: 400, height: 800))
        fit.set(landscape, follow: true)
        #expect(frames[0].size == landscape)
        active = 1
        fit.refresh()
        #expect(frames[0].size == landscape && frames[1].size == landscape)
        #expect(writes == 3)
        frames[1].origin.x += 12
        let moved = frames[1]
        active = 0
        fit.refresh()
        #expect(frames[1] == moved && writes == 3)
        active = 1
        fit.refresh()
        #expect(region == nil && frames[1] == moved)
        active = 0
        fit.refresh()
        fit.restore()
        fit.refresh()
        #expect(!enabled && frames[0] == originals[0] && frames[1] == moved)
    }

    // #14 D07、D08 受最小宽度限制时，竖屏回访应直接居中，仍允许应用放宽约束。
    @Test func rotationReusesOnlyThisWindowsLastConstrainedPosition() {
        let original = CGRect(x: 50, y: 80, width: 800, height: 500)
        var current = original
        var minimum: CGFloat = 720
        var writes = 0
        let fit = WindowFit(focused: {
            WindowFit.Window(id: 1, read: { current }, apply: { request in
                writes += 1
                current = request
                current.size.width = max(minimum, request.width)
            })
        }, geometry: { WindowFitGeometry(display: bounds, visible: visible) }, publish: { _, _ in })
        for index in 0...20 {
            let canvas = index.isMultiple(of: 2) ? portrait : landscape
            fit.set(canvas, follow: true)
            fit.set(canvas, follow: true)
            #expect(current.midX == visible.midX && current.midY == visible.midY)
            #expect(current.width == (canvas == portrait ? minimum : landscape.width))
        }
        #expect(writes == 22)
        fit.set(landscape, follow: true)
        minimum = 320
        fit.set(portrait, follow: true)
        #expect(current == CGRect(x: 500, y: 25, width: 400, height: 800))
        minimum = 800
        fit.set(landscape, follow: true)
        fit.set(portrait, follow: true)
        #expect(current.midX == visible.midX && current.width == 800)
        fit.restore()
        #expect(current == original)
    }

    @Test func constrainedPortraitStaysCenteredAndOnSharedDisplay() {
        var frame = visible
        var region: CGRect?
        let fit = WindowFit(focused: {
            WindowFit.Window(id: 1, read: { frame }, apply: { frame = $0; frame.size.width = max(1000, $0.width) })
        }, geometry: { WindowFitGeometry(display: bounds, visible: visible) }, publish: { region = $0; _ = $1 })
        fit.set(portrait, follow: true)
        #expect(frame.midX == visible.midX && region != nil)
        fit.restore()
        #expect(frame == visible)
    }

    @Test func logicalTextScalePreservesAspectAndDoesNotExceedVisibleBounds() throws {
        let canvas = CGSize(width: 980, height: 560)
        let geometry = WindowFitGeometry(display: bounds, visible: visible)
        let large = try #require(geometry.target(canvas: canvas, scale: .largerText))
        let standard = try #require(geometry.target(canvas: canvas))
        let spacious = try #require(geometry.target(canvas: canvas, scale: .moreSpace))
        #expect(large.size == CGSize(width: 840, height: 480))
        #expect(standard.size == canvas)
        #expect(spacious.size == CGSize(width: 1120, height: 640))
        #expect(geometry.target(canvas: landscape, scale: .moreSpace)?.size == landscape)
        let constrained = try #require(geometry.target(canvas: portrait, scale: .largerText))
        #expect(constrained.width < 400 && visible.contains(constrained))
        var frame = visible, writes = 0
        let fit = WindowFit(focused: {
            WindowFit.Window(id: 1, read: { frame }, apply: { frame = $0; writes += 1 })
        }, geometry: { geometry }, publish: { _, _ in })
        fit.set(canvas, follow: true)
        fit.set(canvas, follow: true, scale: .largerText)
        fit.refresh()
        #expect(writes == 2 && frame == large)
        fit.restore()
        #expect(frame == visible)
    }

    // D13：往返切换同一批窗口时不重复写尺寸，旋转仅更新再次用到的窗口。
    @Test func followReusesEachWindowAndRestoresAllAtExit() {
        let originals = [CGRect(x: 10, y: 40, width: 830, height: 520),
                         CGRect(x: 20, y: 100, width: 700, height: 600)]
        var frames = originals
        var active = 0
        var writes = [0, 0]
        let fit = WindowFit(focused: {
            let id = active
            return WindowFit.Window(id: id, read: { frames[id] }, apply: { frames[id] = $0; writes[id] += 1 })
        }, geometry: { WindowFitGeometry(display: bounds, visible: visible) }, publish: { _, _ in })
        fit.set(portrait, follow: true)
        for id in [1, 0, 1, 0] { active = id; fit.refresh() }
        #expect(writes == [1, 1])
        fit.set(landscape, follow: true)
        #expect(writes == [2, 1])
        active = 1
        fit.refresh()
        #expect(writes == [2, 2])
        fit.restore()
        #expect(frames == originals && writes == [3, 3])
    }
}
