import Foundation
import Testing
import CoreGraphics

@Suite struct DisplayRouteTests {
    let main = DesktopDisplay(id: 1, name: "A", bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2, main: true)
    let left = DesktopDisplay(id: 2, name: "B", bounds: CGRect(x: -1440, y: -200, width: 1440, height: 900), scale: 1, main: false)

    // #14 主屏只共享时，副屏焦点不可取得选区、输入或激活成功回执。
    @Test func restrictedFocusUsesTheWholePhysicalInventory() {
        let catalog = DisplayCatalog(items: [main, left], selected: main.id, generation: 1)
        let scope = SharedWindowAccess(inventory: catalog, permitted: [main.id])
        #expect(scope.contains { main.bounds })
        #expect(!scope.contains { left.bounds })
        #expect(!scope.contains { CGRect(x: -900, y: 0, width: 930, height: 400) })
        #expect(!scope.contains { nil })
        #expect(SharedWindowAccess(inventory: catalog, permitted: [main.id, left.id]).contains { nil })
    }

    // #14 完整窗口缩略图不能包含未共享屏幕部分；列表归属须在所有物理屏幕中计算。
    @Test func restrictedWindowPreviewsRespectBothScreens() {
        let inventory = DisplayCatalog(items: [main, left], selected: main.id, generation: 1)
        let access = SharedWindowAccess(inventory: inventory, permitted: [main.id])
        let mostlyPrivate = CGRect(x: -900, y: 0, width: 930, height: 400)
        let mostlyShared = CGRect(x: -30, y: 0, width: 930, height: 400)
        #expect(access.allowedOwner(of: mostlyPrivate) == nil)
        #expect(!access.permitsPreview(of: mostlyPrivate))
        #expect(access.allowedOwner(of: mostlyShared) == main.id)
        #expect(!access.permitsPreview(of: mostlyShared))
        #expect(access.permitsPreview(of: main.bounds))
        #expect(SharedWindowAccess(inventory: inventory, permitted: [main.id, left.id]).permitsPreview(of: mostlyPrivate))
    }

    // #14 D12 主屏重选期间，即使系统仍返回旧主屏也不能发送旧图像和声音。
    @Test func primaryOnlyOutputWaitsForFreshInventory() throws {
        var route = DisplayRoute()
        _ = try route.choose([main, left])
        #expect(route.permitsOutput(1, allowOthers: false) { main.id })
        #expect(!route.permitsOutput(1, allowOthers: false) { nil })
        #expect(!route.permitsOutput(1, allowOthers: false) { left.id })
        #expect(!route.permitsOutput(0, allowOthers: true) { main.id })
        route.beginChange()
        #expect(!route.permitsOutput(1, allowOthers: false) { main.id })
        let rebuilt = try route.choose([main, left])
        #expect(!rebuilt && route.permitsOutput(1, allowOthers: false) { main.id })
        _ = try route.choose([main, left], requested: left.id)
        #expect(!route.permitsOutput(2, allowOthers: false) { main.id })
        #expect(route.permitsOutput(2, allowOthers: true) { nil })
        #expect(!route.permitsOutput(1, allowOthers: true) { nil })
    }

    // #14 D12 撤回其他屏幕访问权后，同一份枚举结果也只能选择主屏。
    @MainActor @Test func captureInventoryRespectsSharedDisplays() throws {
        let screens = HostScreens(items: [main, left]) { _, _, _, _ in throw LinkError.missingVideo }
        var route = DisplayRoute()
        let all = screens.available(allowOthers: true)
        _ = try route.choose(all, requested: left.id)
        #expect(route.catalog?.current == left)
        let restricted = screens.available(allowOthers: false)
        let changed = try route.choose(restricted, requested: left.id)
        #expect(changed && route.catalog?.current == main)
        #expect(route.catalog?.items == [main])
        #expect(!route.accepts(1))
    }

