import Metal
import Foundation
import Testing
import Network
import VideoToolbox

@Suite(.serialized) struct MacDesktopTests {
    private let image = CGSize(width: 5120, height: 2880)
    private let view = CGSize(width: 1280, height: 800)

    @Test func cableRequiresOnlyThunderboltMembers() {
        let inventory = """
        bridge0: flags
            member: en1 flags
            member: en3 flags
        bridge1: flags
            member: en1 flags
            member: en0 flags
        bridge2: flags
        """
        #expect(CablePath.bridges(inventory, ports: ["en1", "en3"]) == ["bridge0"])
        #expect(CablePath.bridges(inventory, ports: []).isEmpty)
    }

    @Test func letterboxAndNegativeOrigin() throws {
        #expect(MacDesktop.point(CGPoint(x: 10, y: 30), view: view, image: image, clamp: false) == nil)
        let top = MacDesktop.point(CGPoint(x: 0, y: 760), view: view, image: image, clamp: false)
        #expect(top == .zero)
        let corner = try #require(MacDesktop.point(CGPoint(x: 1290, y: 32), view: view, image: image, clamp: true))
        #expect(corner == CGPoint(x: 1, y: 1))
        let bounds = CGRect(x: -2560, y: -120, width: 2560, height: 1440)
        #expect(InputMapping.position(.pointer("up", corner), bounds: bounds) == CGPoint(x: -1, y: 1319))
    }

    @Test func requestedDisplayMustBePermittedAtNativeScale() {
        let bounds = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let physical = DesktopDisplay(id: 1, name: "A", bounds: bounds, scale: 2, main: true)
        let virtual = DesktopDisplay(id: 2, name: "B", bounds: bounds, scale: 2, main: false)
        let changed = DesktopDisplay(id: 2, name: "B", bounds: bounds, scale: 1, main: false)
        #expect(!MacDesktop.canShare(2, in: [physical]))
        #expect(!MacDesktop.canShare(2, in: [physical, changed]))
        #expect(MacDesktop.canShare(2, in: [physical, virtual]))
    }

    // 提供 5K 屏只开放这一块。其他副屏与普通连接的范围不变。
    @MainActor @Test func providedDisplayDoesNotOpenOtherDisplays() throws {
        let bounds = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let items = (1...3).map { DesktopDisplay(id: $0, name: "\($0)", bounds: bounds, scale: 2, main: $0 == 1) }
        let screens = HostScreens(items: items) { _, _, _, _ in throw LinkError.missingVideo }
        #expect(screens.available(allowOthers: false).map(\.id) == [1])
        #expect(screens.available(allowOthers: false, granted: 2).map(\.id) == [1, 2])
        #expect(screens.available(allowOthers: true).map(\.id) == [1, 2, 3])
        var route = DisplayRoute()
        _ = try route.choose(items, requested: 2)
        #expect(route.permitsOutput(1, allowOthers: false, granted: 2) { 1 })
        #expect(!route.permitsOutput(1, allowOthers: false) { 1 })
        #expect(!route.permitsOutput(1, allowOthers: false, granted: 3) { 1 })
    }

    // 主屏和它的镜像一起转到 5K 屏，独立副屏不受影响。
    @Test func mirrorMovesOnlyTheMainDisplay() {
        #expect(DesktopMirror.members(main: 1, target: 9, mirrors: [1: 0, 2: 1, 3: 0]) == [1, 2])
        #expect(DesktopMirror.members(main: 9, target: 9, mirrors: [1: 0]).isEmpty)
        #expect(DesktopMirror.members(main: 9, target: 9, mirrors: [:]).isEmpty)
    }

    @Test func thunderboltNeverFallsBackByItself() {
        #expect(MacDesktop.mayReconnect(wired: true, cable: true))
        #expect(!MacDesktop.mayReconnect(wired: true, cable: false))
        #expect(MacDesktop.mayReconnect(wired: false, cable: false))
        #expect(MacDesktop.mayReconnect(wired: false, cable: true))
    }

    @Test func controlsAppearOnlyAtTopCenter() {
        #expect(MacDesktop.summonsControls(CGPoint(x: 640, y: 800), view: view))
        #expect(MacDesktop.summonsControls(CGPoint(x: 500, y: 798), view: view))
        #expect(!MacDesktop.summonsControls(CGPoint(x: 640, y: 790), view: view))
        #expect(!MacDesktop.summonsControls(CGPoint(x: 100, y: 800), view: view))
        #expect(!MacDesktop.summonsControls(CGPoint(x: 640, y: 830), view: view))
    }

    @Test func pausePolicyPreservesMobileDeadline() {
        let now = ContinuousClock.now
        var mac = ViewerPause(), mobile = ViewerPause()
        #expect(mac.begin(id: 3, at: now, sustained: true) == true)
        #expect(mobile.begin(id: 3, at: now) == true)
        #expect(mobile.expired(at: now + .seconds(8)))
        #expect(!mac.resume(id: 4, at: now + .seconds(50)) == true)
        #expect(mac.resume(id: 3, at: now + .seconds(50)) == true)
        #expect(!mac.paused)
    }

    // #49 雷雳会话切走桌面时视频不间断。重复通知不重复发送，回来后不需要重新等首帧。
    @Test func leavingDesktopKeepsCableVideoRunning() {
        var presence = DesktopPresence()
        func update(_ visible: Bool, now: Int = 1) -> DesktopPresence.Action? {
            presence.update(visible: visible, continuous: true, pausable: true, now: now)
        }
        #expect(update(true) == nil)
        #expect(update(false) == .leave)
        #expect(presence.streaming && !presence.active)
        #expect(update(false, now: 2) == nil)
        #expect(update(true) == .enter)
        #expect(presence.active)
        #expect(update(true) == nil)
        let unknown = presence.resumed(1)
        #expect(!unknown)
    }

