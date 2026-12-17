import CoreGraphics
import CoreMedia
import CoreVideo
import UIKit
import Foundation
import Testing
@testable import Towa

@Suite struct DesktopInteractionTests {
    // #14 D20 竖屏将退出控件移到底部，横屏或打开键盘后仍须留在可操作区域内。
    @Test func immersiveControlSurvivesRotationKeyboardAndSplitView() {
        let tall = CGSize(width: 320, height: 760)
        let wide = CGSize(width: 760, height: 320)
        let lowerLeft = ImmersivePlacement().moved(by: CGSize(width: -320, height: 760), in: tall)
        #expect(lowerLeft.offset(in: wide) == CGSize(width: -760, height: 320))
        #expect(lowerLeft.offset(in: .zero) == .zero)
        let half = lowerLeft.moved(by: CGSize(width: 380, height: -160), in: wide)
        #expect(half.offset(in: tall) == CGSize(width: -160, height: 380))
        #expect(half.offset(in: CGSize(width: 240, height: 100)) == CGSize(width: -120, height: 50))
        let top = half.moved(by: CGSize(width: 600, height: -900), in: tall)
        #expect(top.offset(in: wide) == .zero)
    }

    @Test func windowShortcutsNeedAVisibleTargetWhileSystemActionsDoNot() throws {
        for action in [MacShortcut.closeWindow, .minimizeWindow, .nextWindow] {
            #expect(action.request(front: nil) == nil)
            #expect(action.request(front: "") == nil)
            let request = try #require(action.request(front: "editor"))
            #expect(request.msg == "editor" && request.t == "macShortcut")
            #expect(!PendingInput.accepts([request], typing: false))
        }
        for action in [MacShortcut.switchApps, .spotlight, .focusDock] {
            let request = try #require(action.request(front: nil))
            #expect(request.msg == nil && request.kind == action.rawValue)
        }
    }

    // #14 F09、F16 切换应用时拦截新的输入，但必须允许之前按住的外接键盘按键松开。
    @Test func appTransitionLetsHeldKeysGoWithoutStartingShortcuts() {
        let release = DesktopInput(t: "key", code: 227, down: false, mods: 0)
        #expect(PendingInput.accepts([release], typing: false))
        #expect(!PendingInput.accepts(DesktopInput.key(26, mods: 8), typing: false))
        #expect(!PendingInput.accepts([DesktopInput(t: "appShortcut")], typing: false))
        #expect(!PendingInput.accepts([DesktopInput(t: "caret", kind: "character")], typing: false))
        #expect(PendingInput.accepts([DesktopInput.heartbeat()], typing: false))
    }

    // #14 H07 微信语音在横屏只显示图标，系统必须能解析侧栏和菜单共用的资源。
    @MainActor @Test func weTypeControlHasSystemImage() {
        #expect(UIImage(systemName: DesktopVoiceSymbol.microphone) != nil)
    }

    @Test func automaticFitDefaultsToPhoneAndRespectsTabletOptIn() throws {
        func mode(phone: Bool = true, auto: Bool? = nil, width: Int = 0, selected: Bool = false,
                  caps: Set<String> = ["fitWindow", "followWindow"]) -> WindowFitMode? {
            WindowFitMode.resolve(phone: phone, automatic: auto, width: width, manual: selected, capabilities: caps)
        }
        let follow = try #require(mode())
        #expect(follow == .follow)
        #expect(mode(auto: false) == nil && mode(phone: false) == nil && mode(width: 1440) == nil)
        #expect(mode(phone: false, auto: true) == .follow)
        #expect(mode(phone: false, auto: true, width: 1280) == nil)
        #expect(mode(caps: ["fitWindow"]) == nil)
        #expect(mode(caps: ["viewOnly", "fitWindow", "followWindow"]) == nil)
        #expect(mode(auto: false, selected: true) == .selected)
        for size in [DesktopResolution(width: 700, height: 1120, scale: 2),
                     DesktopResolution(width: 1324, height: 700, scale: 2)] {
            let event = follow.event(for: size)
            #expect(event.kind == "follow" && event.t == "fitWindow" && event.down == true)
            #expect(event.w == size.width && event.h == size.height)
            #expect(WindowFitMode.selected.event(for: size).kind == nil)
            #expect(event.windowScale == nil)
            let enlarged = follow.event(for: size, scale: .largerText)
            #expect(enlarged.windowScale == "largerText" && enlarged.w == size.width && enlarged.h == size.height)
        }
    }