    @Test func sameSizeSwitchRejectsOldFrameAndLateAcknowledgement() throws {
        var route = DisplayRoute()
        let initial = try route.choose([main, left])
        #expect(initial && !route.accepts(1))
        route.confirm(1)
        #expect(route.accepts(1))
        route.beginChange()
        #expect(!route.accepts(1))
        let switched = try route.choose([main, left], requested: 2)
        route.confirm(1)
        #expect(switched && !route.accepts(1) && !route.accepts(2))
        route.confirm(2)
        #expect(route.accepts(2) && !route.accepts(nil))
        let bounds = try #require(route.catalog?.current?.bounds)
        #expect(InputMapping.position(.pointer("down", .zero), bounds: bounds) == CGPoint(x: -1440, y: -200))
        #expect(InputMapping.position(.pointer("down", CGPoint(x: 1, y: 1)), bounds: bounds) == CGPoint(x: -1, y: 699))
    }

    @Test func unplugOrPermissionRevocationFallsBackWithoutReusingOldCoordinates() throws {
        var route = DisplayRoute()
        _ = try route.choose([main, left], requested: 2)
        route.confirm(1)
        let changed = try route.choose([main])
        #expect(changed && !route.accepts(1) && route.catalog?.selected == 1)
        route.confirm(2)
        route.beginChange()
        let listed = try route.choose([main, left])
        #expect(!listed && route.accepts(2) && route.catalog?.selected == 1)
        let moved = DesktopDisplay(id: 1, name: "A", bounds: main.bounds, scale: 1, main: true)
        let rescaled = try route.choose([moved, left])
        #expect(rescaled && !route.accepts(2))
    }

    @Test func windowFollowsLargestVisibleAreaAndStaysOnTies() {
        let catalog = DisplayCatalog(items: [main, left], selected: 2, generation: 2)
        #expect(catalog.owner(of: CGRect(x: -400, y: 0, width: 800, height: 500)) == 2)
        #expect(catalog.owner(of: CGRect(x: -399, y: 0, width: 800, height: 500)) == 1)
        #expect(catalog.owner(of: CGRect(x: 0, y: -500, width: 50, height: 50)) == nil)
        let restricted = DisplayCatalog(items: [main], selected: 1, generation: 3)
        #expect(restricted.owner(of: left.bounds) == nil)
    }

    @MainActor @Test func movementRequiresPreviewMembershipAndPreservesManualLayout() {
        let catalog = DisplayCatalog(items: [main, left], selected: 1, generation: 1)
        let moves = WindowMoves(geometry: { WindowFitGeometry(display: $0, visible: $0) })
        let original = CGRect(x: -1250, y: -120, width: 760, height: 580)
        var first = original, second = original.offsetBy(dx: 90, dy: 100)
        let other = second
        let a = WindowFit.Window(id: 1, read: { first }, apply: { first = $0 })
        let b = WindowFit.Window(id: 2, read: { second }, apply: { second = $0 })
        #expect(moves.offer(a, id: 10, bundle: "one", catalog: catalog))
        #expect(moves.offer(b, id: 11, bundle: "one", catalog: catalog))
        #expect(!moves.move(ids: [10, 99], bundle: "one", catalog: catalog))
        #expect(!moves.move(ids: [10], bundle: "other", catalog: catalog))
        #expect(!moves.move(ids: [10, 10], bundle: "one", catalog: catalog))
        #expect(first == original && second == other)
        #expect(moves.move(ids: [10], bundle: "one", catalog: catalog))
        #expect(first == CGRect(x: 190, y: 80, width: 760, height: 580) && second == other)
        moves.clearPreview()
        #expect(!moves.move(ids: [11], bundle: "one", catalog: catalog))
        moves.restore()
        #expect(first == original)
        #expect(moves.offer(a, id: 12, bundle: "one", catalog: catalog))
        #expect(moves.offer(b, id: 13, bundle: "one", catalog: catalog))
        #expect(moves.move(ids: [12, 13], bundle: "one", catalog: catalog))
        second.origin.x += 20
        let edited = second
        moves.restore()
        #expect(first == original && second == edited && main.bounds.contains(second))
    }