    // #49 局域网与旧版主机沿用暂停。旧编号的恢复回执无效，恢复途中又切走时重新暂停。
    @Test func leavingDesktopPausesOtherConnections() {
        var presence = DesktopPresence()
        func update(_ visible: Bool, now: Int, pausable: Bool = true) -> DesktopPresence.Action? {
            presence.update(visible: visible, continuous: false, pausable: pausable, now: now)
        }
        #expect(update(false, now: 1, pausable: false) == nil)
        #expect(presence.active)
        #expect(update(false, now: 3) == .pause(3))
        #expect(!presence.streaming)
        #expect(update(false, now: 4) == nil)
        #expect(update(true, now: 5) == .resume(3))
        #expect(update(true, now: 6) == nil)
        let mismatched = presence.resumed(4)
        #expect(!mismatched)
        let missing = presence.resumed(nil)
        #expect(!missing)
        #expect(update(false, now: 7) == nil)
        let resumed = presence.resumed(3)
        #expect(resumed)
        #expect(update(false, now: 8) == .pause(8))
    }

    // #49 切回时先重画保留的旧画面。只有恢复后的新画面显示出来才重新开放控制。
    @Test func retainedPictureDoesNotConfirmResume() {
        var state = DesktopPresentation()
        state.receive(confirm: true)
        let first = state.serial
        state.cancelConfirmation()
        let cancelled = state.confirm(first)
        #expect(!cancelled)
        state.receive(confirm: true)
        let retained = state.confirm(first)
        #expect(!retained)
        state.receive(confirm: false)
        #expect(state.awaitsConfirmation)
        let fresh = state.confirm(state.serial)
        #expect(fresh)
        let repeated = state.confirm(state.serial)
        #expect(!repeated)
    }

    // #49 离开期间远端画面变化后静止，切回时重画的最新画面若被系统丢弃，必须再画一次。
    @Test func droppedLatestPictureIsRedrawn() {
        var state = DesktopPresentation()
        state.receive(confirm: false)
        let latest = state.serial
        let lost = state.missed(latest)
        #expect(lost)
        state.request()
        let queued = state.missed(latest)
        #expect(!queued)
        state.receive(confirm: false)
        let older = state.missed(latest)
        #expect(!older)
    }

    @MainActor @Test func nativeKeyAndMomentumStayInsideInjectedSink() throws {
        var events = [CGEvent]()
        let input = RemoteInput(post: { events.append($0) }, now: { 0 })
        let bounds = CGRect(origin: .zero, size: image)
        var key = DesktopInput(t: "key", code: 0, down: true, mods: 0)
        key.virtualKey = 102
        input.handle(key, in: bounds)
        #expect(events.first?.getIntegerValueField(.keyboardEventKeycode) == 102)
        input.handle(.pointer("down", .zero), in: bounds)
        let held = input.release()
        #expect(held.keys == 1 && held.buttons == 1)
        var scroll = DesktopInput(t: "scroll", x: 0.1, y: 0.2, dx: 0, dy: 0)
        scroll.scrollPhase = 0
        scroll.momentumPhase = 3
        input.handle(scroll, in: bounds)
        #expect(events.last?.getIntegerValueField(.scrollWheelEventMomentumPhase) == 3)
    }

    private func pixels(_ value: Int32) throws -> DesktopPixels {
        let image = try DesktopTiles.makeBuffer()
        CVPixelBufferLockBaseAddress(image, [])
        memset(CVPixelBufferGetBaseAddress(image), value, CVPixelBufferGetDataSize(image))
        CVPixelBufferUnlockBaseAddress(image, [])
        return DesktopPixels(buffer: image)
    }

    private func same(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        return (0..<DesktopTiles.height).allSatisfy {
            memcmp(CVPixelBufferGetBaseAddress(a)! + $0 * CVPixelBufferGetBytesPerRow(a),
                   CVPixelBufferGetBaseAddress(b)! + $0 * CVPixelBufferGetBytesPerRow(b), DesktopTiles.width * 4) == 0
        }
    }

    @Test func strictDoesNotCreateVideoToolboxSession() throws {
        let normal = MacDesktop.hello(wired: false, fiveK: false, lossless: true)
        #expect(normal.v == 1 && normal.lossless == false)
        #expect(VideoMode(source: view, request: normal).desktopLossless == nil)
        let hello = MacDesktop.hello(wired: true, fiveK: true, lossless: true)
        #expect(hello.v == 2 && hello.cableOnly == true)
        let mode = VideoMode(source: view, request: hello)
        let encoder = try HEVCEncoder(mode: mode, prepare: { _, _ in Issue.record("无损路径不创建 HEVC"); return nil },
            output: { _, done in done() }, fail: { Issue.record("编码失败") })
        #expect(encoder.profile == .tiles)
        #expect(mode.width == 5120 && mode.height == 2880)
    }

    @Test func captureCoalescesOnlyWithinOneRun() throws {
        var batch = CaptureBatch<Int>()
        let firstWork = batch.submit(1, complete: true)
        let first = try #require(firstWork)
        let merged = batch.submit(2, complete: true)
        #expect(merged == nil)
        let interruptionWork = batch.submit(0, complete: false)
        let interruption = try #require(interruptionWork)
        let resumedWork = batch.submit(3, complete: true)
        let resumed = try #require(resumedWork)
        #expect(first() == 2)
        #expect(interruption() == 0)
        #expect(resumed() == 3)
        let followingWork = batch.submit(4, complete: true)
        let following = try #require(followingWork)
        #expect(following() == 4)
    }

