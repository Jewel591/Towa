import CoreGraphics
import Foundation
import Testing

/// #34 阶段 0：Mac 按实际发送路径产出每种控制消息，与两端共用样本比较；
/// 并按 Mac 的读取方式解码手机样本。协议整理期间样本保持不变，只替换产出方。
@MainActor @Suite struct WireSampleTests {
    private let bundle = "com.apple.Terminal"

    /// 与 HostLink.control、sendPreview、close 相同的封包。
    private func control(_ message: HostMessage?) throws -> WireValue {
        let packet = try #require(message).packet()
        #expect(packet.first == 0x10)
        return try .record(packet.dropFirst())
    }

    private func encoded<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    @Test func hostMessagesMatchSamples() throws {
        var actual: [String: WireValue] = [:]
        let token = try #require(UUID(uuidString: "6F1C5D0A-2B1E-4C59-9E0B-1B7F0C3A9D21"))
        func catalog(_ generation: Int) throws -> String {
            try encoded(DisplayCatalog(items: [DesktopDisplay(id: 1, name: "Built-in Display",
                bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: 2, main: true)], selected: 1, generation: generation))
        }

        // 有独立构造函数的消息直接调用。
        actual["windowRegion.active"] = try control(WindowFit.message(CGRect(x: 0.25, y: 0, width: 0.5, height: 1), enabled: true))
        actual["windowRegion.off"] = try control(WindowFit.message(nil, enabled: false))
        actual["selection.text"] = try control(SelectionReply.text("hello").message(id: 4))
        actual["selection.unavailable"] = try control(SelectionReply.unavailable.message(id: 4))
        actual["selection.oversized"] = try control(SelectionReply.oversized.message(id: 4))
        func receipt(_ event: DesktopInput, success: Bool) throws -> WireValue {
            try control(.app(try #require(WorkspaceReceipt.message(for: event, success: success))))
        }
        actual["apps.activated"] = try receipt(DesktopInput(t: "apps", kind: "activate", msg: bundle, t0: 2), success: true)
        actual["apps.activateFailed"] = try receipt(DesktopInput(t: "apps", kind: "launch", code: 3, msg: bundle, t0: 2), success: false)
        let move = DesktopInput(t: "appWindows", kind: "moveHere", code: 11, msg: bundle, t0: 2, windowIDs: [11, 12])
        actual["appWindows.moved"] = try receipt(move, success: true)
        actual["appWindows.moveFailed"] = try receipt(move, success: false)
        actual["appWindows.raiseFailed"] = try receipt(DesktopInput(t: "appWindows", kind: "raise", code: 11, msg: bundle, t0: 2), success: false)
        var workload = VideoWorkload()
        workload.captured()
        actual["pong"] = try control(.pong(workload.pong(4, at: 1_000_000)))
        workload.captured()
        workload.captured()
        workload.begin(at: 1_500_000)
        workload.encoded(at: 1_503_000)
        workload.written(at: 1_504_000)
        workload.supersede()
        actual["pong.rates"] = try control(.pong(workload.pong(5, at: 2_000_000)))
        var cursor = CursorReport()
        let now = ContinuousClock.now
        cursor.posted(1, at: now - .seconds(1))
        let bounds = CGRect(x: 100, y: 100, width: 100, height: 100)
        actual["cursor.visible"] = try control(cursor.change(at: CGPoint(x: 150, y: 125), bounds: bounds, now: now).map(HostMessage.cursor))
        actual["cursor.hidden"] = try control(cursor.change(at: CGPoint(x: 20, y: 20), bounds: bounds, now: now).map(HostMessage.cursor))
        actual["endedAtMac"] = try control(LinkLifetime.Reason.hostEnded.notice)
        actual["endedAtMac.sharingStopped"] = try control(LinkLifetime.Reason.sharingStopped.notice)
        actual["endedAtMac.accessRevoked"] = try control(LinkLifetime.Reason.accessRevoked.notice)
        actual["captureDenied"] = try control(LinkLifetime.Reason.captureDenied.notice)
        // 网络与授权类原因直接断开，不发结束通知。
        #expect(LinkLifetime.Reason.transportClosed.notice == nil && LinkLifetime.Reason.writeFailed.notice == nil)

        // 以下与 HostService、Workspace 中的发送点使用相同的消息构造。
        actual["textFocus.on"] = try control(.textFocus(CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.125)))
        actual["textFocus.off"] = try control(.textFocus(nil))
        actual["viewerResumed"] = try control(.viewerResumed(pauseID: 7))
        for state in ["on", "waiting", "off", "failed"] {
            actual["mic." + state] = try control(.microphone(requestID: 8, state: state))
        }
        actual["dictation"] = try control(.dictation(requestID: 8, state: "started"))
        actual["codexUsage"] = try control(.codexUsage(
            try encoded(CodexUsage(usedPercent: 40, windowDurationMins: 300, resetsAt: 1_900_000_000))))
        actual["codexUsage.cleared"] = try control(.codexUsage(nil))
        actual["capabilities"] = try control(.capabilities("control,textReceipt,navigation,navigationReceipt,apps,appShortcuts,symbolKeys,macShortcuts,activationReceipt,windows,windowReceiptIDs,livePreviews,fitWindow,followWindow,windowScale,selection,caret,textSubmit,viewerPause,sound"))
        actual["capabilities.viewOnly"] = try control(.capabilities("viewOnly,viewerPause"))
        actual["displayList"] = try control(.displayList(try catalog(1)))
        actual["displayChanged"] = try control(.displayChanged(try catalog(2)))
        actual["screens.mirrored"] = try control(.screens(arrangement: "beside", mirrored: true))
        actual["windowRegion.resumeSelected"] = try control(.windowRegion(.init(state: "resumeSelected")))
        actual["sound.on"] = try control(.sound(requestID: 5, state: "on"))
        actual["sound.failed"] = try control(.sound(requestID: 5, state: "failed"))
        actual["caret.ready"] = try control(.caret(requestID: 9, status: "ready"))
        actual["textReceipt.posted"] = try control(.textReceipt(requestID: 1, result: "posted"))
        actual["textReceipt.rejected"] = try control(.textReceipt(requestID: 1, result: "rejected"))
        let snapshot = NavigationSnapshot(token: token, items: [NavigationItem(id: "home", label: "Home", selected: true)])
        actual["navigation.list"] = try control(.navigation(kind: "list", payload: try encoded(snapshot), requestID: nil))
        let collapsed = NavigationSnapshot(token: token, items: [], reason: .scanLimit, sidebar: SidebarToggle(
            label: "Hide sidebar", frame: CGRect(x: 0.25, y: 0.5, width: 0.125, height: 0.0625)))
        actual["navigation.sidebar"] = try control(.navigation(kind: "list", payload: try encoded(collapsed), requestID: nil))
        actual["navigation.result"] = try control(.navigation(kind: NavigationResult.performed.rawValue, payload: nil, requestID: 1))
        actual["navigation.unavailable"] = try control(.navigation(kind: NavigationResult.unavailable.rawValue, payload: nil, requestID: 1))
        actual["apps.list"] = try control(.app(.apps([DesktopApp(bundle: bundle, name: "Terminal", icon: "AAAA", front: true)])))
        actual["apps.installed"] = try control(.app(.installed(2, [InstalledApp(bundle: bundle, name: "Terminal", alias: "终端")])))
        actual["apps.icon"] = try control(.app(.icon(2, bundle, Data([1, 2, 3]))))
        actual["appWindows.list"] = try control(.app(.windows(.init(bundle: bundle, windows: [
            DesktopWindow(id: 11, title: "zsh", minimized: false, elsewhere: true, front: true, movable: true, fullScreen: false),
        ], request: 2))))
        actual["appWindows.picture"] = try control(.app(.picture(bundle, 11, Data([1, 2, 3]))))
        actual["appWindows.unavailable"] = try control(.app(.unavailable(bundle, 11)))
        actual["videoSettings"] = try control(.videoSettings(.init(fps: 60, width: 1600, height: 1000, depth: 2, kbps: 8000)))
        actual["videoSource"] = try control(.videoSource(CaptureCrop.source(CGRect(x: 500, y: 0, width: 1000, height: 1000),
            display: CGSize(width: 2000, height: 1000), pixels: CaptureCrop.pixels(for: CGSize(width: 1000, height: 1000)))))

        #expect(Set(actual.keys) == WireSamples.produced(WireSamples.host))
        for (name, value) in actual.sorted(by: { $0.key < $1.key }) {
            let sample = try WireValue.sample(try #require(WireSamples.host[name]))
            #expect(sample.matches(value), "\(name)\n样本 \(sample)\n实际 \(value)")
        }
    }

    // 硬约束 2：旧手机缺字段与未知消息，按 Mac 现有的读取方式各自处理。
    @Test func viewerSamplesDecodeAsTheMacReadsThem() throws {
        var events: [String: DesktopInput] = [:]
        for (name, text) in WireSamples.viewer {
            let event = try JSONDecoder().decode(DesktopInput.self, from: WireSamples.record(text))
            // 解码后再编码不丢键：手机发出的每个字段 Mac 都能读到。
            let sample = try WireValue.sample(text)
            let decoded = try WireValue.record(try JSONEncoder().encode(event))
            #expect(sample.matches(decoded), "\(name)\n样本 \(sample)\n解码 \(decoded)")
            // 按消息类型解码再编码也不丢键。只有未知类型保留原记录。
            let message = ViewerMessage(event)
            var typed = message.record
            typed.generation = event.generation
            let retyped = try WireValue.record(try JSONEncoder().encode(typed))
            #expect(sample.matches(retyped), "\(name)\n样本 \(sample)\n类型化 \(retyped)")
            if case .unknown = message { #expect(name == "legacy.unknown", "\(name) 未按已知类型解码") }
            events[name] = event
        }
        // 直接操作前台的消息结束正文光标绑定并停止按住说话。activate 是旧版手机的应用切换类型。
        let focusing: Set<String> = ["key", "appShortcut", "macShortcut", "text", "navigation", "activate", "pointer"]
        for type in focusing.union(["caret", "scroll", "apps", "appWindows", "sound", "bye", "cursorSync"]) {
            #expect(ViewerMessage(DesktopInput(t: type)).takesFocus == focusing.contains(type), "\(type)")
        }
        func event(_ name: String) throws -> DesktopInput { try #require(events[name], "缺少样本 \(name)") }

        // 只有声明实体显示器的手机才按显示器代次过滤输入。
        #expect(try event("hello").kind == "physicalDisplays")
        #expect(try event("legacy.hello").kind == nil)
        // 只有声明 windowCrop 的手机才收到裁剪画面，旧版手机始终收整屏。
        #expect(try event("hello").windowCrop == true && event("legacy.hello").windowCrop == nil)
        #expect(try event("legacy.key").generation == nil && event("key.down").generation == 3)
        // 新版手机以 kind 请求 Opus，旧版不带 kind 继续收 PCM。
        #expect(try event("sound.on").kind == SoundOpusPacket.request)
        #expect(try event("legacy.sound").kind == nil && event("legacy.sound").down == true)
        // 带实收码率的请求逐级调整，旧版只有 kind 时整体切换。
        #expect(try event("data.low").kbps == 0 && event("data.low").msg == "constrained")
        #expect(try event("legacy.data").kbps == nil && event("legacy.data").kind == "low")
        // 回车依赖正文成功编号，抬键不受限制。
        #expect(try event("key.returnAfterText").isReturnPress && event("key.returnAfterText").afterText == 1)
        #expect(try !event("key.returnRelease").isReturnPress)
        // 有请求编号才回执，旧版不带编号时不回执。
        #expect(WorkspaceReceipt.message(for: try event("apps.activate"), success: false) != nil)
        #expect(WorkspaceReceipt.message(for: try event("legacy.apps.activate"), success: false) == nil)
        #expect(WorkspaceReceipt.message(for: try event("appWindows.raise"), success: false) != nil)
        // 麦克风用途：不带 kind 为转发，其他取值须是已知用途。
        #expect(try event("mic.forward").kind == nil)
        #expect(try event("mic.dictate").kind.flatMap(PhoneVoice.Mode.init(rawValue:)) == .dictate)
        #expect(try event("mic.weType").kind.flatMap(PhoneVoice.Mode.init(rawValue:)) == .weType)
        for name in ["bye.user", "bye.background", "bye.disappeared", "bye.videoSettings", "bye.reconnecting"] {
            #expect(try event(name).kind.flatMap(ViewerExit.init(rawValue:)) != nil, "\(name)")
        }
        #expect(try event("fitWindow.follow").windowScale.flatMap(WindowContentScale.init(rawValue:)) == .largerText)
        let press = try JSONDecoder().decode(NavigationPress.self, from: Data(try #require(event("navigation.press").msg).utf8))
        #expect(press.id == "home")
        #expect(try event("legacy.unknown").t == "futureMessage")
    }
}
