import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import Synchronization
import Testing
import UIKit
@testable import Towa

@Suite struct DesktopWireTests {
    // #14 C18 旧主机和未来的未知原因仍按主动结束处理，不得误触网络重试。
    @Test func hostEndReasonsDoNotReconnect() throws {
        let cases: [(String, LinkError)] = [
            (#"{"t":"endedAtMac"}"#, .endedAtMac),
            (#"{"t":"endedAtMac","kind":"unknown"}"#, .endedAtMac),
            (#"{"t":"endedAtMac","kind":"accessRevoked"}"#, .accessRevoked),
            (#"{"t":"endedAtMac","kind":"sharingStopped"}"#, .sharingStopped)
        ]
        for (json, expected) in cases {
            let update = try JSONDecoder().decode(DesktopUpdate.self, from: Data(json.utf8))
            let error = try #require(update.terminalError)
            #expect(error == expected)
            var policy = ReconnectPolicy()
            policy.connected(at: .now)
            let retry = policy.retry(after: error, at: .now)
            #expect(retry == nil && policy.attempts == 0)
        }
    }

    // #14 A06 已明确撤权时不应进入网络重试，也不能把普通采集故障当成撤权。
    @Test func captureDenialStopsAutomaticRetries() throws {
        let update = try JSONDecoder().decode(DesktopUpdate.self, from: Data(#"{"t":"captureDenied"}"#.utf8))
        let error = try #require(update.terminalError)
        #expect(error == .captureDenied)
        var policy = ReconnectPolicy()
        policy.connected(at: .now)
        let retry = policy.retry(after: error, at: .now)
        #expect(retry == nil && policy.attempts == 0)
        #expect(policy.retry(after: LinkError.missingVideo, at: .now) != nil)
    }

    @Test func displayCatalogAndInputStayBoundToTheirScreen() throws {
        let screen = DesktopDisplay(id: 2, name: "Studio", bounds: CGRect(x: -800, y: 0, width: 800, height: 600), scale: 2, main: true)
        func encode(_ items: [DesktopDisplay], _ selected: UInt32) throws -> String {
            String(decoding: try JSONEncoder().encode(DisplayCatalog(items: items, selected: selected, generation: 3)), as: UTF8.self)
        }
        #expect(try DisplayCatalog.decode(encode([screen], 2))?.current == screen)
        #expect(try DisplayCatalog.decode(encode([screen, screen], 2)) == nil)
        #expect(try DisplayCatalog.decode(encode([screen], 1)) == nil)
        var pending = PendingInput()
        pending.append([DesktopInput(t: "scroll", dy: 10, generation: 1), DesktopInput(t: "scroll", dy: 12, generation: 2)])
        #expect(pending.take().map(\.dy) == [10, 12])
    }

    // #1 连续提交时，消费一次后不得再唤醒一次并写出空数据。
    @Test func oneWakePerInputBatch() {
        var pending = PendingInput()
        let empty = pending.append([])
        let down = pending.append([.pointer("down", .zero)])
        let up = pending.append([.pointer("up", .zero)])
        #expect(!empty && down && !up)
        #expect(pending.take().compactMap(\.kind) == ["down", "up"])
        let next = pending.append(DesktopInput.key(40))
        #expect(next)
    }

    // #1 系统尚未回调第一批时，松手和心跳仍须按原加密顺序交给 TCP。
    @Test func stalledWriteDoesNotHoldReleaseAndHeartbeat() throws {
        let key = Data(repeating: 42, count: 32)
        let writes = Mutex<[(Data, StreamSender.Completion)]>([])
        var sender = StreamSender(cipher: WireCipher(key)) { bytes, completion in
            writes.withLock { $0.append((bytes, completion)) }
        }
        let down = DesktopInput.pointer("down", .zero)
        let up = DesktopInput.pointer("up", .zero)
        let ping = DesktopInput.heartbeat()
        try sender.send([down]) { _ in }
        try sender.send([]) { _ in }
        try sender.send([up, ping]) { _ in }
        let batches = writes.withLock { $0 }
        #expect(batches.count == 2)
        #expect(sender.pings == 1)
        var receiver = WireCipher(key)
        var decoded: [DesktopUpdate] = []
        for (bytes, completion) in batches {
            var tail = bytes[...]
            while !tail.isEmpty {
                let length = tail.prefix(4).reduce(0) { $0 * 256 + Int($1) }
                let clear = try receiver.open(Data(tail.dropFirst(4).prefix(length)))
                #expect(clear.first == 0x10)
                decoded.append(try JSONDecoder().decode(DesktopUpdate.self, from: clear.dropFirst()))
                tail = tail.dropFirst(4 + length)
            }
            completion(nil)
        }
        #expect(decoded.map { $0.kind ?? $0.t } == ["down", "up", "ping"])
        #expect(decoded.last?.t0 == ping.t0)
    }

    @Test func intentionalExitFollowsPendingInputInTheSameCipherSequence() throws {
        let key = Data(repeating: 5, count: 32)
        for reason in [ViewerExit.background, .videoSettings, .user, .disappeared, .reconnecting] {
            let writes = Mutex<[Data]>([])
            var sender = StreamSender(cipher: WireCipher(key)) { bytes, completion in
                writes.withLock { $0.append(Data(bytes.dropFirst(4))) }
                completion(nil)
            }
            try sender.send([.heartbeat()]) { _ in }
            try sender.send([reason.event]) { _ in }
            var cipher = WireCipher(key)
            let records = try writes.withLock { try $0.map { try cipher.open($0) } }
            #expect(records.count == 2)
            let last = try #require(records.last)
            let end = try JSONDecoder().decode(DesktopInput.self, from: last.dropFirst())
            #expect(end.t == "bye" && end.kind == reason.rawValue)
        }
    }

    @Test func microphoneSharesCipherWithKeysAndSendsBigEndianTime() throws {
        let secret = Data(repeating: 3, count: 32)
        let writes = Mutex<[Data]>([])
        var sender = StreamSender(cipher: WireCipher(secret)) { bytes, completion in
            writes.withLock { $0.append(Data(bytes.dropFirst(4))) }
            completion(nil)
        }
        try sender.send([DesktopInput(t: "mic", down: true)]) { _ in }
        try sender.sendMic(MicPacket(opus: Data([90, 91]), micros: 0x0102030405060708)) { _ in }
        try sender.send([DesktopInput(t: "mic", down: false)]) { _ in }
        var receiver = WireCipher(secret)
        let decoded = try writes.withLock { try $0.map { try receiver.open($0) } }
        try #require(decoded.count == 3)
        #expect(decoded[1] == Data([4, 1, 2, 3, 4, 5, 6, 7, 8, 90, 91]))
        for i in [0, 2] {
            let json = try #require(JSONSerialization.jsonObject(with: decoded[i].dropFirst()) as? [String: Any])
            #expect(json["t"] as? String == "mic")
            #expect(json["down"] as? Bool == (i == 0))
        }
    }

    @Test(arguments: [48_000, 44_100]) func microphoneEncodesTenMillisecondOpus(rate: Int) throws {
        let encoder = try MicEncoder(rate: Double(rate))
        let samples = (0..<(rate / 5)).map { Float(sin(2 * Double.pi * 440 * Double($0) / Double(rate)) * 0.25) }
        var packets: [Data] = []
        for start in stride(from: 0, to: samples.count, by: 256) {
            let data = Array(samples[start..<min(start + 256, samples.count)]).withUnsafeBytes { Data($0) }
            packets += try encoder.encode(data)
        }
        try #require((18...20).contains(packets.count))
        #expect(packets.allSatisfy { !$0.isEmpty && $0.count <= 1275 })
        #expect(Set(packets).count > 1)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        var desc = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        let opus = try #require(AVAudioFormat(streamDescription: &desc))
        let decoder = try #require(AVAudioConverter(from: opus, to: format))
        let input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: 1275)
        let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1920))
        var energy: Float = 0
        var lengths = [Int]()
        for packet in packets {
            input.packetCount = 1
            input.byteLength = UInt32(packet.count)
            packet.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
            input.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: input.byteLength)
            var supplied = false
            var error: NSError?
            let status = decoder.convert(to: output, error: &error) { _, flag in
                flag.pointee = supplied ? .noDataNow : .haveData
                if supplied { return nil }
                supplied = true
                return input
            }
            try #require(status != .error)
            lengths.append(Int(output.frameLength))
            for i in 0..<Int(output.frameLength) { energy += abs(output.floatChannelData![0][i]) }
        }
        // 系统解码器会裁掉第一包的前导样本。
        #expect(lengths.dropFirst().allSatisfy { $0 == 480 })
        #expect(lengths.reduce(0, +) >= (packets.count - 1) * 480)
        #expect(energy > 100)
    }

    // #12 转发语音需要通话处理，防止退回关闭动态处理的测量模式。无需激活音频会话。
    @MainActor @Test func forwardingUsesSpeechCapture() throws {
        let session = AVAudioSession.sharedInstance()
        let original = (session.category, session.mode, session.categoryOptions)
        defer { try? session.setCategory(original.0, mode: original.1, options: original.2) }
        try MicrophoneSource.configure(session)
        #expect(session.mode == .voiceChat)
        #expect(session.category == .playAndRecord)
    }

    @Test func microphoneLevelKeepsShortPeaksAndReturnsToSilence() {
        var level = MicLevel()
        let audio = [Float]([0.01, -0.5, 0, 0]).withUnsafeBytes { Data($0) }
        #expect(level.consume(audio, rate: 80) == nil)
        #expect(level.consume(Data(count: 16), rate: 80) == 0.5)
        #expect(level.consume(Data(count: 32), rate: 80) == 0)
        #expect(MicLevel.normalized(0) == 0)
        #expect(MicLevel.normalized(0.1) > MicLevel.normalized(0.01))
        #expect(MicLevel.normalized(1.2) == 1)
    }

    @MainActor @Test func microphoneDenialNeverStartsCapture() async {
        var started = false
        let model = DesktopMicrophone(source: .init(permission: { false }, start: {
            started = true
            throw MicEncoder.Failure.format
        }, stop: {}))
        let link = TestMicLink()
        model.start(client: link, purpose: .dictate)
        while model.state == .starting { await Task.yield() }
        #expect(!started && model.state == .off && model.failed)
        #expect(await link.events.isEmpty)
    }

    private actor TestMicLink: MicrophoneLink {
        var events: [String] = []
        let initial: Bool
        var continuation: AsyncStream<Bool>.Continuation?
        private var request: Int?
        init(initial: Bool = true) { self.initial = initial }
        func beginMic(id: Int, purpose: MicPurpose) -> AsyncStream<Bool> {
            request = id
            events.append("on")
            if purpose != .forward { events.append(purpose.rawValue) }
            let (stream, sink) = AsyncStream<Bool>.makeStream()
            continuation = sink
            sink.yield(initial)
            return stream
        }
        func demand(_ value: Bool) { continuation?.yield(value) }
        func sendMic(_ packet: MicPacket) { events.append("audio") }
        func endMic(id: Int) {
            events.append(id == request ? "off" : "wrong request")
            continuation?.finish()
        }
    }

    // #12 The phone stops the same request even before the first consumer arrives.
    @MainActor @Test func earlyDictationStopNeverStartsHardwareOrSendsEscape() async {
        let link = TestMicLink(initial: false)
        var started = false
        let model = DesktopMicrophone(source: .init(permission: { true }, start: {
            started = true
            throw MicEncoder.Failure.format
        }, stop: {}))
        model.start(client: link, purpose: .dictate)
        let limit = ContinuousClock.now + .seconds(2)
        while model.state == .starting && ContinuousClock.now < limit { await Task.yield() }
        #expect(model.state == .waiting)
        model.stop()
        await link.demand(true)
        while await link.events.last != "off", ContinuousClock.now < limit { await Task.yield() }
        #expect(!started && model.state == .off)
        #expect(await link.events == ["on", "dictate", "off"])
    }

    @MainActor @Test func microphoneRunsOnlyWhenAnInputClientIsListening() async {
        var starts = 0, stops = 0
        var sink: AsyncStream<Data>.Continuation?
        let model = DesktopMicrophone(source: .init(permission: { true }, start: {
            let (stream, output) = AsyncStream<Data>.makeStream()
            sink = output
            starts += 1
            return (48_000, stream)
        }, stop: { sink?.finish(); stops += 1 }))
        let link = TestMicLink(initial: false)
        model.start(client: link)
        let limit = ContinuousClock.now + .seconds(2)
        while model.state == .starting && ContinuousClock.now < limit { await Task.yield() }
        #expect(starts == 0 && model.state == .waiting)
        for n in 1...2 {
            await link.demand(true)
            while starts < n && ContinuousClock.now < limit { await Task.yield() }
            #expect(starts == n && model.state == .on)
            await link.demand(false)
            while stops < n && ContinuousClock.now < limit { await Task.yield() }
            #expect(stops == n && model.state == .waiting)
        }
        model.stop()
        #expect(starts == stops && !model.failed)
    }

    @MainActor @Test(arguments: [MicPurpose.forward, .dictate, .weType]) func voiceShortcutOpensConsumerBeforeAudioAndStartsDictationOnlyOnce(purpose: MicPurpose) async {
        let dictate = purpose == .dictate
        let (stream, sink) = AsyncStream<Data>.makeStream()
        let model = DesktopMicrophone(source: .init(permission: { true }, start: {
            (48_000, stream)
        }, stop: { sink.finish() }))
        let link = TestMicLink()
        model.start(client: link, purpose: purpose)
        #expect(model.startedForDictation == dictate)
        sink.yield(Data(repeating: 0, count: 480 * 4 * 25))
        let deadline = ContinuousClock.now + .seconds(2)
        while await link.events.filter({ $0 == "audio" }).count < 20, ContinuousClock.now < deadline {
            await Task.yield()
        }
        model.stop()
        while await link.events.last != "off", ContinuousClock.now < deadline { await Task.yield() }
        let events = await link.events
        #expect(events.first == "on" && events.last == "off")
        #expect(events.filter { $0 == "audio" }.count >= 20)
        #expect(events.filter { $0 == "dictate" }.count == (dictate ? 1 : 0))
        if purpose != .forward { #expect(events.firstIndex(of: purpose.rawValue) == 1) }
    }

    @MainActor @Test func dictationCannotStartWithoutPhoneMicrophoneRequest() {
        let model = DesktopMicrophone(source: .init(permission: { false }, start: { throw CancellationError() }, stop: {}))
        var events = [DesktopInput]()
        model.requestDictation { events += $0 }
        #expect(events.isEmpty)
    }

    @MainActor @Test func microphoneStopsImmediatelyAndEndsOnce() async throws {
        let (stream, sink) = AsyncStream<Data>.makeStream()
        var stops = 0
        let model = DesktopMicrophone(source: .init(permission: { true }, start: {
            (48_000, stream)
        }, stop: { stops += 1; sink.finish() }))
        let link = TestMicLink()
        model.start(client: link)
        model.start(client: link)
        sink.yield(Data(repeating: 0, count: 480 * 4 * 3))
        let deadline = ContinuousClock.now + .seconds(2)
        while await !link.events.contains("audio"), ContinuousClock.now < deadline { await Task.yield() }
        #expect(!model.startedForDictation)
        var requests: [DesktopInput] = []
        model.requestDictation { requests += $0 }
        #expect(model.startedForDictation && requests.map(\.t) == ["dictate"])
        model.stop()
        model.stop()
        #expect(stops == 1 && model.state == .off)
        while await link.events.last != "off", ContinuousClock.now < deadline { await Task.yield() }
        let events = await link.events
        #expect(events.first == "on" && events.contains("audio") && events.last == "off")
        #expect(events.filter { $0 == "off" }.count == 1)
    }

    private func appReply(_ fields: [String: Any]) throws -> DesktopAppReply {
        let wire = try JSONSerialization.data(withJSONObject: fields)
        let update = try JSONDecoder().decode(DesktopUpdate.self, from: wire)
        return try #require(DesktopAppReply(update))
    }

    // #14 G05 搜索本地化名称、文件名和标识。只允许当前列表中的应用启动一次。
    @MainActor @Test func installedAppsSearchAndWaitForConfirmedLaunch() throws {
        var sent = [DesktopInput]()
        let model = DesktopApps { sent += $0 }
        model.confirmsActivation = true
        model.supportsLibrary = true
        model.openAll()
        let old = try #require(sent.last?.t0)
        model.dismissLibrary()
        #expect(sent.last?.kind == "dismiss")
        model.openAll()
        let current = try #require(sent.last?.t0)
        #expect(sent.last?.kind == "installed" && current != old)
        let item = InstalledApp(bundle: "org.example.editor", name: "文本编辑", alias: "TextEdit")
        #expect(item.matches("编辑") && item.matches(" textedit ") && item.matches("EXAMPLE"))
        #expect(item.matches(" ") && !item.matches("notes"))
        model.accept(.installed(old, [item]))
        #expect(model.installed == nil)
        let list = String(decoding: try JSONEncoder().encode([item, item]), as: UTF8.self)
        model.accept(try appReply(["t":"apps", "kind":"installed", "t0":current, "msg":list]))
        #expect(model.installed == [item])
        let before = sent.count
        model.launch(InstalledApp(bundle: "unknown", name: "Unknown", alias: ""))
        model.loadIcon(item)
        model.loadIcon(item)
        #expect(sent.count == before + 1 && sent.last?.kind == "icon")
        model.launch(item)
        model.launch(item)
        #expect(sent.count == before + 2 && sent.last?.kind == "launch")
        #expect(sent.last?.msg == item.bundle && sent.last?.code == current)
        #expect(model.libraryRequest == nil && model.launching && !model.acceptsTyping)
        let request = try #require(sent.last?.t0)
        model.accept(.activation(item.bundle, request + 1, true))
        #expect(!model.acceptsTyping)
        model.accept(.activation(item.bundle, request, true))
        #expect(model.acceptsTyping)
    }

    @MainActor @Test func appLibraryTimeoutAndRevocationInvalidateOldResults() throws {
        let model = DesktopApps { _ in }
        model.confirmsActivation = true
        model.supportsLibrary = true
        model.openAll()
        let old = try #require(model.libraryRequest)
        model.libraryTimedOut(old)
        #expect(model.installed == [])
        model.openAll()
        let current = try #require(model.libraryRequest)
        model.libraryTimedOut(old)
        #expect(model.installed == nil)
        model.close()
        model.accept(.installed(current, [.init(bundle: "a", name: "A", alias: "A")]))
        #expect(model.installed == nil && model.libraryRequest == nil)
    }

    // #14 A07、A14 降级为只看后，不再保留编程应用入口，也不接受迟到的应用列表。
    @MainActor @Test func viewOnlyWithdrawsAppsUntilFreshRosterArrives() {
        var sent: [DesktopInput] = []
        let model = DesktopApps { sent += $0 }
        let allowed: Set<String> = ["control", "apps", "activationReceipt", "appLibrary", "livePreviews"]
        let app = DesktopApp(bundle: "com.openai.codex", name: "Codex", icon: nil, front: true)
        model.applyCapabilities(allowed)
        model.accept(.apps([app]))
        model.activate(app, pinned: true)
        let first = model.selectionRevision
        #expect(model.activating == app.id)
        sent.removeAll()
        model.applyCapabilities(["viewOnly", "viewerPause"])
        model.accept(.activation(app.bundle, first, true))
        model.accept(.apps([app]))
        #expect(!model.isAvailable && model.stack.isEmpty && model.codingTools.isEmpty && model.frontmost == nil)
        model.activate(app, pinned: true)
        model.toggle()
        model.refreshTools()
        model.openAll()
        #expect(sent.isEmpty && !model.expanded && !model.loading)
        model.applyCapabilities(allowed)
        #expect(model.isAvailable)
        model.refresh()
        #expect(sent.count == 1 && sent.first?.t == "apps" && sent.first?.msg == nil)
        model.activate(app, pinned: true)
        #expect(model.activating == nil)
        model.accept(.apps([app]))
        model.activate(app, pinned: true)
        #expect(model.activating == app.id && model.selectionRevision > first)
        model.accept(.activation(app.bundle, first, true))
        #expect(!model.acceptsTyping)
    }

    @MainActor @Test func viewOnlyClearsPreviewsAndStopsPollingOnInitialConnection() {
        var sent: [DesktopInput] = []
        let model = DesktopApps { sent += $0 }
        model.applyCapabilities(["viewOnly"])
        model.refreshTools()
        model.toggle()
        #expect(!model.isAvailable && sent.isEmpty)
        let app = DesktopApp(bundle: "com.openai.codex", name: "Codex", icon: nil, front: true)
        model.applyCapabilities(["control", "apps", "livePreviews"])
        model.accept(.apps([app]))
        model.showWindows(app, pinned: true)
        let request = model.previewRequest
        #expect(model.preview != nil && request != nil)
        sent.removeAll()
        model.applyCapabilities(["viewOnly"])
        model.watch([1], request: request)
        #expect(model.preview == nil && model.previewRequest == nil && sent.isEmpty)
    }

    // #14 G04 切换尚未确认时不能把草稿发往原先的应用。
    @MainActor @Test func waitForActivationBeforeAcceptingTyping() throws {
        var sent: [DesktopInput] = []
        let model = DesktopApps { sent += $0 }
        model.confirmsActivation = true
        let app = DesktopApp(bundle: "com.openai.codex", name: "Codex", icon: nil, front: false)
        model.accept(.apps([app]))
        model.activate(app, pinned: true)
        #expect(!model.acceptsTyping && model.activating == app.bundle)
        #expect(sent.first?.t0 == model.selectionRevision)
        model.activate(app, pinned: true)
        #expect(sent.count == 1)
        let first = model.selectionRevision
        model.accept(.activation("other", first, true))
        model.accept(.activation(app.bundle, first - 1, true))
        #expect(!model.acceptsTyping)
        model.accept(try appReply(["t": "apps", "kind": "activated", "msg": app.bundle, "t0": first]))
        #expect(model.acceptsTyping && model.activating == nil)
        model.activate(app, pinned: true)
        model.activationTimedOut(first)
        #expect(model.activating == app.bundle)
        model.accept(try appReply(["t": "apps", "kind": "activateFailed", "msg": app.bundle, "t0": model.selectionRevision]))
        #expect(!model.acceptsTyping && model.activationFailed)
        model.activationFailed = false
        model.activate(app, pinned: true)
        let last = model.selectionRevision
        model.activationTimedOut(last)
        #expect(model.activationFailed && !model.acceptsTyping)
        model.accept(.activation(app.bundle, last, true))
        #expect(model.activationFailed && !model.acceptsTyping)
        model.activationFailed = false
        #expect(model.acceptsTyping)
    }

    @MainActor @Test func appShelfTargetsBundleAndKeepsHostOrder() throws {
        var sent: [DesktopInput] = []
        let model = DesktopApps { sent += $0 }
        model.toggle()
        #expect(sent.last?.t == "apps" && sent.last?.kind == "list")
        let list = #"[{"bundle":"a","name":"Editor","front":false,"icon":null},{"bundle":"b","name":"Editor","front":true},{"bundle":"a","name":"Editor","front":false}]"#
        model.accept(try appReply(["t": "apps", "kind": "list", "msg": list]))
        #expect(model.apps.map(\.id) == ["a", "b"])
        #expect(model.stack.map(\.id) == ["b", "a"])
        let app = try #require(model.apps.first)
        model.activate(app)
        model.activate(app)
        #expect(sent.count == 2)
        #expect(sent.last?.kind == "activate" && sent.last?.msg == "a")
        #expect(!model.expanded)
        model.toggle()
        model.openAll()
        #expect(sent.last?.t == "media" && sent.last?.kind == "launchpad")
    }

    @MainActor @Test func foregroundChangesKeepIconsAndRecentOrderIndependentOfShelf() {
        var sent: [DesktopInput] = []
        let model = DesktopApps { sent += $0 }
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        func apps(_ active: String, initial: Bool = false) -> [DesktopApp] {
            ["a","b","c","d"].map { DesktopApp(bundle: $0, name: "Editor", icon: initial ? png : nil, front: $0 == active) }
        }
        model.refresh()
        #expect(sent.last?.msg == nil)
        model.accept(.apps(apps("c", initial: true)))
        let icon = model.icons["c"]
        model.accept(.apps(apps("d")))
        model.accept(.apps(apps("a")))
        #expect(model.frontmost?.bundle == "a")
        #expect(model.apps.map(\.id) == ["a","b","c","d"])
        #expect(model.stack.map(\.id) == ["a","d","c"])
        #expect(icon != nil && model.icons["c"] === icon)
        model.refresh()
        #expect(sent.last?.msg == "cached")
        model.accept(.apps(Array(apps("").prefix(2))))
        #expect(model.frontmost == nil && model.icons["c"] == nil)
        #expect(model.stack.map(\.id) == ["a","b"])
    }

    @MainActor @Test func runningToolsHaveStableOrderAndActivateWithoutOpeningShelf() {
        var sent: [DesktopInput] = []
        let model = DesktopApps { sent += $0 }
        func app(_ bundle: String, _ name: String, front: Bool = false) -> DesktopApp {
            DesktopApp(bundle: bundle, name: name, icon: nil, front: front)
        }
        let codex = app("com.openai.codex", "ChatGPT")
        let claude = app("com.anthropic.claudefordesktop", "Claude")
        let gravity = app("com.google.antigravity", "Antigravity")
        let xcode = app("com.apple.dt.Xcode", "Xcode", front: true)
        let hub = app("com.apple.dt.Devices", "Device Hub")
        let terminal = app("com.apple.Terminal", "Claude Code")
        model.accept(.apps([hub, terminal, xcode, gravity, claude, codex, codex]))
        #expect(model.codingTools.map(\.id) == [codex, claude, gravity, xcode, hub].map(\.id))
        model.activate(terminal, pinned: true)
        #expect(sent.isEmpty)
        model.activate(hub, pinned: true)
        #expect(!model.expanded && sent.count == 1)
        #expect(sent.last?.kind == "activate" && sent.last?.msg == hub.bundle)
        model.accept(.apps([xcode, codex]))
        model.activate(hub, pinned: true)
        #expect(sent.count == 1)
        #expect(model.codingTools.map(\.id) == [codex.id, xcode.id])
    }

    // #14 G03 Chrome 在运行时进入横屏固定区，退出后不再响应旧入口。
    @MainActor @Test func chromeIsPinnedAboveTheScrollableTools() {
        var sent: [DesktopInput] = []
        let model = DesktopApps { sent += $0 }
        func app(_ bundle: String) -> DesktopApp {
            DesktopApp(bundle: bundle, name: "Chrome", icon: nil, front: false)
        }
        let chrome = app("com.google.Chrome")
        let codex = app("com.openai.codex")
        let claude = app("com.anthropic.claudefordesktop")
        let tools = [app("com.apple.dt.Xcode"), app("com.google.antigravity"), app("com.apple.dt.Devices")]
        model.accept(.apps(tools + [app("com.google.Chrome.helper"), chrome, claude, codex, chrome]))
        #expect(model.codingTools.prefix(3).map(\.id) == [codex.id, claude.id, chrome.id])
        #expect(model.codingTools.count == 6)
        model.activate(chrome, pinned: true)
        #expect(!model.expanded && sent.count == 1)
        #expect(sent.first?.kind == "activate" && sent.first?.msg == chrome.bundle)
        model.accept(.apps(tools))
        model.activate(chrome, pinned: true)
        #expect(sent.count == 1 && !model.codingTools.contains { $0.id == chrome.id })
    }

    @MainActor @Test func pinnedWindowPreviewPausesToolRefresh() {
        var sent: [DesktopInput] = []
        let model = DesktopApps { sent += $0 }
        let app = DesktopApp(bundle: "com.apple.dt.Xcode", name: "Xcode", icon: nil, front: false)
        model.accept(.apps([app]))
        model.showWindows(app, pinned: true)
        model.refreshTools()
        model.activate(app, pinned: true)
        #expect(model.expanded && model.preview?.id == app.id)
        #expect(sent.count == 1 && sent.last?.t == "appWindows")
        model.close()
        model.refreshTools()
        #expect(sent.map(\.kind) == ["list", "done", "list"])
        #expect(sent.last?.t == "apps")
    }

    // #14 G08 预览的生存期短于移窗和激活。收起预览不能让草稿落到旧应用。
    @MainActor @Test func movingWindowRetainsTypingBarrierAfterClosingDeck() throws {
        var sent = [DesktopInput]()
        let model = DesktopApps { sent += $0 }
        model.applyCapabilities(["apps", "control", "activationReceipt", "windowReceiptIDs"])
        let app = DesktopApp(bundle: "editor", name: "Editor", icon: nil, front: false)
        let row = DesktopWindow(id: 1, title: "", minimized: false, elsewhere: true, front: false, movable: true)
        model.accept(.apps([app]))
        func begin() {
            model.toggle()
            model.showWindows(app)
            model.accept(.windows(.init(bundle: app.bundle, windows: [row])))
            model.moveHere([row.id])
            model.close()
        }
        func reply(_ request: Int, success: Bool) throws -> DesktopAppReply {
            try appReply(["t": "appWindows", "kind": success ? "moved" : "moveFailed",
                          "code": row.id, "msg": app.bundle, "t0": request])
        }
        begin()
        #expect(!model.acceptsTyping && model.preview == nil)
        #expect(model.activating == app.bundle)
        let request = try #require(sent.first(where: { $0.kind == "moveHere" })?.t0)
        #expect(request == model.selectionRevision)
        model.accept(try reply(request - 1, success: true))
        model.accept(.activation(app.bundle, request, true))
        model.accept(try appReply(["t": "appWindows", "kind": "moved", "code": 1, "msg": app.bundle]))
        #expect(!model.acceptsTyping)
        model.accept(try reply(request, success: true))
        #expect(model.acceptsTyping && !model.expanded)
        begin()
        let second = model.selectionRevision
        #expect(second > request)
        model.accept(try reply(request, success: false))
        #expect(!model.acceptsTyping && !model.activationFailed)
        model.accept(try reply(second, success: false))
        #expect(model.activationFailed && !model.acceptsTyping && !model.expanded)
        model.activationFailed = false
        begin()
        let last = model.selectionRevision
        model.activationTimedOut(last)
        model.accept(try reply(last, success: true))
        #expect(model.activationFailed && !model.acceptsTyping)
        model.activationFailed = false
        begin()
        model.applyCapabilities(["viewOnly"])
        model.applyCapabilities(["apps", "control", "activationReceipt", "windowReceiptIDs"])
        #expect(model.acceptsTyping && model.activating == nil)
    }

    // #14 D15 全屏窗口只能切换，单窗移动与批量移动都必须排除它。
    @MainActor @Test func fullScreenWindowCanBeSelectedButNotMoved() throws {
        var sent = [DesktopInput]()
        let model = DesktopApps { sent += $0 }
        model.applyCapabilities(["apps", "control", "activationReceipt", "windowReceiptIDs"])
        let app = DesktopApp(bundle: "editor", name: "Editor", icon: nil, front: true)
        model.accept(.apps([app]))
        model.toggle()
        model.showWindows(app)
        let json = #"{"bundle":"editor","windows":[{"id":7,"title":"A","minimized":false,"elsewhere":true,"front":false,"movable":true,"fullScreen":true},{"id":8,"title":"B","minimized":false,"elsewhere":true,"front":false,"movable":true}]}"#
        model.accept(try appReply(["t":"appWindows", "kind":"list", "msg":json]))
        #expect(model.movableIDs == [8])
        let count = sent.count
        model.moveHere([7])
        model.moveHere([7, 8])
        #expect(sent.count == count)
        model.raise(7)
        #expect(sent.last?.kind == "raise" && sent.last?.code == 7)
        model.accept(.raiseFailed(app.bundle, 7, request: model.selectionRevision))
        #expect(model.raiseFailed && !model.moveFailed && !model.acceptsTyping)
        model.dismissPreview()
        #expect(!model.raiseFailed && model.acceptsTyping)
    }

    // #14 G06 同一窗口的上一轮失败回执不得撤销本次正在等待的激活。
    @MainActor @Test func staleRaiseFailureCannotReopenWindowDeck() throws {
        let model = DesktopApps { _ in }
        model.applyCapabilities(["apps", "control", "activationReceipt", "windowReceiptIDs"])
        let app = DesktopApp(bundle: "editor", name: "Editor", icon: nil, front: true)
        model.accept(.apps([app]))
        model.toggle()
        model.showWindows(app)
        let row = DesktopWindow(id: 7, title: "", minimized: false, elsewhere: false, front: false)
        model.accept(.windows(.init(bundle: app.bundle, windows: [row])))
        model.raise(row.id)
        let request = model.selectionRevision
        model.accept(try appReply(["t": "appWindows", "kind": "raiseFailed", "code": 7,
                                   "msg": app.bundle, "t0": request - 1]))
        #expect(model.activating == app.bundle && !model.expanded && !model.acceptsTyping)
        model.accept(try appReply(["t": "appWindows", "kind": "raiseFailed", "code": 7,
                                   "msg": app.bundle, "t0": request]))
        #expect(model.activating == nil && model.expanded && model.failed)
        #expect(!model.acceptsTyping)
        model.dismissPreview()
        #expect(model.acceptsTyping)
    }

    @MainActor @Test func windowMoveUsesOnlyOffscreenTargetsFromCurrentPreview() throws {
        var sent: [DesktopInput] = []
        let model = DesktopApps { sent += $0 }
        let app = DesktopApp(bundle: "a", name: "A", icon: nil, front: true)
        model.toggle()
        model.accept(.apps([app]))
        model.showWindows(app)
        let rows = (0..<5).map { index in
            DesktopWindow(id: index, title: "", minimized: index == 3, elsewhere: index != 0,
                          front: false, movable: index == 4 ? nil : true)
        }
        model.accept(.windows(.init(bundle: "a", windows: rows)))
        #expect(model.movableIDs == [1, 2])
        let before = sent.count
        model.moveHere([0])
        model.moveHere([1, 4])
        model.moveHere([3])
        #expect(sent.count == before)
        model.moveHere([1, 2])
        model.moveHere([1])
        #expect(sent.count == before + 1 && sent.last?.windowIDs == [1, 2])
        #expect(sent.last?.kind == "moveHere" && sent.last?.msg == "a" && model.loading)
        model.accept(.movement("b", 1, true))
        #expect(model.loading && !model.acceptsTyping)
        model.accept(try appReply(["t":"appWindows", "kind":"moveFailed", "code":1, "msg":"a"]))
        #expect(model.failed && model.moveFailed && model.expanded)
        #expect(!model.acceptsTyping)
        model.showWindows(app)
        #expect(model.loading && !model.moveFailed)
        model.accept(.windows(.init(bundle: "a", windows: rows)))
        model.moveHere([2])
        #expect(sent.last?.windowIDs == [2])
        model.accept(try appReply(["t":"appWindows", "kind":"moved", "code":2, "msg":"a"]))
        #expect(!model.expanded && model.preview == nil && !model.loading && model.acceptsTyping)
    }

    @MainActor @Test func windowDragRaisesOnlyCurrentPreview() throws {
        var sent: [DesktopInput] = []
        let model = DesktopApps { sent += $0 }
        let a = DesktopApp(bundle: "a", name: "A", icon: nil, front: true)
        let b = DesktopApp(bundle: "b", name: "B", icon: nil, front: false)
        model.toggle()
        model.accept(.apps([a, b]))
        model.showWindows(a)
        model.activate(a)
        #expect(sent.last?.t == "appWindows" && sent.last?.msg == "a")
        let old = model.revision
        model.showWindows(b)
        #expect(sent.suffix(2).map(\.kind) == ["done", "list"])
        model.timedOut(old)
        model.accept(.windows(.init(bundle: "a", windows: [])))
        #expect(model.loading)
        let windows = #"{"bundle":"b","windows":[{"id":17,"title":"Readme","minimized":true,"elsewhere":false,"front":false}],"total":1}"#
        model.accept(try appReply(["t":"appWindows", "kind":"list", "msg":windows]))
        #expect(model.windows.first?.minimized == true)
        model.setFrame(CGRect(x: 10, y: 10, width: 60, height: 60), for: 17)
        model.endDrag(.zero)
        #expect(model.expanded)
        model.confirmsActivation = true
        model.endDrag(CGPoint(x: 20, y: 20))
        #expect(!model.expanded && model.windows.isEmpty)
        let event = try #require(sent.last)
        #expect(event.t == "appWindows" && event.kind == "raise")
        #expect(event.msg == "b" && event.code == 17)
        #expect(event.t0 == model.selectionRevision && !model.acceptsTyping)
        model.accept(.raiseFailed("a", 17))
        #expect(!model.expanded)
        model.accept(try appReply(["t":"appWindows","kind":"raiseFailed","msg":"b","code":17]))
        #expect(model.expanded && model.failed && model.preview?.id == "b")
        #expect(model.activating == nil)
        model.showWindows(b)
        model.accept(.windows(.init(bundle: "b", windows: [], reason: "unavailable")))
        #expect(model.failed && !model.loading)
        model.showWindows(b)
        model.timedOut(model.revision)
        #expect(model.failed && !model.loading)
        model.close()
        #expect(sent.last?.kind == "done" && model.preview == nil)
    }

    // #14 G07 只订阅当前列表里的可见普通窗口，收起后不能接受迟到的预览。
    @MainActor @Test func visibleWindowSubscriptionsFollowDeckAndRejectStaleLists() throws {
        var sent = [DesktopInput]()
        let model = DesktopApps { sent += $0 }
        model.livePreviews = true
        let app = DesktopApp(bundle: "a", name: "A", icon: nil, front: true)
        model.toggle()
        model.accept(.apps([app]))
        model.showWindows(app)
        let old = try #require(sent.last?.t0)
        model.showWindows(app)
        let current = try #require(sent.last?.t0)
        let rows = [1, 2, 3].map { DesktopWindow(id: $0, title: "Same", minimized: $0 == 3, elsewhere: false, front: false) }
        model.accept(.windows(.init(bundle: "a", windows: rows, request: old)))
        #expect(model.loading && model.windows.isEmpty)
        model.accept(.windows(.init(bundle: "a", windows: rows, request: current)))
        model.watch([3, 2, 1, 99, 1], request: current)
        #expect(sent.last?.kind == "watch" && sent.last?.t0 == current && sent.last?.windowIDs == [1, 2])
        let count = sent.count
        model.watch([1, 2], request: current)
        model.watch([], request: old)
        #expect(sent.count == count)
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let picture = try appReply(["t":"appWindows", "kind":"picture", "msg":"a", "code":1, "img":png])
        model.accept(picture)
        #expect(model.pictures[1] != nil)
        model.accept(try appReply(["t":"appWindows", "kind":"unavailable", "msg":"a", "code":1]))
        #expect(model.pictures.isEmpty)
        model.accept(picture)
        model.watch([2], request: current)
        model.accept(picture)
        #expect(model.pictures.isEmpty && sent.last?.windowIDs == [2])
        model.watch([], request: current)
        #expect(sent.last?.windowIDs == [])
        model.close()
        model.watch([1], request: current)
        #expect(sent.last?.kind == "done")
    }

    @MainActor @Test func previewImagesStayWithinRequestedWindowAndSession() throws {
        let model = DesktopApps { _ in }
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let app = DesktopApp(bundle: "a", name: "A", icon: png, front: true)
        model.toggle()
        model.accept(.apps([app]))
        #expect(model.icons["a"] != nil)
        model.showWindows(app)
        let window = DesktopWindow(id: 5, title: "", minimized: false, elsewhere: false, front: true)
        model.accept(.windows(.init(bundle: "a", windows: [window])))
        let picture = try appReply(["t":"appWindows","kind":"picture","msg":"a","code":5,"img":png])
        let data = try #require(Data(base64Encoded: png))
        model.accept(.picture("b", 5, data))
        model.accept(.picture("a", 6, data))
        #expect(model.pictures.isEmpty)
        model.accept(picture)
        #expect(model.pictures[5] != nil)
        model.close()
        model.accept(picture)
        model.accept(.apps([]))
        #expect(model.pictures.isEmpty && model.icons.isEmpty)
    }

    @Test func pairingPointPreservesLeadingZero() {
        let point = Pairing.generator(code: "012345", sid: Data(0...32))
        #expect(point.base64EncodedString() == "dDFPjmnx0PBUk8HJs+gWluN2AgjXN4U4SqEPM7ZivE4=")
    }

    @Test func handshakeEnvelope() {
        var noise = NoiseXX()
        let bytes = noise.first()
        #expect(bytes.count == 34)
        #expect(bytes.starts(with: [0x54, 1]))
    }

    /// Mac 端握手第二条消息里到「加密的静态公钥」为止的部分；身份核对发生在这之后，其余内容用零填充。
    private static func hostReply(to hello: Data, hostKey: NoiseXX.Key) throws -> Data {
        var name = Data("Noise_XX_25519_AESGCM_SHA256".utf8)
        name.append(Data(repeating: 0, count: 32 - name.count))
        var hash = Data(SHA256.hash(data: name + Data("Towa/1".utf8)))
        func mix(_ bytes: Data) { hash = Data(SHA256.hash(data: hash + bytes)) }
        let viewer = Data(hello.dropFirst(2))
        mix(viewer)
        mix(Data())
        let ephemeral = NoiseXX.Key()
        let share = ephemeral.publicKey.rawRepresentation
        mix(share)
        let secret = try ephemeral.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: viewer))
        let derived = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret.withUnsafeBytes { Data($0) }),
                                             salt: name, outputByteCount: 64)
        var cipher = WireCipher(derived.withUnsafeBytes { Data($0.suffix(32)) })
        let sealed = try cipher.seal(hostKey.publicKey.rawRepresentation, ad: hash)
        return Data([0x54, 1]) + share + sealed + Data(repeating: 0, count: 16)
    }

    // #8 Mac 重装 Towa 后静态公钥变化：必须报告为身份变化，不能与「Mac 拒绝会话」混为一类，
    // 否则界面给不出重新配对的出路。
    @Test func changedHostKeyIsReportedAsAnIdentityChange() throws {
        var noise = NoiseXX()
        let reply = try Self.hostReply(to: noise.first(), hostKey: NoiseXX.Key())
        #expect(throws: LinkError.identityChanged) {
            _ = try noise.finish(reply, identity: NoiseXX.Key(), knownHost: Data(repeating: 7, count: 32))
        }
    }

    // #14 B06 即使还没输入任何数字，也要区分 Mac 主动结束和配对过期。
    @Test func pairingEndDoesNotWaitForCodeSubmission() async {
        let pending = ViewerPairing(hash: Data(repeating: 1, count: 32), attempt: 1)
        await #expect(throws: LinkError.endedAtMac) {
            try await pending.proof { AuthPacket(t: "pairingCancelled") }
        }
        await #expect(throws: LinkError.pairingExpired) {
            try await pending.proof { AuthPacket(t: "pairingExpired") }
        }
        await #expect(throws: LinkError.rejected) {
            try await pending.proof { AuthPacket(t: "pair2") }
        }
    }

    @Test func pairingAllowsOnlyOneSharePerAttempt() async throws {
        let pending = ViewerPairing(hash: Data(repeating: 1, count: 32), attempt: 1)
        let first = try await pending.share(code: "000042")
        #expect(first.t == "pair1" && first.y?.count == 32)
        await #expect(throws: LinkError.rejected) { try await pending.share(code: "000043") }
    }

    @Test func busyMacOnlyRetriesAnInterruptedDesktop() {
        #expect(throws: LinkError.hostBusy) { try AuthPacket(t: "busy").checked() }
        var retry = ReconnectPolicy()
        let now = ContinuousClock.now
        #expect(retry.retry(after: LinkError.hostBusy, at: now) == nil)
        retry.connected(at: now)
        for delay in [Duration.milliseconds(300), .seconds(1), .seconds(2), .seconds(4)] {
            #expect(retry.retry(after: LinkError.hostBusy, at: now) == delay)
        }
        #expect(retry.retry(after: LinkError.hostBusy, at: now) == nil)
    }

    // #14 B08 主机端凭据写入失败必须与配对码错误、断网分别处理。
    @Test func hostStorageFailureDoesNotTriggerReconnect() throws {
        let packet = try JSONDecoder().decode(AuthPacket.self, from: Data(#"{"t":"storageFailed"}"#.utf8))
        #expect(throws: LinkError.hostPairingStorage) { try packet.checked() }
        #expect(try AuthPacket(t: "ok").checked().t == "ok")
        for error in [LinkError.pairingRead, .pairingWrite, .hostPairingStorage] {
            var retry = ReconnectPolicy()
            retry.connected(at: .now)
            #expect(retry.retry(after: error, at: .now) == nil)
            #expect(retry.attempts == 0)
        }
    }

    @Test func encryptedMessagesRequireCorrectOrder() throws {
        let key = Data(0..<32)
        var sender = WireCipher(key)
        var receiver = WireCipher(key)
        let a = try sender.seal(Data([0x31]))
        let b = try sender.seal(Data([0x10]))
        #expect(try receiver.open(a) == Data([0x31]))
        #expect(try receiver.open(b) == Data([0x10]))
        #expect(throws: (any Error).self) { try receiver.open(a) }
    }

    @Test func parameterLengthsAreBigEndian() throws {
        let frame = Data([2, 3, 0, 2, 64, 1, 0, 1, 66, 0, 1, 68])
        #expect(try DesktopVideo.unpack(frame) == [Data([64,1]), Data([66]), Data([68])])
        #expect(throws: LinkError.malformed) { try DesktopVideo.unpack(frame.dropLast()) }
    }

    private func automaticPackets() throws -> [Data] {
        let resolution = try #require(DesktopResolution.resolve(width: 0, available: CGSize(width: 350, height: 676)))
        return try StreamOptions(resolution: resolution).packets()
    }

    @Test func negotiatesTowaBeforeDisplayOptions() throws {
        let requests = try automaticPackets().map { data in
            #expect(data.first == 0x10)
            return try #require(JSONSerialization.jsonObject(with: data.dropFirst()) as? [String: Any])
        }
        #expect(requests.compactMap { $0["t"] as? String } == ["hello"])
        #expect(requests[0]["w"] as? Int == 700)
        #expect(requests[0]["h"] as? Int == 1352)
        #expect(requests[0]["scale"] as? Int == 2)
        #expect(requests[0]["v"] as? Int == 1)
        #expect(requests[0]["usageSubtitle"] as? Bool == true)
    }

    // #12 键盘、候选词、多行草稿和沉浸模式只改变本地视口，不能重配 Mac。
    @MainActor @Test func keyboardAndControlsKeepOneResolutionPerOrientation() throws {
        let portrait = CGSize(width: 440, height: 956)
        let landscape = CGSize(width: 956, height: 440)
        let sequence: [(CGSize, CGSize)] = [
            (portrait, CGSize(width: 440, height: 760)),
            (portrait, CGSize(width: 440, height: 384)),
            (portrait, CGSize(width: 440, height: 362)),
            (portrait, CGSize(width: 440, height: 340)),
            (portrait, CGSize(width: 440, height: 321)),
            (portrait, CGSize(width: 440, height: 860)),
            (landscape, CGSize(width: 832, height: 190)),
            (landscape, CGSize(width: 832, height: 440)),
            (landscape, CGSize(width: 832, height: 419)),
            (portrait, CGSize(width: 440, height: 384))
        ]
        let layout = DesktopWindowLayout()
        var changes: [DesktopResolution] = []
        for (window, visible) in sequence {
            let safe = window == landscape
                ? UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 62)
                : UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)
            layout.update(DesktopWindowGeometry(size: window, insets: safe), phone: true)
            let target = try #require(layout.current?.resolution(width: 0, phone: true))
            if changes.last != target { changes.append(target) }
            let frame = DesktopViewport().frame(in: CGRect(origin: .zero, size: visible),
                                                aspect: CGFloat(target.width) / CGFloat(target.height))
            #expect(frame.width <= visible.width + 0.01 && frame.height <= visible.height + 0.01)
        }
        try #require(changes.count == 3)
        #expect(changes.first == changes.last)
        #expect(changes.first == DesktopResolution(width: 700, height: 1208, scale: 2))
        #expect(changes[1] == DesktopResolution(width: 1324, height: 700, scale: 2))
    }

    // #12 手机窗口宽高对调时直接切换，首次连接和非旋转重排仍等待布局稳定。
    @MainActor @Test func phoneRotationUsesWindowGeometryWithoutAnExtraWait() {
        let layout = DesktopWindowLayout()
        let portrait = DesktopWindowGeometry(size: CGSize(width: 440, height: 956), insets: .zero)
        let landscape = DesktopWindowGeometry(size: CGSize(width: 956, height: 440), insets: .zero)
        layout.update(portrait, phone: true)
        #expect(layout.resizeDelay == .milliseconds(150))
        layout.update(landscape, phone: true)
        #expect(layout.resizeDelay == .zero)
        layout.update(portrait, phone: true)
        #expect(layout.resizeDelay == .zero)
        layout.update(.init(size: CGSize(width: 440, height: 900), insets: .zero), phone: true)
        #expect(layout.resizeDelay == .milliseconds(150))
        let tablet = DesktopWindowLayout()
        tablet.update(portrait, phone: false)
        tablet.update(landscape, phone: false)
        #expect(tablet.resizeDelay == .milliseconds(220))
    }

    @MainActor @Test func windowGeometrySurvivesInsetsButTracksRealIPadResizes() throws {
        let layout = DesktopWindowLayout()
        let size = CGSize(width: 834, height: 1194)
        let normal = DesktopWindowGeometry(size: size, insets: UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0))
        layout.update(normal, phone: false)
        let before = try #require(layout.current?.resolution(width: 0, phone: false))
        layout.update(.init(size: size, insets: .zero), phone: false)
        #expect(layout.current == normal)
        layout.update(.init(size: CGSize(width: 600, height: 900), insets: .zero), phone: false)
        let after = try #require(layout.current?.resolution(width: 0, phone: false))
        #expect(after.resize(from: before, mode: .extended) != nil)
        #expect(after.resize(from: before, mode: .mirrored) == nil)
        #expect(layout.current?.resolution(width: 1440, phone: false) == normal.resolution(width: 1440, phone: false))
    }

    @Test func liveCanvasFollowsRotationWithoutSwitchingScreens() throws {
        let portrait = try #require(DesktopResolution.resolve(width: 0, available: CGSize(width: 350, height: 676)))
        let landscape = try #require(DesktopResolution.resolve(width: 0, available: CGSize(width: 676, height: 350)))
        #expect(portrait.resize(from: portrait, mode: .extended) == nil)
        #expect(landscape.resize(from: portrait, mode: .mirrored) == nil)
        #expect(landscape.resize(from: portrait, mode: .exclusive) != nil)
        let command = try #require(landscape.resize(from: portrait, mode: .extended))
        let data = try command.packet()
        #expect(data.first == 0x10)
        let json = try #require(JSONSerialization.jsonObject(with: data.dropFirst()) as? [String: Any])
        #expect(json["t"] as? String == "canvas")
        #expect(json["w"] as? Int == 1352)
        #expect(json["h"] as? Int == 700)
        #expect(json["scale"] as? Int == 2)
        #expect(json["hz"] as? Int == 60)
        #expect(json["kind"] == nil)
    }

    // #12 会话工具栏：切到横屏时，避免把临时的超宽画布放大到 1920 pt。
    @Test func phoneLandscapeLimitsTheLongEdgeDuringRelayout() throws {
        let narrow = try #require(DesktopResolution.resolve(width: 0, available: CGSize(width: 831, height: 217)))
        #expect(narrow.width == 1548)
        #expect(narrow.height == 404)
        let full = try #require(DesktopResolution.resolve(width: 0, available: CGSize(width: 832, height: 440)))
        #expect(full.width == 1324)
        #expect(full.height == 700)
    }

    @Test func adaptiveCanvasUsesAvailableSpaceWithinPixelBudget() throws {
        #expect(DesktopResolution.resolve(width: 0, available: .zero) == nil)
        for size in [CGSize(width: 1024, height: 768), CGSize(width: 860, height: 225),
                     CGSize(width: 384, height: 1010), CGSize(width: 440, height: 716)] {
            let canvas = try #require(DesktopResolution.resolve(width: 0, available: size))
            #expect(canvas.scale == 2)
            #expect(max(canvas.width, canvas.height) <= 1920)
            let fitted = DesktopViewport().frame(in: CGRect(origin: .zero, size: size),
                                                 aspect: CGFloat(canvas.width) / CGFloat(canvas.height))
            #expect(abs(fitted.width - size.width) < 2)
            #expect(abs(fitted.height - size.height) < 2)
        }
    }

    @Test func inputUsesControlEnvelopeAndPreservesComposition() throws {
        let text = "修复登录问题\n保留 SwiftUI"
        let packet = try DesktopInput(t: "text", msg: text).packet()
        #expect(packet.first == 0x10)
        let json = try JSONSerialization.jsonObject(with: packet.dropFirst()) as? [String: String]
        #expect(json == ["t": "text", "msg": text])
    }

    @Test func shortcutReleasesSameKey() {
        let events = DesktopInput.key(6, mods: 2)
        #expect(events.map(\.down) == [true, false])
        #expect(events.allSatisfy { $0.t == "key" && $0.code == 6 && $0.mods == 2 })
    }

    @Test func dragClampsToDesktopEdges() {
        let size = CGSize(width: 400, height: 250)
        #expect(DesktopInput.normalized(CGPoint(x: 100, y: 125), in: size) == CGPoint(x: 0.25, y: 0.5))
        #expect(DesktopInput.normalized(CGPoint(x: -10, y: 260), in: size) == CGPoint(x: 0, y: 1))
    }

    @Test func waitsForKeyframeBeforeDeltas() throws {
        var video = DesktopVideo()
        let delta = Data([1, 0]) + Data(repeating: 0, count: 20)
        #expect(try video.consume(delta) == nil)
        _ = try video.consume(Data([2, 3, 0, 1, 64, 0, 1, 66, 0, 1, 68]))
        #expect(try video.consume(delta) == nil)
    }

    @Test func heartbeatCarriesTimestampToPreventIdleDisconnect() throws {
        let packet = try DesktopInput.heartbeat().packet()
        let json = try #require(JSONSerialization.jsonObject(with: packet.dropFirst()) as? [String: Any])
        #expect(json["t"] as? String == "ping")
        #expect(try #require(json["t0"] as? Int) > 0)
    }

    @Test func bringingWindowsRequiresExplicitAction() throws {
        let packet = try DesktopInput.bringWindows.packet()
        for request in try automaticPackets() {
            let fields = try #require(JSONSerialization.jsonObject(with: request.dropFirst()) as? [String: Any])
            #expect(fields["t"] as? String != "windows")
        }
        let json = try JSONSerialization.jsonObject(with: packet.dropFirst()) as? [String: String]
        #expect(json == ["t": "windows", "kind": "bring"])
    }

    @Test func keepsDeltaFramesAfterFirstPicture() throws {
        // 用 VideoToolbox 编码的两帧纯黑画面，依次为参数集、关键帧和增量帧。
        let packets = try [
            "AgMAGEABDAH//wFgAAADALAAAAMAAAMAPBcCQAApQgEBAWAAAAMAsAAAAwAAAwA8oBQgIHCPiBe5FkUv/Ln8T+sBagQEBAEAB0QBwHLwUyQ=",
            "AQEAAAAAAAAAAAAAAAAAAAAAAAAANCgBrzELY5roheh//u5StuYmGv/8xz/y3pf4WHSM6JF5Qbq7mbwXAvhJr7ZXzQRH+4VtEKA=",
            "AQAAAAAAAAAAAAAAAAAAAAAAAAAAJAIB0AGsQhHPoPd0NCFgk3wO71elAQwAHyAPmgKoAFXKPyhNIA==",
        ].map { try #require(Data(base64Encoded: $0)) }
        var video = DesktopVideo()
        let frames = try packets.compactMap { try video.consume($0) }
        video.requireKeyframe()
        #expect(try video.consume(packets[2]) == nil)
        #expect(try video.consume(packets[1]) != nil)
        #expect(frames.count == 2)
        #expect(frames.allSatisfy { $0.size == CGSize(width: 128, height: 128) })
    }

    @Test func coalescesOnlyUnsentMotionWithinGesture() {
        var pending = PendingInput()
        pending.append([.pointer("down", .zero)])
        for i in 1...1000 {
            pending.append([.pointer("drag", CGPoint(x: Double(i)/1000, y: 0))])
        }
        pending.append([.pointer("up", .zero)])
        pending.append([.pointer("move", .zero)])
        pending.append(DesktopInput.key(40))
        let result = pending.take()
        #expect(result.compactMap(\.kind) == ["down", "drag", "up", "move"])
        #expect(result[1].x == 1)
        #expect(result.compactMap(\.down) == [true, false])
        #expect(pending.take().isEmpty)
    }

    @Test func scrollDistanceSurvivesCoalescing() throws {
        var pending = PendingInput()
        pending.append([DesktopInput(t: "scroll", x: 1, dx: 3, dy: 4),
                        DesktopInput(t: "scroll", x: 1, dx: -1, dy: 5)])
        let event = try #require(pending.take().first)
        #expect(event.x == 1 && event.dx == 2 && event.dy == 9)
    }

    @Test func batchingPreservesRecordBoundaries() {
        #expect(DesktopSocket.framed([Data([1]), Data([2, 3])]) == Data([0,0,0,1,1,0,0,0,2,2,3]))
    }

    @Test func quietDesktopIsHealthyUntilRepliesStop() {
        let now = ContinuousClock.now
        var health = StreamHealth(now: now)
        for i in 1...120 {
            let tick = now + .seconds(i)
            health.lastReceived = tick
            health.pong(i * 1_000_000, nowMicros: i * 1_000_000 + 12_000)
            #expect(health.action(at: tick) == .ping)
        }
        #expect(health.roundTripMS == 12 && health.pongs == 120)
        #expect(health.action(at: now + .seconds(126)) == .reconnect)
    }

    @Test func repairWaitsForKeyframeAndLimitsRequests() {
        let now = ContinuousClock.now
        var health = StreamHealth(now: now)
        health.needsKeyframe(at: now)
        #expect(health.action(at: now) == .keyframe)
        #expect(health.action(at: now + .milliseconds(250)) == .ping)
        #expect(health.action(at: now + .seconds(1)) == .keyframe)
        health.lastReceived = now + .seconds(6)
        health.pong(1, nowMicros: 2)
        #expect(health.action(at: health.lastReceived) == .reconnect)
        health.recovered()
        #expect(health.action(at: health.lastReceived) == .ping)
    }

    @Test func reconnectOnlyAfterEstablishedSessionAndBoundRetries() {
        let now = ContinuousClock.now
        var policy = ReconnectPolicy()
        #expect(policy.retry(after: LinkError.closed, at: now) == nil)
        policy.connected(at: now)
        #expect(policy.retry(after: LinkError.rejected, at: now) == nil)
        #expect(policy.retry(after: CancellationError(), at: now) == nil)
        for _ in 0..<4 {
            #expect(policy.retry(after: LinkError.closed, at: now) != nil)
        }
        #expect(policy.retry(after: LinkError.closed, at: now) == nil)
        policy.connected(at: now)
        #expect(policy.retry(after: LinkError.closed, at: now + .seconds(20)) == .milliseconds(300))
    }

    #if DEBUG
    // #14 K13 应用列表和心跳不能挤掉上一段会话的退出原因与采样。
    // #14 C01、C08 网络回调延迟到下一次重连时仍能区分两次拨号，不推算缺失的耗时。
    @Test func networkTimingSeparatesAttemptsAndUnknownStages() {
        let now = ContinuousClock.now
        let browser = NetworkAttempt(id: "first", start: now)
        let dial = NetworkAttempt(id: "second", start: now + .milliseconds(100))
        #expect(browser.line("browse ready", at: now + .milliseconds(200)) == "network first browse ready elapsedMs=200")
        #expect(dial.line("ready", at: now + .milliseconds(200)) == "network second ready elapsedMs=100")
        let line = DialTrace.report(duration: 0.25, resolutions: ["cache:0", "query:10"], tcp: [0.02], retries: 1)
        #expect(line == "establishment totalMs=250 resolutionMs=cache:0,query:10 tcpMs=20 previous=1")
        let unknown = DialTrace.report(duration: 0.01, resolutions: [], tcp: [], retries: 0)
        #expect(unknown.contains("resolutionMs=unknown tcpMs=unknown"))
        let rows = ["1 session example handshake"] + (1...200).map { "\($0) network dial" }
        let saved = LinkTrace.updated(rows.joined(separator: "\n"), with: "300 end user")
        #expect(saved.contains("1 session example handshake") && saved.contains("1 network dial"))
    }

    // #14 E12、K13 调试版独立保留一小时资源读数和首尾，不能与画面日志争抢配额。
    @Test func resourcesSurviveNoisyViewerTraceAndReportGaps() {
        let start = ContinuousClock.now
        var sampling = StreamSampling(start: start)
        var rows = ["0 resources id start"]
        for index in 1...120 {
            let time = start + .seconds(index * 30) + .milliseconds(250)
            sampling.lastFrame = time - .milliseconds(25)
            let due = sampling.due(at: time)
            #expect(due)
            rows.append("\(index) resources id sample " + sampling.summary(at: time, viewer: true))
            for _ in 0..<3 { rows.append("\(index) seconds 30 frames 100") }
        }
        let resumed = start + .seconds(3700)
        let due = sampling.due(at: resumed)
        #expect(due)
        rows.append("121 resources id end " + sampling.summary(at: resumed, viewer: true))
        rows += Array(repeating: "122 apps count 1", count: 100)
        let trace = LinkTrace.updated(rows.joined(separator: "\n"), with: "123 end user")
        #expect(trace.hasPrefix("0 resources id start\n"))
        #expect(trace.contains("60 resources id sample samples=60 missed=0 lastEnqueuedAgeMs=25"))
        #expect(trace.contains("121 resources id end samples=121 missed=2"))
        #expect(trace.split(separator: "\n").filter { $0.contains(" resources ") }.count == 122)
    }

    @Test func longTraceRetainsMilestonesAndHalfMinuteSamples() {
        let trace = ["100 session abcdef123456 handshake", "200 picture ready retry 0",
                     "300 seconds 30 frames 55", "350 navigation visibility=visible previous=noMatches elapsedMs=2000",
                     "375 navigation press=failed", "400 suspended"]
        let history = (trace + (1...120).map { "\($0 + 400) apps count 12" }).joined(separator: "\n")
        let next = LinkTrace.updated(history, with: "800 foreground resume")
        #expect(trace.allSatisfy { next.contains($0) })
        #expect(!next.contains("401 apps count 12"))
        #expect(next.hasSuffix("800 foreground resume"))
    }

    // #14 A12/B01 长会话后仍要能区分输入界面、自动提交与证明是否发出。
    @Test func pairingMilestonesSurviveAppAndFrameUpdates() {
        let steps = ["110 pairing fieldShown", "120 pairing autoSubmit", "125 pairing shareSent",
                     "130 pairing challengeReceived", "140 pairing proofSent", "150 pairing saved"]
        let before = (steps + (1...100).map { "\($0 + 200) apps count 18" }).joined(separator: "\n")
        let next = LinkTrace.updated(before, with: "500 end user")
        #expect(steps.allSatisfy { next.contains($0) })
    }

    @Test func diagnosticsRetainExitAcrossNextLaunch() {
        let history = (0...90).map(String.init).joined(separator: "\n")
        let ended = LinkTrace.updated(history, with: "end background")
        let launched = LinkTrace.updated(ended, with: "hosts 1")
        let lines = launched.split(separator: "\n")
        #expect(lines.count == 80)
        #expect(Array(lines.suffix(2)) == ["end background", "hosts 1"])
    }
    #endif

    @Test func letterboxRejectsTapsButClampsDragRelease() {
        let view = DesktopViewport()
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 700)
        #expect(view.frame(in: bounds, aspect: 1.6) == CGRect(x: 0, y: 225, width: 400, height: 250))
        let edge = CGPoint(x: 200, y: 30)
        #expect(view.remote(edge, in: bounds, aspect: 1.6) == nil)
        #expect(view.remote(edge, in: bounds, aspect: 1.6, clamp: true) == CGPoint(x: 0.5, y: 0))
    }

    @Test func pinchKeepsCodeUnderFingersAndLimitsScale() throws {
        var view = DesktopViewport()
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 250)
        let anchor = CGPoint(x: 120, y: 95)
        let expected = try #require(view.remote(anchor, in: bounds, aspect: 1.6))
        view.transform(from: anchor, to: anchor, factor: 3, in: bounds, aspect: 1.6)
        let actual = try #require(view.remote(anchor, in: bounds, aspect: 1.6))
        #expect(abs(actual.x - expected.x) < 0.000001)
        #expect(abs(actual.y - expected.y) < 0.000001)
        view.transform(from: anchor, to: anchor, factor: 10, in: bounds, aspect: 1.6)
        #expect(view.zoom == 6)
        view.transform(from: anchor, to: anchor, factor: 0.01, in: bounds, aspect: 1.6)
        #expect(view.frame(in: bounds, aspect: 1.6) == bounds)
    }

    @Test func panAndKeyboardResizePreserveFocus() throws {
        var view = DesktopViewport()
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 500)
        let mid = CGPoint(x: 200, y: 250)
        view.transform(from: mid, to: CGPoint(x: 120, y: 210), factor: 4, in: bounds, aspect: 1.6)
        let small = CGRect(x: 0, y: 0, width: 400, height: 200)
        let point = try #require(view.remote(CGPoint(x: 200, y: 100), in: small, aspect: 1.6))
        #expect(point == CGPoint(x: 0.55, y: 0.54))
        view.transform(from: mid, to: CGPoint(x: 9000, y: 9000), factor: 1, in: bounds, aspect: 1.6)
        #expect(view.frame(in: bounds, aspect: 1.6).origin == .zero)
    }

    @Test func relativePointerUsesZoomAndRevealsEdge() {
        var view = DesktopViewport()
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 250)
        let mid = CGPoint(x: 200, y: 125)
        view.transform(from: mid, to: mid, factor: 2, in: bounds, aspect: 1.6)
        let point = view.pointer(from: view.center, delta: CGPoint(x: 100, y: -500), in: bounds, aspect: 1.6)
        #expect(point == CGPoint(x: 0.625, y: 0))
        view.reveal(point, in: bounds, aspect: 1.6)
        #expect(view.frame(in: bounds, aspect: 1.6).minY == 0)
    }

    @Test func returnWindowUsesMonotonicTime() {
        let now = ContinuousClock.now
        let saved = ReturnSession(host: "dev", left: now, viewport: DesktopViewport())
        #expect(saved.canResume(at: now + .seconds(119)))
        #expect(!saved.canResume(at: now + .seconds(120)))
    }

    @Test func incomingVideoCannotHideLostHeartbeatReplies() {
        // #1 真机仍收到画面，但 Mac 在 21 秒后因上行静默关闭会话。
        let t = ContinuousClock.now
        var health = StreamHealth(now: t)
        health.pong(1, nowMicros: 101)
        health.lastReceived = t + .seconds(7)
        #expect(health.action(at: health.lastReceived) == .reconnect)
    }

    @Test func dataModeNeedsSustainedLatencyAndRecoversGradually() {
        var health = StreamHealth(now: .now)
        var stamp = 0
        func sample(_ ms: Int, constrained: Bool = false) -> String? {
            stamp += 1
            health.pong(stamp, nowMicros: stamp + ms * 1000)
            return health.qualityChange(constrained: constrained)
        }
        #expect(sample(200) == nil)
        #expect(sample(10) == nil)
        #expect(sample(170) == nil)
        #expect(sample(160) == nil)
        #expect(sample(180) == "low")
        for _ in 0..<9 { #expect(sample(30) == nil) }
        #expect(sample(30) == "full")
        #expect(sample(10, constrained: true) == "low")
        for _ in 0..<12 { #expect(sample(10, constrained: true) == nil) }
    }

    // PR #24 审查：低数据模式触发的降档须标记为受限路径，否则主机会把它当作单纯的往返抖动而保持原码率。
    @Test func constrainedLowIsMarkedForTheHost() {
        let health = StreamHealth(now: .now)
        let constrained = health.request("low", constrained: true)
        #expect(constrained.t == "data" && constrained.kind == "low" && constrained.msg == "constrained")
        #expect(health.request("low", constrained: false).msg == nil)
        #expect(health.request("full", constrained: true).msg == nil)
    }

    @Test func displayModeRequiresHostConfirmation() throws {
        func mode(_ json: String) throws -> DisplayMode {
            DisplayMode(try JSONDecoder().decode(DesktopUpdate.self, from: Data(json.utf8)))
        }
        let mirror = try mode(#"{"t":"screens","kind":"beside","mirrored":true}"#)
        #expect(mirror == .mirrored)
        #expect(!mirror.canBringWindows)
        let extended = try mode(#"{"t":"screens","kind":"beside","mirrored":false}"#)
        #expect(extended == .extended)
        #expect(extended.canBringWindows)
        #expect(try mode(#"{"t":"screens","kind":"beside"}"#) == .unknown)
        #expect(try mode(#"{"t":"screens","kind":"only"}"#) == .exclusive)
        #expect(try mode(#"{"t":"cursor","mirrored":true}"#) == .unknown)
    }

    @Test func pastedCodeAppendsWithoutSubmittingOrChangingIndentation() {
        let text = PromptText.append(["    let x = 1", "中文"], to: "检查下面的代码\n")
        #expect(text == "检查下面的代码\n    let x = 1\n中文")
        #expect(PromptText.append([""], to: "保留") == "保留")
        #expect(PromptText.append(["B"], to: "A") == "A\nB")
    }

    @Test func shortcutRoundTripAndVisibility() {
        let palette = DesktopShortcut(code: 19, mods: 9)
        let terminal = DesktopShortcut(code: 53, mods: 2)
        let saved = DesktopShortcut.encode([palette, terminal])
        #expect(palette.title == "⇧⌘P")
        #expect(palette.events.compactMap(\.down) == [true, false])
        #expect(palette.events.allSatisfy { $0.mods == 9 && $0.code == 19 })
        #expect(DesktopShortcut.visible(saved, hidden: DesktopShortcut.encode([terminal])) == [palette])
        #expect(DesktopShortcut.visible(saved, hidden: "") == [palette, terminal])
        #expect(DesktopShortcut.decode(saved + "," + saved) == [palette, terminal])
    }
}

extension DesktopWireTests {
    @MainActor @Test func launchOnlyTargetsLastOnlineMac() {
        let now = ContinuousClock.now
        let launch = DesktopLaunchConnection(now: { now })
        #expect(launch.target(last: "Mac", online: ["Other"], enabled: true) == nil)
        #expect(launch.target(last: "Mac", online: ["Mac"], enabled: false) == nil)
        #expect(launch.target(last: "Mac", online: ["Other", "Mac"], enabled: true) == "Mac")
    }

    // #10 从 App 启动时开始计时，新窗口第一次搜索也沿用同一个截止时间。
    @MainActor @Test func lastMacConnectsOnlyDuringTheLaunchWindow() {
        let startedAt = ContinuousClock.now
        var now = startedAt
        let launch = DesktopLaunchConnection(now: { now })
        let launchWithoutDiscovery = DesktopLaunchConnection(now: { now })
        now = startedAt + .seconds(5) - .milliseconds(1)
        #expect(launch.target(last: "Mac", online: ["Mac"], enabled: true) == "Mac")
        now = startedAt + .seconds(5)
        #expect(launch.target(last: "Mac", online: ["Mac"], enabled: true) == nil)
        now = startedAt + .seconds(900)
        #expect(launchWithoutDiscovery.target(last: "Mac", online: ["Mac"], enabled: true) == nil)
    }

    // #10 一个窗口开始连接后，同一进程内的其他窗口不会再次自动连接。
    @MainActor @Test func startingAConnectionConsumesTheSharedLaunchOpportunity() {
        let now = ContinuousClock.now
        let launch = DesktopLaunchConnection(now: { now })
        #expect(launch.target(last: "Mac", online: ["Mac"], enabled: true) == "Mac")
        launch.didStartConnection()
        #expect(launch.target(last: "Mac", online: ["Mac"], enabled: true) == nil)
    }

    @Test func videoSettingsAreSentInSingleGreeting() throws {
        let fixed = try #require(DesktopResolution.resolve(width: 1920, available: CGSize(width: 440, height: 716)))
        let packets = try StreamOptions(resolution: fixed, fps: 60, kbps: 20000).packets()
        #expect(packets.count == 1)
        let json = try #require(JSONSerialization.jsonObject(with: packets[0].dropFirst()) as? [String: Any])
        #expect(json["h"] as? Int == 1200)
        #expect(json["w"] as? Int == 1920)
        #expect(json["kbps"] as? Int == 20000)
        #expect(json["fps"] as? Int == 60)
        #expect(json["scale"] as? Int == 1)
        #expect(json["v"] as? Int == 1)
    }

    @Test func doubleClickKeepsFirstTargetWithoutDelayingSingleClick() {
        var sequence = ClickSequence()
        let size = CGSize(width: 400, height: 300)
        func click(_ x: Double, _ t: Double) -> [DesktopInput] {
            sequence.click(at: .init(x: x, y: 0.5), time: t, size: size, button: 0)
        }
        #expect(click(0.5, 1).compactMap(\.kind) == ["down", "up"])
        #expect(click(0.51, 1.2).first?.x == 0.5)
        #expect(click(0.51, 2).first?.x == 0.51)
        #expect(click(0.7, 2.1).first?.x == 0.7)
    }

    // #17 短暂切后台应复用已就绪的连接，断网走重连，关闭恢复和超时应直接离开。
    @Test func briefBackgroundKeepsOnlyLiveSessionWithinGracePeriod() {
        let now = ContinuousClock.now
        let saved = ReturnSession(host: "Mac", left: now, viewport: .init())
        #expect(saved.action(at: now + .seconds(2), seconds: 120, live: true) == .reuse)
        #expect(saved.action(at: now + .seconds(2), seconds: 120, live: false) == .reconnect)
        #expect(saved.action(at: now + .seconds(8), seconds: 120, live: true) == .reconnect)
        #expect(saved.action(at: now + .seconds(2), seconds: 0, live: true) == .close)
        #expect(saved.action(at: now + .seconds(2), seconds: 2, live: true) == .close)
    }

    // #17 后台期间的静默不计作断线，恢复后仍要求收到真实心跳回复。
    @Test func resumedWatchdogKeepsCountersAndRequiresNewHeartbeats() {
        let start = ContinuousClock.now
        var health = StreamHealth(now: start)
        health.pong(10, nowMicros: 20)
        health.needsKeyframe(at: start)
        health.resume(at: start + .seconds(7))
        let first = health.action(at: start + .seconds(8))
        #expect(first == .ping && health.pongs == 1)
        health.lastReceived = start + .seconds(13)
        let lost = health.action(at: start + .seconds(13))
        #expect(lost == .reconnect)
    }

    @Test func usageSubtitleRejectsInvalidValuesAndExpiredWindows() {
        let now = Date(timeIntervalSince1970: 10)
        for value in [0, 75, 100] {
            #expect(CodexUsage(usedPercent: value, windowDurationMins: 10080, resetsAt: 11).valid(at: now))
        }
        #expect(!CodexUsage(usedPercent: 101, windowDurationMins: 300, resetsAt: nil).valid(at: now))
        #expect(!CodexUsage(usedPercent: 75, windowDurationMins: 0, resetsAt: nil).valid(at: now))
        #expect(!CodexUsage(usedPercent: 75, windowDurationMins: 300, resetsAt: 10).valid(at: now))
    }

    @Test func returnIntervalIsOptional() {
        let now = ContinuousClock.now
        let saved = ReturnSession(host: "Mac", left: now, viewport: .init())
        #expect(!saved.canResume(at: now, seconds: 0))
        #expect(!saved.canResume(at: now + .seconds(30), seconds: 30))
        #expect(saved.canResume(at: now + .seconds(150), seconds: 600))
    }
}

extension DesktopWireTests {
    @Test func secondaryClickBreaksDoubleClickSequence() {
        var seq = ClickSequence()
        let size = CGSize(width: 500, height: 400)
        _ = seq.click(at: .zero, time: 1, size: size, button: 0)
        let right = seq.click(at: CGPoint(x: 0.002, y: 0), time: 1.1, size: size, button: 1)
        #expect(right.compactMap(\.button) == [1, 1])
        let left = seq.click(at: CGPoint(x: 0.004, y: 0), time: 1.2, size: size, button: 0)
        #expect(left.first?.x == 0.004)
    }

    @Test func queuePreservesRemoteGesturePhasesAndKeyEdges() {
        var pending = PendingInput()
        for kind in ["begin", "change", "change", "end"] {
            pending.append([DesktopInput(t: "magnify", kind: kind, x: 0.2, y: 0.3, dx: 0.1)])
        }
        pending.append(DesktopInput.key(53, mods: 8))
        let events = pending.take()
        #expect(events.compactMap(\.kind) == ["begin", "change", "change", "end"])
        #expect(events.compactMap(\.down) == [true, false])
        #expect(events.compactMap(\.mods) == [8, 8])
    }
}

extension DesktopWireTests {
    // #1 手动重连、写入中断和首次心跳均在日常连接路径上。
    @Test func sameHostRetryPreservesPrompt() {
        var draft = PromptDraft()
        draft.text = "继续\n  review"
        draft.retry()
        #expect(draft.text == "继续\n  review")
    }

    @Test func interruptedPromptIsRecoverableWithoutAutomaticResend() {
        var draft = PromptDraft()
        draft.text = "run tests"
        #expect(draft.enqueue()?.msg == "run tests")
        #expect(draft.pending == "run tests")
        #expect(draft.enqueue() == nil)
        draft.retry()
        #expect(draft.text == "run tests")
        #expect(draft.pending == nil)
    }

    @Test func videoCannotMaskMissingFirstReply() {
        let now = ContinuousClock.now
        var health = StreamHealth(now: now)
        health.lastReceived = now + .seconds(6)
        #expect(health.action(at: now + .seconds(6)) == .reconnect)
    }

    @Test func briefRecoveryDoesNotResetRepairThrottle() {
        let now = ContinuousClock.now
        var health = StreamHealth(now: now)
        health.needsKeyframe(at: now)
        #expect(health.action(at: now) == .keyframe)
        health.recovered()
        health.needsKeyframe(at: now + .milliseconds(100))
        #expect(health.action(at: now + .milliseconds(100)) == .ping)
    }

    @Test func unresolvedScreenCannotMoveWindows() {
        #expect(!DisplayMode.unknown.canBringWindows)
    }

    @MainActor @Test func hardwarePointerUpdatesRelativeOrigin() {
        let surface = DesktopSurface()
        surface.trackpad = true
        let p = CGPoint(x: 0.1, y: 0.7)
        surface.hardwarePointer("move", at: p)
        #expect(surface.location == p)
    }
}

extension DesktopWireTests {
    // #1 视频修复不得挤掉本轮心跳，写入成功也要能手动取回提示词。
    @Test func repairTickAlsoSendsHeartbeat() {
        #expect(StreamHealth.Action.keyframe.periodicEvents.map(\.t) == ["ping", "keyframe"])
        #expect(StreamHealth.Action.reconnect.periodicEvents.isEmpty)
    }

    @Test func recoveryNeverOverwritesNextPrompt() {
        var draft = PromptDraft()
        draft.text = "first"
        _ = draft.enqueue()
        draft.text = "second"
        #expect(draft.enqueue() == nil)
        draft.retry()
        draft.restore()
        #expect(draft.text == "second")
        draft.text = ""
        draft.restore()
        #expect(draft.text == "first")
        _ = draft.enqueue()
        draft.written(2)
        draft.retry()
        #expect(draft.text.isEmpty)
        draft.restore()
        #expect(draft.text == "first")
    }
}

extension DesktopWireTests {
    @Test func reconnectRestoresOnlyTheOriginalMacDraft() {
        var shelf = DraftShelf()
        var prompt = PromptDraft()
        prompt.text = "继续测试"
        _ = prompt.enqueue()
        shelf.store(prompt, for: "Studio")
        #expect(shelf.take(for: "Laptop").text.isEmpty)
        let restored = shelf.take(for: "Studio")
        #expect(restored.text == "继续测试")
        #expect(restored.pending == nil)
    }
}

extension DesktopWireTests {
    @Test func versionMismatchDoesNotUseNetworkRetryBudget() throws {
        var policy = ReconnectPolicy()
        policy.connected(at: .now)
        #expect(policy.retry(after: LinkError.updateMac, at: .now) == nil)
        #expect(policy.retry(after: LinkError.updateViewer, at: .now) == nil)
        #expect(policy.attempts == 0)
        let options = StreamOptions(resolution: DesktopResolution(width: 640, height: 400, scale: 1))
        let packet = try #require(try options.packets(version: 3).first)
        let hello = try JSONDecoder().decode(DesktopInput.self, from: packet.dropFirst())
        #expect(hello.v == 3)
        #expect(hello.kind == "physicalDisplays")
    }
}

extension DesktopWireTests {
    @Test func textPriorityIsExplicitAndRateReportsDecode() throws {
        var options = StreamOptions(resolution: DesktopResolution(width: 1280, height: 800, scale: 1), fps: 60)
        func request(_ options: StreamOptions) throws -> DesktopInput {
            let packet = try #require(try options.packets().first)
            return try JSONDecoder().decode(DesktopInput.self, from: packet.dropFirst())
        }
        #expect(try request(options).textPriority == nil)
        options.textPriority = true
        let reading = try request(options)
        #expect(reading.textPriority == true && reading.fps == 60)
        let data = Data(#"{"t":"videoSettings","fps":30,"kbps":6000}"#.utf8)
        let report = try JSONDecoder().decode(DesktopUpdate.self, from: data)
        #expect(report.fps == 30 && report.kbps == 6000)
    }
}

extension DesktopWireTests {
    // #14 H09 识别回调只更新本地草稿。临时文字原位修订，点击发送只产生一次正文。
    @MainActor @Test func voiceDraftRevisesPartialWordsWithoutSendingOrDuplicatingThem() async {
        let (samples, sink) = AsyncStream<Data>.makeStream()
        var stopped = 0
        var prompt = PromptDraft()
        prompt.text = "已有内容"
        let voice = VoiceDraft(source: .init(permission: { true }, start: { (48_000, samples) },
                                             stop: { stopped += 1; sink.finish() }),
                               recognizer: .init { _, start, receive in
            let (_, stream) = try start()
            receive("帮", false)
            receive("帮我", false)
            receive("帮我改", true)
            receive("下", false)
            for await _ in stream {}
            receive("一下。", true)
        })
        voice.begin(locale: .current, existing: prompt.text) { prompt.text = $0 }
        voice.begin(locale: .current, existing: "") { _ in Issue.record("Duplicate start") }
        while voice.phase == .preparing { await Task.yield() }
        #expect(voice.phase == .listening && prompt.text == "已有内容\n帮我改下")
        voice.finish()
        voice.finish()
        while voice.busy { await Task.yield() }
        #expect(voice.failure == nil && stopped == 1)
        #expect(prompt.text == "已有内容\n帮我改一下。" && prompt.pending == nil && prompt.receiptID == nil)
        prompt.text += "谢谢"
        let first = prompt.enqueue()
        let duplicate = prompt.enqueue()
        #expect(first?.t == "text" && first?.msg == "已有内容\n帮我改一下。谢谢" && duplicate == nil)
    }

    @MainActor @Test func voiceDraftRejectsLateResultsAfterChangingMacs() async {
        var late: DraftRecognizer.Result?
        let (samples, sink) = AsyncStream<Data>.makeStream()
        var text = ""
        let voice = VoiceDraft(source: .init(permission: { true }, start: { (44_100, samples) }, stop: { sink.finish() }),
                               recognizer: .init { _, start, receive in
            let (_, stream) = try start()
            late = receive
            receive("第一台", false)
            for await _ in stream {}
        })
        voice.begin(locale: .current, existing: "") { text = $0 }
        while voice.phase == .preparing { await Task.yield() }
        voice.cancel()
        #expect(text == "第一台" && !voice.busy)
        text = "第二台"
        late?("迟到", true)
        #expect(text == "第二台")
    }

    @MainActor @Test func voiceDraftPermissionAndMacAudioAreIndependent() async throws {
        let voice = VoiceDraft(source: .init(permission: { false }, start: { throw MicEncoder.Failure.format }, stop: {}),
                               recognizer: .init { _, _, _ in Issue.record("Recognition started without permission") })
        voice.begin(locale: .current, existing: "Draft") { _ in Issue.record("Unexpected write") }
        while voice.busy { await Task.yield() }
        #expect(voice.failure == .permission)
        #expect(VoiceDraft.available(microphone: .off))
        for state in [DesktopMicrophone.State.starting, .waiting, .on] {
            #expect(!VoiceDraft.available(microphone: state))
        }

    }
}

extension DesktopWireTests {
    @Test func automaticRetriesKeepOriginalLayoutIDButNewConnectionsDoNot() throws {
        var recovery = ReconnectPolicy()
        let now = ContinuousClock.now
        recovery.authenticated("aa00aa00aa00")
        recovery.connected(at: now)
        #expect(recovery.retry(after: LinkError.closed, at: now + .seconds(20)) != nil)
        recovery.authenticated("bb00bb00bb00")
        let options = StreamOptions(resolution: DesktopResolution(width: 700, height: 1208, scale: 2),
                                    layoutID: recovery.layoutID)
        let data = try #require(try options.packets().first)
        let hello = try JSONDecoder().decode(DesktopInput.self, from: data.dropFirst())
        #expect(hello.layoutID == "aa00aa00aa00")
        recovery = ReconnectPolicy()
        recovery.authenticated("cc00cc00cc00")
        #expect(recovery.layoutID == "cc00cc00cc00")
    }
}

extension DesktopWireTests {
    // #14 E04 低延迟心跳不能掩盖编码、传输或画面排队，孤立尖峰不触发降档。
    @Test func sustainedVideoBacklogOverridesFastHeartbeats() throws {
        let samples = [
            #"{"t":"pong","encodeMS":100}"#,
            #"{"t":"pong","writeMS":80}"#,
            #"{"t":"pong","writeMS":40,"replaced":3}"#
        ]
        for json in samples {
            var health = StreamHealth(now: .now)
            let busy = try JSONDecoder().decode(DesktopUpdate.self, from: Data(json.utf8))
            let normal = try JSONDecoder().decode(DesktopUpdate.self, from: Data(#"{"t":"pong","encodeMS":32,"writeMS":4,"replaced":8}"#.utf8))
            var stamp = 0
            func sample(_ update: DesktopUpdate) -> String? {
                stamp += 1
                health.pong(stamp, nowMicros: stamp + 20_000)
                return health.qualityChange(constrained: false, pong: update)
            }
            #expect(sample(busy) == nil)
            #expect(sample(busy) == nil)
            #expect(sample(normal) == nil)
            #expect(sample(busy) == nil)
            #expect(sample(busy) == nil)
            #expect(sample(busy) == "low")
            for _ in 0..<9 { #expect(sample(normal) == nil) }
            #expect(sample(busy) == nil)
            for _ in 0..<9 { #expect(sample(normal) == nil) }
            #expect(sample(normal) == "full")
        }
    }

    @Test func videoAgeExcludesClockSkewAndTracksExtraTransitTime() {
        var health = StreamHealth(now: .now)
        var tick = 0
        func sample(_ extra: Int) -> String? {
            tick += 1_000_000
            let source = UInt64(90_000_000_000 + tick)
            var packet = Data([1, 0])
            withUnsafeBytes(of: source.bigEndian) { packet.append(contentsOf: $0) }
            withUnsafeBytes(of: (source + 30_000).bigEndian) { packet.append(contentsOf: $0) }
            packet.append(0)
            health.video(packet, received: tick + 50_000 + extra)
            health.pong(tick, nowMicros: tick + 15_000)
            return health.qualityChange(constrained: false)
        }
        #expect(sample(0) == nil)
        #expect(health.load.ageMS == 30)
        #expect(sample(120_000) == nil)
        #expect(health.load.ageMS == 150)
        #expect(sample(120_000) == nil)
        #expect(sample(120_000) == "low")
        health.resume(at: .now)
        #expect(sample(120_000) == nil)
        #expect(health.load.ageMS == 30)
        health.pong(tick + 1, nowMicros: tick + 15_001)
        #expect(health.qualityChange(constrained: false) == nil)
        #expect(health.load.ageMS == nil)
    }

    // #14 E04 受限路径上的快速心跳不得提前填满解除限流后的恢复窗口。
    @Test func recoveryRequiresTenHealthyUnconstrainedIntervals() {
        var health = StreamHealth(now: .now)
        var stamp = 0
        func sample(_ constrained: Bool) -> String? {
            stamp += 1
            health.pong(stamp, nowMicros: stamp + 30_000)
            return health.qualityChange(constrained: constrained)
        }
        #expect(sample(true) == "low")
        for _ in 0..<12 { #expect(sample(true) == nil) }
        for _ in 0..<9 { #expect(sample(false) == nil) }
        #expect(sample(false) == "full")
    }

    // 高运动整改：1 Mbps 下首次降档后帧龄仍持续数秒，旧逻辑不再发出任何降档请求，回显 p95 达 8 至 13 秒。
    // 降档后持续拥塞必须继续逐级降档；积压正在消退时不加码；恢复时每十个健康区间回升一级。
    @Test func sustainedCongestionStepsDownAgainUntilBacklogDrains() {
        var health = StreamHealth(now: .now)
        var tick = 0
        func sample(age extra: Int, rtt: Int = 20) -> String? {
            tick += 1_000_000
            let source = UInt64(90_000_000_000 + tick)
            var packet = Data([1, 0])
            withUnsafeBytes(of: source.bigEndian) { packet.append(contentsOf: $0) }
            withUnsafeBytes(of: (source + 5_000).bigEndian) { packet.append(contentsOf: $0) }
            packet.append(0)
            health.video(packet, received: tick + 20_000 + extra * 1000)
            health.pong(tick, nowMicros: tick + rtt * 1000)
            return health.qualityChange(constrained: false)
        }
        #expect(sample(age: 0) == nil)
        #expect(sample(age: 400) == nil)
        #expect(sample(age: 800) == nil)
        #expect(sample(age: 1200) == "low")
        #expect(health.depth == 1)
        // 仍在增长：再三个慢区间后降第二级。
        #expect(sample(age: 1600) == nil)
        #expect(sample(age: 2000) == nil)
        #expect(sample(age: 2400) == "low")
        #expect(health.depth == 2)
        // 积压消退：帧龄每区间下降两成以上，不再降档。
        for age in [1800, 1300, 900, 600, 400, 250] { #expect(sample(age: age) == nil) }
        #expect(health.depth == 2)
        // 健康十个区间回升一级，再十个回到全速。
        for _ in 0..<9 { #expect(sample(age: 0) == nil) }
        #expect(sample(age: 0) == "full")
        #expect(health.depth == 1)
        for _ in 0..<9 { #expect(sample(age: 0) == nil) }
        #expect(sample(age: 0) == "full")
        #expect(health.depth == 0)
        for _ in 0..<12 { #expect(sample(age: 0) == nil) }
    }

    @Test func congestionStepsStopAtTheFloor() {
        var health = StreamHealth(now: .now)
        var stamp = 0
        var lows = 0
        for _ in 0..<60 {
            stamp += 1
            health.pong(stamp, nowMicros: stamp + 400_000)
            if health.qualityChange(constrained: false) == "low" { lows += 1 }
        }
        #expect(lows == StreamHealth.maxDepth && health.depth == StreamHealth.maxDepth)
    }

    // 高运动整改：心跳回复与视频共用下行，1 Mbps 时首个回复 4.1 秒才到、往返 2.6 秒，首次降档推迟到 8.6 秒，
    // 积压已达数秒。本地心跳时钟按最早未回复心跳的等待时长计压力区间，不等回复。
    @Test func congestionIsCountedWhilePongsAreStuckBehindVideo() {
        var health = StreamHealth(now: .now)
        var now = 10_000_000
        func tick() -> String? {
            now += 1_000_000
            let change = health.overdueChange(constrained: false, nowMicros: now)
            health.pinged(at: now)
            return change
        }
        #expect(tick() == nil)
        #expect(tick() == nil)
        #expect(tick() == nil)
        #expect(tick() == "low")
        // 迟到的回复参与本区间评估后，本地时钟不重复计数，即使仍有更晚的心跳未回复。
        health.pong(11_000_000, nowMicros: now + 100_000)
        _ = health.qualityChange(constrained: false)
        #expect(tick() == nil)
        // 回复全部到齐后不再按等待时长计数。
        health.pong(now, nowMicros: now + 20_000)
        _ = health.qualityChange(constrained: false)
        _ = health.overdueChange(constrained: false, nowMicros: now + 900_000)
        #expect(health.overdueChange(constrained: false, nowMicros: now + 1_900_000) == nil)
    }

    // 新版主机一次大幅降档会插入多级回升路径，并在 videoSettings 回传级数。手机以主机级数为深度，
    // 按级回升到零才算恢复，不受本地五级上限约束。
    @Test func hostReportedDepthGovernsRecovery() {
        var health = StreamHealth(now: .now)
        var stamp = 0
        func sample(rtt: Int) -> String? {
            stamp += 1_000_000
            health.pong(stamp, nowMicros: stamp + rtt * 1000)
            return health.qualityChange(constrained: false)
        }
        #expect([sample(rtt: 400), sample(rtt: 400), sample(rtt: 400)] == [nil, nil, "low"])
        health.adoptHostDepth(6)
        #expect(health.depth == 6)
        #expect([sample(rtt: 400), sample(rtt: 400), sample(rtt: 400)] == [nil, nil, "low"])
        #expect(health.depth == 7)
        health.adoptHostDepth(6)
        var fulls = 0
        for _ in 0..<80 where sample(rtt: 20) == "full" { fulls += 1 }
        #expect(fulls == 6 && health.depth == 0)
    }

    // 回升后二十个区间内再次拥塞，说明链路容不下上一档；下次回升等待加倍（2 Mbps 实测回升后 5 秒再拥塞）。
    @Test func congestionSoonAfterRecoveryDoublesTheNextWait() {
        var health = StreamHealth(now: .now)
        var stamp = 0
        func sample(rtt: Int) -> String? {
            stamp += 1_000_000
            health.pong(stamp, nowMicros: stamp + rtt * 1000)
            return health.qualityChange(constrained: false)
        }
        #expect([sample(rtt: 400), sample(rtt: 400), sample(rtt: 400)] == [nil, nil, "low"])
        for _ in 0..<9 { #expect(sample(rtt: 20) == nil) }
        #expect(sample(rtt: 20) == "full")
        #expect(health.recoveryIntervals == 10)
        #expect([sample(rtt: 400), sample(rtt: 400), sample(rtt: 400)] == [nil, nil, "low"])
        #expect(health.recoveryIntervals == 20)
        for _ in 0..<19 { #expect(sample(rtt: 20) == nil) }
        #expect(sample(rtt: 20) == "full")
    }
}