    @Test func presentationMergesRequestsUntilADrawableIsFree() {
        var state = DesktopPresentation()
        state.request()
        let started = state.begin()
        #expect(started)
        state.request()
        let duplicate = state.begin()
        #expect(!duplicate)
        state.acquired(valid: true)
        state.submitted()
        let stale = state.begin()
        #expect(!stale)
        state.request()
        let second = state.begin()
        #expect(second)
        state.acquired(valid: true)
        state.submitted()
        state.request()
        let saturated = state.begin()
        #expect(!saturated)
        state.finished(callbackDelay: 0.0005)
        let resumed = state.begin()
        #expect(resumed)
        state.acquired(valid: false)
        let retried = state.begin()
        #expect(retried)
    }

    // #14 原生 5K 可提交更新的第三帧，缩放显示保持双帧限制。
    @Test func nativePresentationAllowsOneReplacement() {
        var state = DesktopPresentation()
        for _ in 0..<2 {
            state.request()
            let ready = state.begin(native5K: true)
            #expect(ready)
            state.acquired(valid: true)
            state.submitted()
        }
        state.request()
        let scaled = state.begin(native5K: false)
        #expect(!scaled)
        let replacement = state.begin(native5K: true)
        #expect(replacement)
        state.acquired(valid: true)
        state.submitted()
        state.request()
        let fourth = state.begin(native5K: true)
        #expect(!fourth)
        state.finished(callbackDelay: 0)
        let resumed = state.begin(native5K: true)
        #expect(resumed)
    }

    // #14 合成变慢时按显示刷新周期合并请求。被替换帧的回调不应立即取消限速。
    @Test func displayPacingSpansDiscardedFramesAndExpires() {
        var state = DesktopPresentation()
        state.submitted()
        state.submitted()
        #expect(!state.followsDisplay(at: 1))
        state.finished(callbackDelay: 0.004, now: 1)
        #expect(state.followsDisplay(at: 1.01))
        state.finished(callbackDelay: 0, now: 1.02)
        #expect(state.followsDisplay(at: 1.1))
        #expect(!state.followsDisplay(at: 1.25))
    }

    // #14 呈现通知滞后时补位，通知恢复后立即收紧等待队列。
    @Test func delayedPresentationCanRefillOneExtraSlot() {
        var state = DesktopPresentation()
        for _ in 0..<2 {
            state.request()
            let started = state.begin()
            #expect(started)
            state.acquired(valid: true)
            state.submitted()
        }
        state.finished(callbackDelay: 0.005)
        state.request()
        let next = state.begin()
        #expect(next)
        state.acquired(valid: true)
        state.submitted()
        state.request()
        let refill = state.begin()
        #expect(refill)
        state.acquired(valid: true)
        state.submitted()
        state.finished(callbackDelay: 0.0005)
        state.request()
        let excess = state.begin()
        #expect(!excess)
    }

    @Test func wiredBandNegotiation() {
        var hello = MacDesktop.hello(wired: true, fiveK: true)
        #expect(VideoMode(source: image, request: hello).bandFrames)
        hello.bandFrames = nil
        #expect(!VideoMode(source: image, request: hello).bandFrames)
        for (wired, fiveK) in [(false, true), (true, false)] {
            var other = MacDesktop.hello(wired: wired, fiveK: fiveK)
            #expect(other.bandFrames == nil)
            other.bandFrames = true
            #expect(!VideoMode(source: image, request: other).bandFrames)
        }
    }

    // 5K 屏按 120 Hz 采集，主窗口显示的帧率以两端中较低的为准。
    @Test func frameRateFollowsTheSlowerSide() throws {
        let hello = MacDesktop.hello(wired: true, fiveK: true)
        let mode = VideoMode(source: image, request: hello, refresh: 120)
        #expect(mode.refresh == 120 && mode.fps == 60)
        #expect(VideoMode(source: image, request: hello, refresh: 0).refresh == nil)
        #expect(VideoMode(source: image, request: MacDesktop.hello(wired: false, fiveK: true), refresh: 120).refresh == nil)
        let encoder = try HEVCEncoder(mode: mode, output: { _, done in done() }, fail: { Issue.record("编码失败") })
        #expect(encoder.settings.fps == 120)
        encoder.stop()
        #expect(MacDesktop.rate(host: 120, screen: 60) == 60)
        #expect(MacDesktop.rate(host: 120, screen: 120) == 120)
        #expect(MacDesktop.rate(host: 60, screen: 120) == 60)
        #expect(MacDesktop.rate(host: 120, screen: nil) == 120)
        #expect(MacDesktop.rate(host: nil, screen: 60) == nil)
    }

    @Test func bandsOnlyRetryNewestAndIgnoreStaleReceipts() {
        var window = DesktopBands.Window()
        func time(_ i: Int64) -> CMTime { CMTime(value: i, timescale: 60) }
        #expect(window.begin(time(1)) == 1)
        #expect(window.begin(time(2)) == 2)
        #expect(window.begin(time(3)) == nil)
        #expect(window.begin(time(4)) == nil)
        #expect(window.acknowledge(80) == nil)
        #expect(window.acknowledge(1) == time(4))
        #expect(window.begin(time(4)) == 3)
        window.reset()
        #expect(window.begin(time(5)) == 4)
        #expect(window.acknowledge(3) == nil)
    }