    @MainActor @Test func compactTabletKeepsFullHeightAndCoalescesFreeWindowChanges() throws {
        let layout = DesktopWindowLayout()
        for w in [1024, 940, 840] {
            layout.update(.init(size: CGSize(width: w, height: 380), insets: .zero, compactHeight: true), phone: false)
            #expect(layout.resizeDelay == .milliseconds(220))
        }
        let final = try #require(layout.current?.resolution(width: 0, phone: false))
        #expect(final == DesktopResolution.resolve(width: 0, available: CGSize(width: 728, height: 380), phone: false))
        let regular = DesktopWindowGeometry(size: CGSize(width: 840, height: 760), insets: .zero, compactHeight: false)
        layout.update(regular, phone: false)
        #expect(layout.current?.resolution(width: 0, phone: false) ==
                DesktopResolution.resolve(width: 0, available: CGSize(width: 840, height: 660), phone: false))
    }

    @Test func focusedWindowMapsTouchesAndSurvivesKeyboardAndPinch() throws {
        let data = Data(#"{"t":"windowRegion","kind":"active","x":0.25,"y":0.1,"w":0.2,"h":0.8}"#.utf8)
        let region = try #require(JSONDecoder().decode(DesktopUpdate.self, from: data).windowRegion)
        var view = DesktopViewport()
        view.focus(region)
        let screen = CGRect(x: 10, y: 30, width: 300, height: 600)
        let p = try #require(view.remote(screen.origin, in: screen, aspect: 2))
        #expect(abs(p.x - region.minX) < 0.00001 && abs(p.y - region.minY) < 0.00001)
        for height in [600.0, 320.0] {
            let bounds = CGRect(x: 10, y: 30, width: 300, height: height)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            view.transform(from: center, to: center, factor: 2, in: bounds, aspect: 2)
            view.transform(from: center, to: center, factor: 0.5, in: bounds, aspect: 2)
            let hit = try #require(view.remote(center, in: bounds, aspect: 2))
            #expect(abs(hit.x - region.midX) < 0.00001 && abs(hit.y - region.midY) < 0.00001)
            #expect(view.zoom == 1)
        }
        #expect(view.resumable.region == nil)
        view.focus(nil)
        #expect(view.frame(in: screen, aspect: 2).size == CGSize(width: 300, height: 150))
    }

    @Test func invalidWindowRegionReturnsToFullDesktop() throws {
        for body in [#"{"t":"windowRegion","kind":"active","x":0,"y":0,"w":1.2,"h":1}"#,
                     #"{"t":"windowRegion","kind":"active"}"#, #"{"t":"windowRegion","kind":"off"}"#] {
            let update = try JSONDecoder().decode(DesktopUpdate.self, from: Data(body.utf8))
            #expect(update.windowRegion == nil)
        }
    }

    // #14 G09–G12 同名按钮跨客户端不沿用旧图案。无效图形保留可点击的原始名称。
    @MainActor @Test func navigationIconsBelongOnlyToTheirSnapshot() throws {
        let model = DesktopNavigation()
        func show(_ label: String, _ glyph: Data?) throws {
            let item = NavigationItem(id: "schedule", label: label, selected: true, glyph: glyph)
            let state = NavigationSnapshot(token: UUID(), items: [item])
            model.update(String(decoding: try JSONEncoder().encode(state), as: UTF8.self))
            #expect(model.command(item.id, token: state.token)?.kind == "press")
        }
        try show("定时任务", Data(repeating: 128, count: 48 * 48))
        #expect(model.icons["schedule"]?.cgImage?.width == 48)
        #expect(model.icons["schedule"]?.renderingMode == .alwaysTemplate)
        try show("Scheduled", nil)
        #expect(model.icons.isEmpty && model.snapshot?.items.first?.label == "Scheduled")
        try show("Scheduled", Data(repeating: 128, count: 481))
        #expect(model.icons.isEmpty)
        try show("定时任务", Data(repeating: 128, count: 36 * 36))
        model.update(nil)
        #expect(model.icons.isEmpty && model.snapshot == nil)
    }

    @MainActor @Test func navigationRejectsStalePressesAfterWindowChange() throws {
        let model = DesktopNavigation()
        let old = UUID()
        let item = NavigationItem(id: "home", label: "Home", selected: true)
        for token in [old, UUID()] {
            let state = NavigationSnapshot(token: token, items: [item])
            model.update(String(decoding: try JSONEncoder().encode(state), as: UTF8.self))
            let event = try #require(model.command("home", token: token))
            #expect(event.t == "navigation" && event.kind == "press")
            #expect(model.command("other", token: token) == nil)
        }
        #expect(model.command("home", token: old) == nil)
        model.update(nil)
        #expect(model.snapshot == nil)
    }

    @MainActor @Test func navigationFeedbackMatchesRequestsAndNeverGuessesSelection() throws {
        let model = DesktopNavigation()
        model.receivesResults = true
        let item = NavigationItem(id: "home", label: "Home", selected: false)
        let state = NavigationSnapshot(token: UUID(), items: [item])
        let message = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        model.update(message)
        let first = try #require(model.command(item.id, token: state.token)?.t0)
        #expect(model.command(item.id, token: state.token) == nil)
        #expect(!model.complete(first + 1, result: .performed))
        #expect(model.pending?.number == first)
        #expect(model.complete(first, result: .performed))
        #expect(model.performed == 1 && model.snapshot?.items == [item])
        for reason in [NavigationResult.stale, .failed, .unavailable, nil] {
            let request = try #require(model.command(item.id, token: state.token)?.t0)
            #expect(model.complete(request, result: reason))
            #expect(model.failed && model.pending == nil)
            model.failed = false
            #expect(!model.complete(request, result: .performed))
        }
        let final = try #require(model.command(item.id, token: state.token)?.t0)
        model.update(nil)
        #expect(!model.complete(final, result: .failed))
        #expect(!model.failed && model.performed == 1)
    }

    @Test func navigationHistorySeparatesLocalVisibilityFromEmptyRemoteScan() throws {
        var history = NavigationHistory()
        let start = ContinuousClock.now
        let empty = NavigationSnapshot(token: UUID(), items: [], reason: .noMatches)
        let received = try JSONDecoder().decode(NavigationSnapshot.self, from: JSONEncoder().encode(empty))
        let first = history.transition(to: .empty(received.reason), at: start)
        #expect(first == "navigation visibility=noMatches")
        let unchanged = history.transition(to: .empty(.noMatches), at: start + .seconds(1))
        #expect(unchanged == nil)
        let keyboard = history.transition(to: .keyboard, at: start + .seconds(2))
        #expect(keyboard == "navigation visibility=keyboard previous=noMatches elapsedMs=2000")
        let shown = history.transition(to: .visible, at: start + .seconds(5))
        #expect(shown == "navigation visibility=visible previous=keyboard elapsedMs=3000")
    }

    @Test func navigationMatchesOnlyKnownControlsAndReservesTheSideRail() {
        #expect(NavigationItem.identify("资料空间", codex: true) == "library")
        #expect(NavigationItem.identify("Projects Beta", codex: false) == "projects")
        #expect(NavigationItem.identify("Search", codex: true) == nil)
        #expect(NavigationItem.identify("My private chat", codex: false) == nil)
        let items = ["home", "library", "schedule", "plugins", "review", "sites"].map {
            NavigationItem(id: $0, label: $0, selected: $0 == "home")
        }
        let snapshot = NavigationSnapshot(token: .init(), items: items)
        #expect(!snapshot.fitsLeft(height: 440))
        #expect(snapshot.fitsLeft(height: 800))
    }

    @MainActor @Test func externalMouseKeepsTheButtonAndPositionThroughADrag() {
        let surface = DesktopSurface()
        surface.trackpad = true
        var pending = PendingInput()
        surface.send = { pending.append($0) }

        let start = CGPoint(x: 0.25, y: 0.5)
        let end = CGPoint(x: 0.75, y: 0.875)
        surface.hardwarePointer("move", at: start)
        surface.hardwarePointer("down", at: start, button: 1)
        surface.hardwarePointer("drag", at: CGPoint(x: 0.5, y: 0.75), button: 1)
        surface.hardwarePointer("drag", at: end, button: 1)
        surface.hardwarePointer("up", at: end, button: 1)

        let events = pending.take()
        #expect(surface.location == end)
        #expect(events.map(\.kind) == ["move", "down", "drag", "up"])
        #expect(events.map(\.button) == [0, 1, 1, 1])
        #expect(events.map(\.x) == [0.25, 0.25, 0.75, 0.75])
        #expect(events.map(\.y) == [0.5, 0.5, 0.875, 0.875])
    }

    @Test func doubleTapPinsBothSecondClickEdgesAndStartsANewPair() {
        var clicks = ClickSequence()
        let size = CGSize(width: 512, height: 256)
        let first = CGPoint(x: 0.5, y: 0.5)
        let second = CGPoint(x: 0.5078125, y: 0.5078125)
        let third = CGPoint(x: 0.515625, y: 0.515625)

        let firstClick = clicks.click(at: first, time: 1, size: size, button: 0)
        let secondClick = clicks.click(at: second, time: 1.1, size: size, button: 0)
        let thirdClick = clicks.click(at: third, time: 1.2, size: size, button: 0)
        #expect((firstClick + secondClick + thirdClick).map(\.kind) == ["down", "up", "down", "up", "down", "up"])
        #expect(secondClick.map(\.x) == [0.5, 0.5])
        #expect(secondClick.map(\.y) == [0.5, 0.5])
        #expect(thirdClick.map(\.x) == [0.515625, 0.515625])
        #expect(thirdClick.map(\.y) == [0.515625, 0.515625])
    }

    // #12 单指直接滑动应滚动指下页面，触控板和放大视野保留各自的移动方式。
    @Test func singleFingerScrollsOnlyInDirectFitMode() {
        #expect(SingleFingerAction.resolve(trackpad: false, zoom: 1) == .scroll)
        #expect(SingleFingerAction.resolve(trackpad: true, zoom: 1) == .pointer)
        #expect(SingleFingerAction.resolve(trackpad: true, zoom: 2) == .pointer)
        #expect(SingleFingerAction.resolve(trackpad: false, zoom: 2) == .pan)
    }

    // #14 I05、F04 鼠标的滚动量不能把指针从分栏右侧推到左侧或从黑边推入画面。
    @MainActor @Test func wheelUsesPointerWhileFingerUsesContactOrigin() {
        let surface = DesktopSurface()
        surface.bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let here = CGPoint(x: 404, y: 300)
        let delta = CGPoint(x: 16, y: 25)
        let pointer = CGPoint(x: 404.0 / 800, y: 0.5)
        #expect(surface.scrollOrigin(at: here, delta: delta, hardware: true) == pointer)
        #expect(surface.scrollOrigin(at: here, delta: delta, hardware: false) == CGPoint(x: 388.0 / 800, y: 0.45))
        #expect(surface.scrollOrigin(at: CGPoint(x: 404, y: 565), delta: delta, hardware: true) == nil)
        surface.trackpad = true
        #expect(surface.scrollOrigin(at: here, delta: delta, hardware: true) == pointer)
        surface.hardwarePointer("move", at: CGPoint(x: 0.25, y: 0.6))
        #expect(surface.scrollOrigin(at: here, delta: delta, hardware: false) == CGPoint(x: 0.25, y: 0.6))
        #expect(surface.scrollOrigin(at: here, delta: delta, hardware: true) == pointer)
    }

    @Test func differentScrollTargetsKeepTheirOwnDeltas() {
        var queue = PendingInput()
        queue.append([DesktopInput(t: "scroll", x: 0.2, y: 0.3, dx: 0, dy: -4)])
        queue.append([DesktopInput(t: "scroll", x: 0.8, y: 0.3, dx: 0, dy: 9)])
        let sent = queue.take()
        #expect(sent.map(\.x) == [0.2, 0.8])
        #expect(sent.map(\.dy) == [-4, 9])
    }

    @Test func scrollDoesNotCoalesceAcrossAKeyboardShortcut() {
        var pending = PendingInput()
        pending.append([DesktopInput(t: "scroll", x: 0.25, y: 0.5, dx: -7, dy: 4)])
        pending.append([DesktopInput(t: "scroll", x: 0.25, y: 0.5, dx: 2, dy: 3)])
        pending.append(DesktopInput.key(6, mods: 2))
        pending.append([DesktopInput(t: "scroll", x: 0.75, y: 0.5, dx: 3, dy: -6)])

        let events = pending.take()
        #expect(events.map(\.t) == ["scroll", "key", "key", "scroll"])
        #expect(events.map(\.down) == [nil, true, false, nil])
        #expect(events.map(\.dx) == [-5, nil, nil, 3])
        #expect(events.map(\.dy) == [7, nil, nil, -6])
        #expect(events.map(\.x) == [0.25, nil, nil, 0.75])
    }

    @Test(arguments: ["magnify", "rotate"])
    func remoteGesturePacketsRetainPhaseCoordinatesAndSignedDeltas(type: String) throws {
        let deltas = type == "magnify" ? [0.0, 0.25, -0.125, 0.0] : [0.0, 10.0, -5.0, 0.0]
        let phases = ["begin", "change", "change", "end"]
        var pending = PendingInput()
        for (phase, delta) in zip(phases, deltas) {
            pending.append([DesktopInput(t: type, kind: phase, x: 0.25, y: 0.75, dx: delta)])
        }

        let packets = try pending.take().map { event in
            let bytes = try event.packet()
            #expect(bytes.first == 0x10)
            return try #require(JSONSerialization.jsonObject(with: bytes.dropFirst()) as? [String: Any])
        }
        #expect(packets.compactMap { $0["kind"] as? String } == phases)
        #expect(packets.compactMap { $0["dx"] as? Double } == deltas)
        #expect(packets.allSatisfy {
            $0["t"] as? String == type && $0["x"] as? Double == 0.25 && $0["y"] as? Double == 0.75
        })
    }

    @Test func shortcutsWithTheSameKeyCanBeHiddenIndependently() {
        let interrupt = DesktopShortcut(code: 6, mods: 2)
        let copy = DesktopShortcut(code: 6, mods: 8)
        let saved = DesktopShortcut.encode([interrupt, copy])

        let visible = DesktopShortcut.visible(saved, hidden: DesktopShortcut.encode([interrupt]))
        #expect(visible.map(\.title) == ["⌘C"])
        let events = visible.flatMap(\.events)
        #expect(events.map(\.code) == [6, 6])
        #expect(events.map(\.mods) == [8, 8])
        #expect(events.map(\.down) == [true, false])
        #expect(DesktopShortcut.visible(saved, hidden: "") == [interrupt, copy])
    }

    @Test func sendingMultilineChineseDraftAndPressingReturnRemainSeparateActions() throws {
        var draft = PromptDraft()
        draft.text = PromptText.append(["    print(\"保留缩进\")", "继续执行"], to: "请检查下面的代码")
        var pending = PendingInput()
        let submission = draft.enqueue()
        pending.append([try #require(submission)])

        #expect(pending.events.map(\.t) == ["text"])
        #expect(pending.events.map(\.msg) == ["请检查下面的代码\n    print(\"保留缩进\")\n继续执行"])

        pending.append(DesktopInput.key(40))
        let events = pending.take()
        #expect(events.map(\.t) == ["text", "key", "key"])
        #expect(events.map(\.code) == [nil, 40, 40])
        #expect(events.map(\.down) == [nil, true, false])
    }
}

extension DesktopInteractionTests {
    // #14 E13 要等独立渲染层就绪，复用旧画面的重连也需要新的就绪事件。
    @MainActor @Test func rendererSignalsFirstPictureOncePerSession() async throws {
        let surface = DesktopSurface()
        surface.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        var count = 0
        let reasons: [PictureTiming.Reason] = [.initial, .display, .resume]
        for (index, reason) in reasons.enumerated() {
            let session = index + 1
            var progress: [PictureTiming] = []
            var ready: DesktopInput?
            surface.pictureProgress = { progress.append($0) }
            surface.waitForPicture(reason, at: .now)
            surface.markPicture(.received, at: .now)
            let finish = {
                count += 1
                ready = surface.readyEvent()
            }
            if reason == .resume { surface.resumePicture = finish }
            else { surface.firstPicture = finish }
            var image: CVPixelBuffer?
            let result = CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
            try #require(result == kCVReturnSuccess)
            let buffer = try #require(image)
            var description: CMVideoFormatDescription?
            try #require(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                formatDescriptionOut: &description) == noErr)
            var sample: CMSampleBuffer?
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
            let format = try #require(description)
            try #require(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer,
                formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr)
            let frame = VideoFrame(sample: try #require(sample), size: surface.frame.size)
            #expect(count == session - 1)
            try #require(surface.show(frame, scale: 1))
            let end = ContinuousClock.now + .seconds(3)
            while count < session && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
            #expect(count == session)
            #expect(progress.count == 2)
            #expect(progress.first?.received != nil && progress.first?.enqueued == nil)
            #expect(progress.last?.enqueued != nil && progress.last?.renderer == nil)
            let timingResult = try #require(ready?.picture)
            #expect(timingResult.reason == reason && timingResult.renderer != nil && timingResult.ready != nil)
            #expect(ready?.t == "pictureReady")
            surface.suspendInput()
            #expect(surface.pictureTiming == nil)
        }
    }
}

extension DesktopInteractionTests {
    // #14 F05 切到触控板后，本机鼠标的下一次移动必须更新手机的相对起点。
    @MainActor @Test func trackpadFollowsPhysicalMouseAndLeavesSharedScreen() throws {
        let surface = DesktopSurface()
        surface.trackpad = true
        func cursor(_ json: String) throws {
            surface.updateCursor(try JSONDecoder().decode(DesktopUpdate.self, from: Data(json.utf8)))
        }
        try cursor(#"{"t":"cursor","x":0.25,"y":0.75,"visible":true}"#)
        #expect(surface.location == CGPoint(x: 0.25, y: 0.75))
        try cursor(#"{"t":"cursor","x":0.375,"y":0.125,"visible":true}"#)
        #expect(surface.location == CGPoint(x: 0.375, y: 0.125))
        try cursor(#"{"t":"cursor","visible":false}"#)
        #expect(surface.location == nil)
    }
}

extension DesktopInteractionTests {
    @Test func pointerAndScrollScaleIndependentlyAndInvertOnlyOnce() {
        let delta = CGPoint(x: 6, y: -12)
        let defaults = PointerMotion()
        #expect(defaults.pointer(delta) == delta && defaults.scroll(delta) == delta)
        var motion = PointerMotion(pointerRate: .slow, scrollRate: .quick, natural: false)
        #expect(motion.pointer(delta) == CGPoint(x: 3, y: -6))
        #expect(motion.scroll(delta) == CGPoint(x: -9, y: 18))
        motion.natural = true
        #expect(motion.scroll(delta) == CGPoint(x: 9, y: -18))
    }

    // #17 等待恢复画面时，应用栏和画布的操作都不能排队后补发。
    @MainActor @Test func inputResumesOnlyAfterTheMatchingPicture() async throws {
        let channel = InputChannel()
        channel.generation = 5
        channel.submit([ViewerPause.event(id: 3, active: false)])
        channel.submit([DesktopInput(t: "text", msg: "discard")])
        channel.submit([ViewerPause.event(id: 3, active: true)])
        var timing = PictureTiming(reason: .resume)
        _ = timing.mark(.received, ms: 4)
        channel.reportPicture(timing, generation: 6)
        #expect(channel.generation == 5)
        channel.pictureResumed(id: 2)
        channel.submit([DesktopInput(t: "apps", kind: "activate")])
        channel.pictureResumed(id: 3)
        channel.submit([DesktopInput(t: "cursorSync", down: true)])
        do {
            try await channel.drain { events in
                #expect(events.map(\.t) == ["viewerActive", "viewerActive", "pictureProgress", "cursorSync"])
                #expect(events.map(\.generation) == [5, 5, 6, 5])
                throw CancellationError()
            }
        } catch is CancellationError {}
    }

    @MainActor @Test func cursorRepliesMustFollowLatestPointerOrModeChange() {
        let channel = InputChannel()
        channel.submit([DesktopInput(t: "cursorSync", down: true)])
        let initial = channel.cursorSequence
        channel.submit([.pointer("move", .zero), .pointer("move", CGPoint(x: 0.25, y: 0.5))])
        #expect(channel.cursorSequence == initial + 2)
        channel.submit(DesktopInput.key(40))
        #expect(channel.cursorSequence == initial + 2)
        channel.submit([DesktopInput(t: "cursorSync", down: false)])
        #expect(channel.cursorSequence == initial + 3)
    }
}

@Suite struct DesktopCaretTests {
    @Test func onlyCurrentReadySessionCanMoveAndFocusLossRequiresRetry() throws {
        var session = DesktopCaret(id: 86)
        #expect(session.begin(bundle: "app").msg == "app")
        session.receive(id: 85, kind: "ready")
        #expect(session.move(1, unit: .word, extending: false) == nil)
        session.receive(id: 86, kind: "ready")
        session.receive(id: 86, kind: "unavailable")
        let event = try #require(session.move(-8, unit: .character, extending: true))
        #expect(event.code == -4 && event.kind == "character" && event.down == true && event.t0 == 86)
        session.receive(id: 86, kind: "changed")
        session.receive(id: 86, kind: "ready")
        #expect(session.move(1, unit: .line, extending: true) == nil)
    }

    @Test func dragCarriesSmallMovementsAndReversesWithoutExtraTravel() {
        var drag = CaretDrag()
        #expect(drag.steps(translation: 10) == 0)
        #expect(drag.steps(translation: 17) == 1)
        #expect(drag.steps(translation: 63) == 2)
        #expect(drag.steps(translation: 47) == -1)
        #expect(drag.steps(translation: 47) == 0)
    }
}