    @MainActor @Test func restoreReleasesTemporaryFitBeforeCrossDisplayMove() {
        let catalog = DisplayCatalog(items: [main, left], selected: 1, generation: 2)
        let moves = WindowMoves(geometry: { WindowFitGeometry(display: $0, visible: $0) })
        let original = CGRect(x: -1110, y: -80, width: 740, height: 600)
        var frame = original
        let a = WindowFit.Window(id: 1, read: { frame }, apply: { frame = $0 })
        let fit = WindowFit(focused: { a }, geometry: {
            WindowFitGeometry(display: main.bounds, visible: main.bounds)
        }, publish: { _, _ in })
        #expect(moves.offer(a, id: 1, bundle: "a", catalog: catalog))
        #expect(moves.move(ids: [1], bundle: "a", catalog: catalog))
        fit.set(CGSize(width: 700, height: 1400), follow: true)
        #expect(frame.width == 450 && main.bounds.contains(frame))
        fit.restoreMoves(moves)
        #expect(frame == original && !moves.hasMoves)
        frame = main.bounds
        fit.refresh()
        #expect(frame.width == 450)
        fit.restore()
        #expect(frame == main.bounds)
    }

    @MainActor @Test func staleMinimizedAndUnsharedWindowsAreSkipped() {
        let catalog = DisplayCatalog(items: [main, left], selected: 1, generation: 3)
        let onlyMain = DisplayCatalog(items: [main], selected: 1, generation: 3)
        let moves = WindowMoves(geometry: { WindowFitGeometry(display: $0, visible: $0) })
        var frame: CGRect? = left.bounds
        var writes = 0
        let a = WindowFit.Window(id: 1, read: { frame }, apply: { frame = $0; writes += 1 })
        #expect(!moves.offer(a, id: 1, bundle: "a", catalog: onlyMain))
        #expect(moves.offer(a, id: 2, bundle: "a", catalog: catalog))
        #expect(!moves.move(ids: [2], bundle: "a", catalog: onlyMain))
        frame = left.bounds.insetBy(dx: 5, dy: 5)
        #expect(!moves.move(ids: [2], bundle: "a", catalog: catalog))
        frame = nil
        #expect(!moves.move(ids: [2], bundle: "a", catalog: catalog))
        #expect(writes == 0)
        let visible = CGRect(x: 0, y: 30, width: 840, height: 650)
        #expect(WindowMoves.target(left.bounds, from: left.bounds, to: visible) == visible)
    }
}

extension DisplayRouteTests {
    @Test func onlyTransportInterruptionsPreserveDesktopLayout() {
        for reason in [LinkLifetime.Reason.transportClosed, .replaced, .uplinkTimeout, .writeFailed, .viewerReconnecting] {
            var lifetime = LinkLifetime()
            lifetime.stage = .desktop
            lifetime.finish(reason)
            #expect(lifetime.canResumeLayout)
            var beforeDesktop = LinkLifetime()
            beforeDesktop.stage = .capture
            beforeDesktop.finish(reason)
            #expect(!beforeDesktop.canResumeLayout)
        }
        for reason in [LinkLifetime.Reason.hostEnded, .accessRevoked, .sharingStopped, .viewerEnded, .viewerBackground, .viewerDisappeared,
                       .captureDenied, .displayChangeFailed, .videoSettingsChanged] {
            var lifetime = LinkLifetime()
            lifetime.stage = .desktop
            lifetime.finish(reason)
            lifetime.finish(.transportClosed)
            #expect(!lifetime.canResumeLayout)
        }
    }