    @Test func bandsRebuildScrollingPixelsAndRequireReference() throws {
        func page(_ offset: Int) throws -> CVPixelBuffer {
            let buffer = try pixels(0).buffer
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let base = CVPixelBufferGetBaseAddress(buffer)!
            for y in 0..<DesktopTiles.height {
                let line = base + y * CVPixelBufferGetBytesPerRow(buffer)
                memset(line, Int32((y + offset) % 251), DesktopBands.row)
            }
            arc4random_buf(base, DesktopBands.row * 48)
            return buffer
        }
        let first = try page(0), next = try page(9)
        let writer = DesktopBands.Writer(splits: true), reader = DesktopBands.Reader()
        func rebuild(_ packets: [Data]) throws -> CVPixelBuffer {
            for packet in packets.dropLast() {
                #expect(packet.count <= DesktopTiles.limit)
                let partial = try reader.consume(packet)
                #expect(partial == nil)
            }
            let last = try #require(packets.last)
            return try #require(try reader.consume(last))
        }
        let full = try #require(try writer.encode(first, id: 1))
        #expect(full.count > 1)
        let original = try rebuild(full)
        let delta = try #require(try writer.encode(next, id: 2))
        let scrolled = try rebuild(delta)
        #expect(same(first, original))
        #expect(same(next, scrolled))
        let repeatFrame = try #require(try writer.encode(next, id: 3))
        #expect(repeatFrame.count == 1)
        #expect(repeatFrame[0].count == DesktopBands.header + DesktopBands.count * 4)
        #expect(throws: LinkError.malformed) { try DesktopBands.Reader().consume(repeatFrame[0]) }
        #expect(throws: LinkError.malformed) { try reader.consume(repeatFrame[0].dropLast()) }
        let restored = try rebuild(repeatFrame)
        #expect(same(next, restored))
        #expect(try writer.encode(first, id: 4, limit: 64) == nil)
        let fresh = try #require(try writer.encode(next, id: 5))
        let rebuilt = try rebuild(fresh)
        #expect(same(next, rebuilt))
    }

    /// 不动的侧栏旁有一块带纹理的内容，按给定位移摆放。
    private func scene(_ seed: [UInt32], x: Int, y: Int) throws -> CVPixelBuffer {
        let buffer = try pixels(240).buffer
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)), stride = CVPixelBufferGetBytesPerRow(buffer)
        try seed.withUnsafeBytes { bytes in
            let source = try #require(bytes.baseAddress)
            for row in 0..<1000 {
                memcpy(base + (row + 300) * stride, source + row * 2400, 2400)
                memcpy(base + (row + y) * stride + x * 4, source + row * 9600, 9600)
            }
        }
        return buffer
    }

    // #50 拖动窗口和局部滚动只移动画面的一部分，内容应从上一帧取用，不重新发送。
    @Test(arguments: [(0, 37), (23, 14), (-131, -9), (0, -700)]) func movedContentIsReusedExactly(dx: Int, dy: Int) throws {
        let seed = (0..<2_400_000).map { UInt32(truncatingIfNeeded: $0 &* 2_654_435_761) }
        let first = try scene(seed, x: 1500, y: 900), moved = try scene(seed, x: 1500 + dx, y: 900 + dy)
        for splits in [true, false] {
            let writer = DesktopBands.Writer(splits: splits), reader = DesktopBands.Reader()
            var shown: CVPixelBuffer?
            for packet in try #require(try writer.encode(first, id: 1)) { shown = try reader.consume(packet) }
            #expect(same(first, try #require(shown)))
            let whole = writer.size
            for packet in try #require(try writer.encode(moved, id: 2)) { shown = try reader.consume(packet) }
            #expect(same(moved, try #require(shown)))
            if splits { #expect(writer.size * 4 < whole) }
        }
    }

    // #50 分单元的条带只发给声明支持的观看端。来源越界、取法未知或缺少上一帧时拒绝。
    @Test func splitBandsValidateSourcesAndNegotiate() throws {
        let seed = (0..<2_400_000).map { UInt32(truncatingIfNeeded: $0 &* 2_654_435_761) }
        let first = try scene(seed, x: 1500, y: 900), moved = try scene(seed, x: 1523, y: 914)
        func records(_ splits: Bool) throws -> (first: [Data], next: [Data]) {
            let writer = DesktopBands.Writer(splits: splits)
            return (try #require(try writer.encode(first, id: 1)), try #require(try writer.encode(moved, id: 2)))
        }
        func fields(_ packet: Data) -> [(at: Int, value: Int)] {
            var result = [(Int, Int)](), at = DesktopBands.header
            while at < packet.count {
                let value = packet[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
                result.append((at, value))
                let size = value & ~DesktopBands.split
                at += 4 + (size > DesktopBands.length && value & DesktopBands.split == 0 ? 0 : size)
            }
            return result
        }
        #expect(try records(false).next.allSatisfy { fields($0).allSatisfy { $0.value & DesktopBands.split == 0 } })
        let sent = try records(true)
        let index = try #require(sent.next.firstIndex { fields($0).contains { $0.value & DesktopBands.split != 0 } })
        let start = try #require(fields(sent.next[index]).first { $0.value & DesktopBands.split != 0 }).at + 4
        #expect(throws: LinkError.malformed) { for packet in sent.next { _ = try DesktopBands.Reader().consume(packet) } }
        for damage in [{ (d: inout Data) in d[start] = 0x7F }, { d in d[start + 2] = 0x80 }, { d in d[start + DesktopBands.map] = 0xFF }] {
            let reader = DesktopBands.Reader()
            for packet in sent.first { _ = try reader.consume(packet) }
            var records = sent.next
            damage(&records[index])
            #expect(throws: LinkError.malformed) { for packet in records { _ = try reader.consume(packet) } }
        }
        #expect(MacDesktop.hello(wired: true, fiveK: true).bandCells == true)
        #expect(MacDesktop.hello(wired: false, fiveK: true).bandCells == nil)
    }

    // #50 完整画面和偶发的大变化保持无损。只有连续超出预算才改用视频。
    @Test func onlySustainedChangeUsesVideo() {
        var policy = BandPolicy()
        let large = BandPolicy.budget + 1
        policy.sent(bytes: large * 3, complete: true)
        policy.sent(bytes: large, complete: false)
        #expect(policy.limit == .max)
        policy.sent(bytes: 100, complete: false)
        policy.sent(bytes: large, complete: false)
        #expect(policy.limit == .max)
        policy.sent(bytes: large, complete: false)
        #expect(policy.limit == BandPolicy.budget)
        policy.settle()
        #expect(policy.phase == .lossless)
        policy.exceeded()
        #expect(policy.phase == .video)
        let checks = (0..<16).map { _ in policy.check() }
        #expect(checks.indices.filter { checks[$0] == .remember } == [6, 14])
        #expect(checks.indices.filter { checks[$0] == .measure } == [7, 15])
        policy.settle()
        #expect(policy.phase == .settling)
        policy.reset()
        #expect(policy.phase == .lossless && policy.limit == .max)
    }

    // #50 带照片的桌面首帧远超单帧预算，旧版会就此停在视频编码。持续变化停下后须等视频排空再补无损画面。
    @Test func deliveryReturnsToLosslessAfterVideoDrains() throws {
        let queue = DispatchQueue(label: "test.bands")
        nonisolated(unsafe) var published = [[Data]](), videos = 0, drained = false
        let delivery = BandDelivery(queue: queue, strict: false, splits: true, actions: .init(
            publish: { published.append($0) }, video: { _, _ in videos += 1 }, drained: { drained },
            encoded: { _, _ in }, fail: { Issue.record("条带生成失败") }))
        let images = try (0..<4).map { _ in
            let buffer = try pixels(0).buffer
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            arc4random_buf(try #require(CVPixelBufferGetBaseAddress(buffer)), DesktopBands.row * 1200)
            return buffer
        }
        func submit(_ i: Int) {
            queue.sync {
                delivery.submit(images[i], time: CMTime(value: Int64(i), timescale: 60))
                delivery.acknowledge(i + 1)
            }
        }
        submit(0)
        #expect(published.count == 1 && videos == 0)
        submit(1)
        submit(2)
        #expect(published.count == 3 && videos == 0)
        submit(3)
        #expect(published.count == 3 && videos == 1)
        Thread.sleep(forTimeInterval: BandPolicy.still + 0.1)
        #expect(queue.sync { published.count } == 3)
        queue.sync { drained = true }
        Thread.sleep(forTimeInterval: 0.2)
        let last = try #require(queue.sync { published.count == 4 ? published.last : nil })
        let reader = DesktopBands.Reader()
        var shown: CVPixelBuffer?
        for packet in last { shown = try reader.consume(packet) }
        #expect(same(images[3], try #require(shown)))
    }

    // #50 雷雳 5K 的视频编码允许两张在途，第三张起只保留最新。局域网仍为一张。
    @Test(arguments: [true, false]) func cableVideoKeepsTwoFramesInFlight(wired: Bool) async throws {
        let mode = VideoMode(source: CGSize(width: 5120, height: 2880), request: MacDesktop.hello(wired: wired, fiveK: true))
        let (stream, sink) = AsyncStream.makeStream(of: (@Sendable () -> Void).self)
        let encoder = try HEVCEncoder(mode: mode, output: { _, done in sink.yield(done) }, fail: { Issue.record("编码失败") })
        let timeout = Task { try await Task.sleep(for: .seconds(8)); sink.finish() }
        defer { timeout.cancel(); encoder.stop() }
        #expect(encoder.profile == (wired ? .parallel : .lowLatency))
        for i in 0..<5 {
            encoder.encode(try pixels(Int32(i * 40)).buffer, time: CMTime(value: Int64(i), timescale: 60))
            try await Task.sleep(for: .milliseconds(2))
        }
        var waiting = stream.makeAsyncIterator()
        var held = [@Sendable () -> Void]()
        for _ in 0..<(wired ? 2 : 1) { held.append(try #require(await waiting.next())) }
        #expect(encoder.pressure.encoded == held.count)
        #expect(encoder.pressure.superseded == (wired ? 2 : 3))
        #expect(!encoder.drained)
        held.removeFirst()()
        held.append(try #require(await waiting.next()))
        #expect(encoder.pressure.encoded == (wired ? 3 : 2))
        for done in held { done() }
        #expect(encoder.drained)
    }

    @Test func nativeFrameAndSparseDeltaAreByteExact() throws {
        let first = try pixels(255), second = try pixels(255)
        CVPixelBufferLockBaseAddress(second.buffer, [])
        let address = CVPixelBufferGetBaseAddress(second.buffer)!
        let stride = CVPixelBufferGetBytesPerRow(second.buffer)
        for row in 0..<128 { arc4random_buf(address + stride * row, 512) }
        memset(address + stride * 2879 + 20476, 0, 4)
        CVPixelBufferUnlockBaseAddress(second.buffer, [])
        var writer = DesktopTiles.Writer(first, id: 1)
        let reader = DesktopTiles.Reader()
        var baseline: CVPixelBuffer?
        repeat {
            let packet = try writer.next()
            #expect(packet.count <= DesktopTiles.limit)
            baseline = try reader.consume(packet)
            if writer.index != DesktopTiles.count { #expect(baseline == nil) }
        } while writer.index < DesktopTiles.count
        let before = try #require(baseline)
        #expect(same(first.buffer, before))
        var delta = DesktopTiles.Writer(second, id: 3, previous: first, base: 1)
        let packet = try delta.next()
        #expect(packet.count < 68000)
        let rebuilt = try #require(try reader.consume(packet))
        #expect(same(second.buffer, rebuilt))
        #expect(same(first.buffer, before))
        #expect(throws: LinkError.malformed) { try DesktopTiles.Reader().consume(packet) }
        #expect(throws: LinkError.malformed) { try DesktopTiles.Reader().consume(Data([7, 3, 0, 0, 0, 1, 0, 0, 0, 0])) }
    }

    @Test(.timeLimit(.minutes(1))) func videoRoundTripAt5K() async throws {
        let mode = VideoMode(source: view, request: MacDesktop.hello(wired: true, fiveK: true))
        let (results, sink) = AsyncStream<[Data]>.makeStream()
        let encoder = try HEVCEncoder(mode: mode, output: { packets, done in sink.yield(packets); done() },
                                      fail: { sink.finish() })
        defer { encoder.stop(); sink.finish() }
        let timeout = Task { try await Task.sleep(for: .seconds(8)); sink.finish() }
        defer { timeout.cancel() }
        encoder.encode(try pixels(255).buffer, time: CMClockGetTime(CMClockGetHostTimeClock()))
        let decoder = MacDecoder()
        var events = results.makeAsyncIterator()
        let packets = try #require(await events.next())
        var output: CVPixelBuffer?
        for packet in packets { output = try decoder.consume(packet) ?? output }
        let frame = try #require(output)
        #expect(CVPixelBufferGetWidth(frame) == 5120 && CVPixelBufferGetHeight(frame) == 2880)
        print("5K HEVC profile", encoder.profile.rawValue)
    }
}

extension MacDesktopTests {
    // #81 控制端每次发送鼠标和滚轮事件都携带快照，包括全部松开时的 0。
    @MainActor @Test func pointerSnapshotsSurviveTransport() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let surface = try #require(DesktopSurface(device: device))
        var sent: [DesktopInput] = []
        surface.transmit = { sent.append($0) }
        surface.transmitPointer(.pointer("down", .zero), flags: [.command, .shift])
        surface.transmitPointer(.pointer("up", .zero), flags: [])
        surface.transmitPointer(DesktopInput(t: "scroll", x: 0, y: 0, dy: 1), flags: [.option, .control])
        let received = try sent.map { try JSONDecoder().decode(DesktopInput.self, from: $0.packet().dropFirst()) }
        #expect(received.map(\.mods) == [9, 0, 6])
    }

    // 最小化后仍会收到权限通知，重复的不可操作状态不得重复发送松键记录。
    @MainActor @Test func hidingReleasesInputOnce() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let surface = try #require(DesktopSurface(device: device))
        var releases = 0
        surface.nativeKeys = true
        surface.transmit = { if $0.t == "releaseInput" { releases += 1 } }
        surface.interactive = true
        surface.interactive = false
        surface.clear()
        surface.interactive = false
        #expect(releases == 1)
    }
}

extension MacDesktopTests {
    // #49 切走时清空画面会让滑回途中露出窗口底色。只有会话结束或换屏才清空。
    @MainActor @Test func hiddenSurfaceKeepsPictureUntilSessionEnds() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let surface = try #require(DesktopSurface(device: device))
        #expect(!surface.hasPicture)
        surface.show(try pixels(255), presented: {})
        surface.visible = false
        surface.hold()
        #expect(surface.hasPicture)
        surface.show(try pixels(0), presented: nil)
        #expect(surface.hasPicture)
        surface.clear()
        #expect(!surface.hasPicture)
    }
}

/// 经真实监听器与 HostService 传输合成帧。测试不读取钥匙串、不采集用户桌面、不向系统投递输入。
@MainActor private final class TestDisplay: HostCapture {
    let encoder: HEVCEncoder
    let bounds: CGRect
    let soundAvailable = false
    let crop: CGRect? = nil
    let delivery: TileDelivery
    var received = [Int]()
    var pauses = [Bool]()
    let image: DesktopPixels
    init(_ screen: DesktopDisplay, _ encoder: HEVCEncoder, _ callbacks: HostScreens.Callbacks) throws {
        self.encoder = encoder
        self.bounds = screen.bounds
        delivery = TileDelivery(strict: true, output: callbacks.output, fail: { callbacks.fail(.encodingFailed) })
        let buffer = try DesktopTiles.makeBuffer()
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 255, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        image = DesktopPixels(buffer: buffer)
    }
    func start() async throws { repair() }
    func stop() { delivery.reset(); encoder.stop() }
    func repair() { delivery.submit(image) }
    func setViewerPaused(_ paused: Bool) { pauses.append(paused); if paused { delivery.reset() } }
    func acknowledge(_ id: Int) { received.append(id); delivery.acknowledge(id) }
    func acknowledgeBands(_ id: Int) { Issue.record("旧图块路径不接受条带回执") }
    func setSound(_ id: Int?, opus: Bool, reply: @escaping @MainActor @Sendable (Bool) -> Void) { reply(false) }
    func setReduced(_ enabled: Bool) -> Bool { false }
    func navigationGlyphs(_ frames: [String: CGRect]) async -> [String: Data] { [:] }
    func pixels(for crop: CGRect?) -> CGSize { image.size }
    func setCrop(_ crop: CGRect?) {}
}

extension MacDesktopTests {
    enum FiveKScreen: CaseIterable { case missing, kept, removed, cable }
    @MainActor @Test(.timeLimit(.minutes(1)), arguments: FiveKScreen.allCases)
    func encryptedHostRequiresExactDisplayAndAccept(_ screen: FiveKScreen) async throws {
        let offered = screen != .missing, cable = screen == .cable
        let host = NoiseXX.Key(), viewer = NoiseXX.Key()
        let credentials = HostCredentials(secret: host.rawRepresentation, viewers: [viewer.publicKey.rawRepresentation])
        let bounds = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let main = DesktopDisplay(id: 1, name: "Main", bounds: bounds, scale: 2, main: true)
        let target = DesktopDisplay(id: 42, name: "Towa", bounds: bounds.offsetBy(dx: -2560, dy: 0), scale: 2, main: false)
        var opened: TestDisplay?
        let service = HostService(store: CredentialStore(load: { credentials }, save: { _ in }),
            activity: HostActivity { {} }, input: RemoteInput(post: { _ in Issue.record("只读连接") }, now: { 0 }),
            name: "Test", now: Date.init, captureAllowed: { true }, trusted: { false },
            pin: { Issue.record("已配对"); return "000000" }, device: { nil }, selection: { nil },
            focused: { nil }, geometry: { _ in nil }, resources: { ProcessResources(resident: 1, footprint: 1, thermal: .nominal) },
            screens: {
                HostScreens(items: [main, target]) { display, encoder, _, callbacks in
                    #expect(display == target)
                    let test = try TestDisplay(display, encoder, callbacks)
                    opened = test
                    return test
                }
            }, primaryDisplay: { 1 })
        // 主机能提供 5K 屏就允许使用这一块，不要求另外开启其他显示器。
        service.desktopID = { offered ? 42 : nil }
        service.prepareDesktop = {
            // 下方在准备期间先发一次心跳，不能被当成对屏幕的答复。
            try? await Task.sleep(for: .milliseconds(200))
            return offered ? 42 : nil
        }
        service.reclaimDesktop = { Issue.record("5K 会话沿用已有的屏幕"); return false }
        // 5K 屏刚建好时还没有壁纸，第一次读不到。
        var readings = 0
        service.wallpaper = { id in
            #expect(id == 42)
            readings += 1
            return readings == 1 ? nil : Data([1, 2, 3])
        }
        if cable { service.cableInterfaces = { ["lo0"] } }
        #expect(!service.allowsOtherDisplays)
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params, on: .any)
        listener.newConnectionHandler = { connection in Task { @MainActor in await service.accept(connection) } }
        listener.start(queue: .global())
        defer { listener.cancel(); service.stop() }
        let deadline = ContinuousClock.now + .seconds(5)
        while (listener.port?.rawValue ?? 0) == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let port = try #require(listener.port)
        try #require(port.rawValue != 0)
        let socket = DesktopSocket(.hostPort(host: "127.0.0.1", port: port))
        let timeout = Task { try await Task.sleep(for: .seconds(10)); socket.close() }
        defer { timeout.cancel(); socket.close() }
        var noise = NoiseXX(versions: MacDesktop.extended)
        try await socket.send(noise.first())
        var (third, tx, rx) = try noise.finish(await socket.receive(), identity: viewer, knownHost: host.publicKey.rawRepresentation)
        try await socket.send(third)
        let ok = try rx.open(await socket.receive())
        let auth = try JSONDecoder().decode(AuthPacket.self, from: ok.dropFirst())
        try #require(auth.t == "ok" && noise.negotiated == 2)
        let hello = MacDesktop.hello(wired: cable, fiveK: true, lossless: true)
        try await socket.send(tx.seal(hello.packet()))
        try await socket.send(tx.seal(DesktopInput.heartbeat().packet()))
        let first = try rx.open(await socket.receive())
        let offer = try JSONDecoder().decode(DesktopUpdate.self, from: first.dropFirst())
        #expect(opened == nil)
        if !offered {
            #expect(offer.t == "desktopUnavailable" && offer.kind == "display")
            return
        }
        try #require(offer.t == "desktopOffer" && offer.code == 42 && offer.kind == "lossless")
        try await socket.send(tx.seal(DesktopInput(t: "desktopAccept", code: 42).packet()))
        var generation: Int?
        var capabilities = Set<String>(), wallpaper: Data?
        // 暂停恢复从完整画面重新开始。雷雳会话切走后增量不中断，沿用同一个基准。
        var reader = DesktopTiles.Reader()
        for round in 1...2 {
            if !cable { reader = DesktopTiles.Reader() }
            var resumed = false
            while true {
                let record = try rx.open(await socket.receive())
                if record.first == 0x10 {
                    let update = try JSONDecoder().decode(DesktopUpdate.self, from: record.dropFirst())
                    if case .displayChanged(let text) = HostMessage(update) {
                        let catalog = try #require(DisplayCatalog.decode(text))
                        #expect(catalog.items == [target] && catalog.selected == 42)
                        generation = catalog.generation
                    }
                    if case .viewerResumed(let id) = HostMessage(update) { resumed = id == 7 }
                    if case .capabilities(let list) = HostMessage(update) { capabilities = HostCapability.parse(list) }
                    if update.t == MacDesktop.wallpaper { wallpaper = update.img }
                } else {
                    try #require(record.first == DesktopTiles.type)
                    guard let frame = try reader.consume(record) else { continue }
                    #expect(CVPixelBufferGetWidth(frame) == 5120 && CVPixelBufferGetHeight(frame) == 2880)
                    #expect(generation == 1)
                    if round == 2 { #expect(resumed == !cable) }
                    var messages = [DesktopInput(t: "frameAck", code: reader.last), ViewerMessage.pictureReady(nil).record]
                    if round == 1 { messages.append(DesktopInput(t: MacDesktop.wallpaper)) }
                    if round == 1, cable {
                        messages += [false, true].map { DesktopInput(t: MacDesktop.visibility, down: $0) } + [ViewerMessage.keyframe.record]
                    } else if round == 1 {
                        messages += [ViewerPause.event(id: 7, active: false), ViewerPause.event(id: 7, active: true)]
                    }
                    for var message in messages {
                        message.generation = generation
                        try await socket.send(tx.seal(message.packet()))
                    }
                    break
                }
            }
        }
        while wallpaper == nil {
            let record = try rx.open(await socket.receive())
            guard record.first == 0x10 else { continue }
            let update = try JSONDecoder().decode(DesktopUpdate.self, from: record.dropFirst())
            if update.t == MacDesktop.wallpaper { wallpaper = update.img }
        }
        #expect(wallpaper == Data([1, 2, 3]) && readings == 2)
        #expect(capabilities.contains(MacDesktop.wallpaper))
        if screen == .removed {
            // #51 观看中 5K 屏消失必须明确告知观看端。只断开连接会触发自动重连并再次创建屏幕。
            service.desktopID = { nil }
            service.displaysChanged()
            var notice: DesktopUpdate?
            while notice?.t != "desktopUnavailable" {
                let record = try rx.open(await socket.receive())
                guard record.first == 0x10 else { continue }
                notice = try JSONDecoder().decode(DesktopUpdate.self, from: record.dropFirst())
            }
            #expect(notice?.kind == "display")
            // 观看端收到通知后立即断开，主机随即结束会话。
            socket.close()
        } else { try await socket.send(tx.seal(ViewerExit.user.event.packet())) }
        let end = ContinuousClock.now + .seconds(2)
        while service.busy && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        #expect(opened?.received == [1, 2])
        // #49 雷雳观看端切走再回来不暂停视频。局域网主机不声明这项能力，继续按暂停处理。
        #expect(opened?.pauses == (cable ? [] : [true, false]))
        #expect(capabilities.contains(MacDesktop.visibility) == cable)
        #expect(!service.busy)
    }

    // #53 Mac 结束观看后 30 秒内改用手机连接，手机必须直接看到原来的主屏，不能先用上一会话留下的 5K 屏。
    @MainActor @Test(.timeLimit(.minutes(1))) func phoneNeverStartsOnRetainedDisplay() async throws {
        let host = NoiseXX.Key(), phone = NoiseXX.Key()
        let credentials = HostCredentials(secret: host.rawRepresentation, viewers: [phone.publicKey.rawRepresentation])
        let bounds = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let retained = DesktopDisplay(id: 42, name: "Towa", bounds: bounds, scale: 2, main: true)
        let original = DesktopDisplay(id: 1, name: "Main", bounds: bounds, scale: 1, main: true)
        // 收回后，系统要过一会儿才重新列出原来的主屏。
        var lists = [[DesktopDisplay]](), held = true
        let (opened, completion) = AsyncStream<UInt32>.makeStream()
        let service = HostService(store: CredentialStore(load: { credentials }, save: { _ in }),
            activity: HostActivity { {} }, input: RemoteInput(post: { _ in Issue.record("只读连接") }, now: { 0 }),
            name: "Test", now: Date.init, captureAllowed: { true }, trusted: { false },
            pin: { Issue.record("已配对"); return "000000" }, device: { nil }, selection: { nil },
            focused: { nil }, geometry: { _ in nil }, resources: { ProcessResources(resident: 1, footprint: 1, thermal: .nominal) },
            screens: {
                lists.append(held ? [retained] : lists.isEmpty ? [] : [original])
                return HostScreens(items: lists.last ?? []) { display, _, _, _ in
                    completion.yield(display.id)
                    throw LinkError.missingVideo
                }
            }, primaryDisplay: { held ? 42 : 1 })
        service.prepareDesktop = { Issue.record("手机不使用 5K 屏"); return nil }
        service.reclaimDesktop = { defer { held = false }; return held }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params, on: .any)
        listener.newConnectionHandler = { connection in
            Task { @MainActor in await service.accept(connection); completion.finish() }
        }
        listener.start(queue: .global())
        defer { listener.cancel(); service.stop() }
        let deadline = ContinuousClock.now + .seconds(5)
        while (listener.port?.rawValue ?? 0) == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let port = try #require(listener.port)
        let socket = DesktopSocket(.hostPort(host: "127.0.0.1", port: port))
        let timeout = Task { try await Task.sleep(for: .seconds(10)); socket.close() }
        defer { timeout.cancel(); socket.close() }
        var noise = NoiseXX()
        try await socket.send(noise.first())
        var (third, tx, rx) = try noise.finish(await socket.receive(), identity: phone, knownHost: host.publicKey.rawRepresentation)
        try await socket.send(third)
        let ok = try rx.open(await socket.receive())
        try #require(try JSONDecoder().decode(AuthPacket.self, from: ok.dropFirst()).t == "ok")
        try await socket.send(tx.seal(DesktopInput(t: "hello", kind: "physicalDisplays", w: 640, v: noise.negotiated).packet()))
        var shown = [UInt32]()
        for await id in opened { shown.append(id) }
        #expect(shown == [1])
        #expect(lists == [[], [original]])
    }
}