    @MainActor @Test func resumeRebindsLayoutWithoutRewritingWindowsAndForgetsOldPreview() throws {
        let now = ContinuousClock.now
        let owner = Data([2])
        let catalog = DisplayCatalog(items: [main, left], selected: main.id, generation: 1)
        let moves = WindowMoves(geometry: { WindowFitGeometry(display: $0, visible: $0) })
        let original = CGRect(x: -1200, y: 30, width: 850, height: 480)
        var frame = original
        var writes = 0, oldReplies = 0, newReplies = 0
        let window = WindowFit.Window(id: 7, read: { frame }, apply: { frame = $0; writes += 1 })
        let fit = WindowFit(focused: { window }, geometry: {
            WindowFitGeometry(display: main.bounds, visible: main.bounds)
        }, publish: { _, _ in oldReplies += 1 })
        #expect(moves.offer(window, id: 5, bundle: "a", catalog: catalog))
        #expect(moves.move(ids: [5], bundle: "a", catalog: catalog))
        let canvas = CGSize(width: 700, height: 1400)
        fit.set(canvas, follow: true)
        #expect(writes == 2 && oldReplies == 1)
        let spare = WindowFit.Window(id: 9, read: { original }, apply: { _ in Issue.record("old preview used") })
        #expect(moves.offer(spare, id: 6, bundle: "a", catalog: catalog))
        let grace = WindowLayoutGrace(owner: owner, id: "session", layout: .init(display: main, fit: fit, moves: moves), now: now)
        let saved = try #require(grace.claim(owner: owner, id: "session", displays: [main, left], now: now + .milliseconds(7999)))
        #expect(!saved.moves.move(ids: [6], bundle: "a", catalog: catalog))
        saved.fit.rebind { _, _ in newReplies += 1 }
        saved.fit.set(canvas, follow: true)
        grace.restore()
        #expect(grace.claim(owner: owner, id: "session", displays: [main], now: now) == nil)
        #expect(writes == 2 && oldReplies == 1 && newReplies == 1)
        saved.restore()
        #expect(writes == 4 && frame == original && oldReplies == 1)
    }

    @MainActor @Test(arguments: ["owner", "token", "expired", "unplugged", "moved", "cancel"])
    func graceRestoresOnlyUntouchedWindows(_ condition: String) {
        let now = ContinuousClock.now
        let original = CGRect(x: -1180, y: 20, width: 800, height: 500)
        var frame = original
        var writes = 0
        let fit = WindowFit(focused: {
            WindowFit.Window(id: 1, read: { frame }, apply: { frame = $0; writes += 1 })
        }, geometry: { WindowFitGeometry(display: left.bounds, visible: left.bounds) }, publish: { _, _ in })
        fit.set(CGSize(width: 700, height: 1400))
        #expect(fit.hasSelection && frame != original)
        let moves = WindowMoves(geometry: { _ in nil })
        let grace = WindowLayoutGrace(owner: Data([1]), id: "a", layout: .init(display: left, fit: fit, moves: moves), now: now)
        if condition == "moved" { frame.origin.x += 100 }
        let current = frame
        if condition == "cancel" || condition == "moved" { grace.restore() }
        let saved = grace.claim(owner: Data([condition == "owner" ? 2 : 1]), id: condition == "token" ? "b" : "a",
                                displays: condition == "unplugged" ? [main] : [main, left],
                                now: condition == "expired" ? now + .seconds(8) : now)
        #expect(saved == nil)
        grace.restore()
        #expect(frame == (condition == "moved" ? current : original))
        #expect(writes == (condition == "moved" ? 1 : 2))
    }
}

extension DisplayRouteTests {
    // #14 C12、E13 入队、图层就绪与开放交互分开计时。重复及倒序回调不得改写首次时间。
    @Test func firstPictureTimingPreservesPartialStagesAndRoundTrips() throws {
        var trace = PictureTiming(reason: .display)
        func mark(_ stage: PictureTiming.Stage, ms: Int) -> Bool { trace.mark(stage, ms: ms) }
        #expect(!mark(.enqueued, ms: 0))
        #expect(mark(.received, ms: 12))
        #expect(!mark(.received, ms: 14))
        #expect(!mark(.enqueued, ms: 11))
        #expect(mark(.enqueued, ms: 15))
        #expect(!mark(.ready, ms: 17))
        let partial = DesktopInput(t: "pictureProgress", generation: 3, picture: trace)
        let update = try JSONDecoder().decode(DesktopInput.self, from: partial.packet().dropFirst())
        #expect(update.picture == trace && update.generation == 3)
        #expect(trace.summary.contains("rendererMs=- readyMs=-"))
        #expect(mark(.renderer, ms: 24))
        #expect(mark(.ready, ms: 24))
        #expect(!mark(.ready, ms: 50))
        #expect(trace.summary == "reason=display receivedMs=12 enqueuedMs=15 rendererMs=24 readyMs=24")
    }
}
