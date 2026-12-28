import Foundation
import Synchronization
import CoreGraphics
import CryptoKit
import Testing
import Network
import VideoToolbox
import ScreenCaptureKit

@Suite struct ProtocolTests {
    // #14 B09。与 iOS MacRecordsTests 共用已知配对样本，保留既有的八位编号格式。
    @Test func pairedViewerLabelsUseThePhonePublicKey() throws {
        var host = HostCredentials(secret: Data(repeating: 11, count: 32))
        for (seed, expected) in [(0, "EEDD883D"), (32, "A0289810")] {
            let key = try NoiseXX.Key(rawRepresentation: Data((seed..<(seed + 32)).map(UInt8.init)))
            let viewer = key.publicKey.rawRepresentation
            host.trust(viewer, at: .distantPast)
            #expect(host.label(for: viewer) == expected)
            try host.connected(viewer, model: "iPhone", at: .distantPast)
            #expect(host.label(for: viewer) == "iPhone · " + expected)
        }
    }

    // #14 E01 新进程第一次准备编码器时，硬件和回退路径都不能占用处理停止共享的主线程。
    @MainActor @Test func encoderPreparationLeavesMainThread() async {
        let mode = VideoMode(source: CGSize(width: 1280, height: 800), request: DesktopInput(t: "hello"))
        let callbacks = HostScreens.Callbacks(clock: { .now }, firstBuffer: { _ in },
            output: { _, _, done in done() }, fail: { _ in Issue.record("意外采集失败") })
        let attempts = Mutex([Bool]())
        do {
            _ = try await callbacks.makeEncoder(mode: mode) { _, _ in
                attempts.withLock { $0.append(Thread.isMainThread) }
                return nil
            }
            Issue.record("所有编码器均不可用时应报告失败")
        } catch LinkError.missingVideo {
            #expect(attempts.withLock { $0 } == [false, false])
        } catch { Issue.record(error) }
    }

    // #14 A06 首帧提交占用主线程时，采集和编码的诊断时间仍应对应各自回调到达的时刻。
    @MainActor @Test func captureMilestonesPrecedeMainActorDelivery() async {
        let origin = ContinuousClock.now
        let stamp = Mutex(origin)
        let (events, sink) = AsyncStream<(String, ContinuousClock.Instant)>.makeStream()
        let callbacks = HostScreens.Callbacks(clock: { stamp.withLock { $0 } },
            firstBuffer: { sink.yield(("buffer", $0)) },
            output: { at, _, done in sink.yield(("encoded", at)); done() },
            fail: { _ in Issue.record("意外采集失败") })
        callbacks.firstBuffer()
        stamp.withLock { $0 += .milliseconds(26) }
        callbacks.output([]) {}
        stamp.withLock { $0 += .milliseconds(70) }
        var observed = [String: ContinuousClock.Instant]()
        for await (key, instant) in events.prefix(2) { observed[key] = instant }
        #expect(observed["buffer"] == origin)
        #expect(observed["encoded"] == origin + .milliseconds(26))
    }

    // #17 手机切后台后系统回收了连接，Mac 已收到暂停消息时不可再让原机等待三秒。
    @MainActor @Test func onlyPausedOwnerMayImmediatelyReplaceItsConnection() {
        let owner = Data([1])
        #expect(HostService.canReplace(owner: owner, candidate: owner, silence: .milliseconds(600), paused: true))
        #expect(!HostService.canReplace(owner: owner, candidate: Data([2]), silence: .seconds(1), paused: true))
        #expect(!HostService.canReplace(owner: owner, candidate: owner, silence: .seconds(1), paused: false))
        #expect(HostService.canReplace(owner: owner, candidate: owner, silence: .seconds(4), paused: false))
    }

    // #17 只恢复本轮暂停，后台滞留的连接不能永久占住主机。
    @Test func viewerPauseIsBoundedAndMatchesTheOriginalRequest() throws {
        let now = ContinuousClock.now
        var pause = ViewerPause()
        let event = ViewerPause.event(id: 23, active: false)
        let wire = try JSONDecoder().decode(DesktopInput.self, from: event.packet().dropFirst())
        #expect(wire.t == "viewerActive" && wire.down == false && wire.t0 == 23)
        let first = pause.begin(id: 23, at: now)
        let wrong = pause.resume(id: 22, at: now + .seconds(1))
        #expect(first && !wrong && pause.paused)
        let correct = pause.resume(id: 23, at: now + .seconds(2))
        #expect(correct && !pause.paused && !pause.expired(at: now + .seconds(20)))
        _ = pause.begin(id: 24, at: now)
        let duplicate = pause.begin(id: 25, at: now + .seconds(7))
        let late = pause.resume(id: 24, at: now + .seconds(8))
        #expect(!duplicate && !late && pause.expired(at: now + .seconds(8)))
    }

    // #14 远端改名后，第三条握手记录仍须证明手机持有原私钥。
    @Test func viewerSelectsItsExistingIdentityFromTheRemoteKey() throws {
        var host = NoiseXX(), phone = NoiseXX()
        let key = NoiseXX.Key(), saved = NoiseXX.Key()
        let answer = try host.answer(phone.first(), identity: key)
        let (third, _, _) = try phone.finish(answer) { peer in
            guard peer == key.publicKey.rawRepresentation else { throw LinkError.identityChanged }
            return (saved, true)
        }
        let (_, _, known) = try host.accept(third)
        #expect(known)
        #expect(host.peer == saved.publicKey.rawRepresentation)
        #expect(host.hash == phone.hash)
    }

    @Test func responderPinsIdentityAndRejectsChanges() throws {
        var host = NoiseXX(), phone = NoiseXX()
        let key = NoiseXX.Key()
        let second = try host.answer(phone.first(), identity: key)
        #expect(throws: LinkError.identityChanged) {
            _ = try phone.finish(second, identity: .init(), knownHost: NoiseXX.Key().publicKey.rawRepresentation)
        }
        var other = NoiseXX()
        #expect(throws: LinkError.malformed) { _ = try other.answer(Data([0x54, 1]), identity: key) }
    }

    @Test func codeAndTranscriptMustBothMatch() throws {
        let hash = Data(repeating: 0, count: 32)
        let host = try Pairing(code: "000042", hash: hash, attempt: 1)
        for pin in ["000042", "000043"] {
            let phone = try Pairing(code: pin, hash: hash, attempt: 1)
            let (challenge, key) = try host.challenge(viewer: phone.share)
            if pin == "000042" {
                let proof = try phone.verify(host: host.share, tag: challenge)
                #expect(Pairing.confirm(proof, key: key))
                #expect(!Pairing.confirm(challenge, key: key))
            } else {
                #expect(throws: LinkError.wrongCode) { try phone.verify(host: host.share, tag: challenge) }
            }
        }
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func loopbackPairReconnectAndRevoke() async throws {
        var credentials = HostCredentials(secret: NoiseXX.Key().rawRepresentation)
        let store = CredentialStore(load: { credentials }, save: { credentials = $0 })
        let phoneKey = NoiseXX.Key()
        let listener = try NWListener(using: .tcp, on: .any)
        let (incoming, sink) = AsyncStream<NWConnection>.makeStream()
        listener.newConnectionHandler = { sink.yield($0) }
        defer { listener.cancel(); sink.finish() }
        listener.start(queue: .global())
        let deadline = ContinuousClock.now + .seconds(5)
        while (listener.port?.rawValue ?? 0) == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let port = try #require(listener.port)
        try #require(port.rawValue != 0)
        let timeout = Task { try await Task.sleep(for: .seconds(15)); sink.finish() }
        defer { timeout.cancel() }
        var iterator = incoming.makeAsyncIterator()
        // #14 B01、B05、B06、B08 复用真实加密通道，区分未提交、证明被拒和凭据写入失败。
        let received: [HostLink.PairingStep] = [.requested, .shareReceived, .challengeSent, .proofReceived]
        var previousProof: Data?
        enum Visit: CaseIterable {
            case first, trusted, revoked, writeFailure, replay, cancelled, hostCancelled, expired, reapply
            case earlyHello, earlyKey
        }
        for visit in Visit.allCases {
            if visit != .trusted { credentials.viewers.removeAll() }
            let current = visit == .writeFailure ? CredentialStore(load: store.load, save: { _ in throw CocoaError(.fileWriteNoPermission) }) : store
            let address = try #require(DirectAddress("127.0.0.1:\(port.rawValue)"))
            let phone = DesktopSocket(address.endpoint)
            defer { phone.close() }
            guard let accepted = await iterator.next() else { throw LinkError.closed }
            let host = HostLink(socket: DesktopSocket(incoming: accepted))
            defer { host.close() }
            var steps: [HostLink.PairingStep] = []
            var prompt: [Bool] = []
            let auth = Task { @MainActor in
                defer { if !host.authorized { host.close() } }
                try await host.authenticate(store: current, code: { "000042" }, now: { Date(timeIntervalSince1970: 12) },
                                            progress: { steps.append($0) }, show: { prompt.append($0 != nil) })
            }
            var noise = NoiseXX()
            try await phone.send(noise.first())
            let pinned = try NoiseXX.Key(rawRepresentation: credentials.secret).publicKey.rawRepresentation
            var (third, tx, rx) = try noise.finish(await phone.receive(), identity: phoneKey, knownHost: visit == .first ? nil : pinned)
            try await phone.send(third)
            func packet(_ value: AuthPacket) throws -> Data { try Data([0x31]) + JSONEncoder().encode(value) }
            func read(_ data: Data) throws -> AuthPacket { try JSONDecoder().decode(AuthPacket.self, from: data.dropFirst()) }
            let start = try read(rx.open(await phone.receive()))
            if visit == .trusted {
                #expect(start.t == "ok")
            } else {
                #expect(start.t == "pair")
                // #14 B02 撤销后的设备仍认识主机，但不能在配对完成前收发桌面消息。
                if visit == .earlyHello || visit == .earlyKey {
                    host.publish([Data([1, 0, 0])])
                    host.control(.navigation(kind: nil, payload: "test", requestID: nil))
                    let early = visit == .earlyHello ? DesktopInput(t: "hello", w: 1280) : DesktopInput.key(43)[0]
                    try await phone.send(tx.seal(early.packet()))
                    guard case .failure(LinkError.rejected) = await auth.result else {
                        Issue.record("配对期间未拒绝桌面命令")
                        return
                    }
                    #expect(steps == [.requested] && prompt == [true, false])
                    #expect(!host.authorized && credentials.viewers.isEmpty)
                    #expect(host.submittedBytes == 0 && host.receivedBytes == 0)
                    await #expect(throws: LinkError.rejected) { try await host.receive() }
                    continue
                }
                if visit == .cancelled || visit == .hostCancelled || visit == .expired {
                    if visit == .cancelled { phone.close() }
                    else {
                        if visit == .hostCancelled { host.close(reason: .hostEnded) }
                        else { host.close(reason: .pairingTimeout) }
                        let reason = try read(rx.open(await phone.receive()))
                        #expect(reason.t == (visit == .hostCancelled ? "pairingCancelled" : "pairingExpired"))
                    }
                    if case .success = await auth.result { Issue.record("取消或过期后仍获授权") }
                    #expect(steps == [.requested] && prompt == [true, false])
                    #expect(!host.authorized && credentials.viewers.isEmpty)
                    if visit == .expired { #expect(host.lifetime.end?.contains("reason=pairingTimeout") == true) }
                    continue
                }
                let exchange = ViewerPairing(hash: noise.hash, attempt: try #require(start.n))
                let share = try await exchange.share(code: "000042")
                try await phone.send(tx.seal(packet(share)))
                let challenge = try read(rx.open(await phone.receive()))
                let reply = try await exchange.proof { challenge }
                if visit == .replay {
                    // 即使两轮碰巧生成相同的码，上一轮证明也不能重放。
                    let replay = try #require(previousProof)
                    try await phone.send(tx.seal(packet(AuthPacket(t: "pair3", tag: replay))))
                    guard case .failure(LinkError.wrongCode) = await auth.result else {
                        Issue.record("旧证明未被明确拒绝")
                        return
                    }
                    #expect(steps == received + [.proofRejected])
                    #expect(prompt == [true, false] && !host.authorized && credentials.viewers.isEmpty)
                    continue
                }
                previousProof = reply.tag
                try await phone.send(tx.seal(packet(reply)))
                if visit == .writeFailure {
                    let report = try await phone.receive()
                    #expect(try read(rx.open(report)).t == "storageFailed")
                    if case .success = await auth.result { Issue.record("Storage failure authorized a viewer") }
                    #expect(!host.authorized && credentials.viewers.isEmpty)
                    #expect(host.lifetime.end?.contains("reason=credentialWriteFailed") == true)
                    #expect(steps == received + [.proofVerified] && prompt == [true, false])
                    continue
                }
                let ok = try read(rx.open(await phone.receive()))
                #expect(ok.t == "ok")
            }
            try await auth.value
            #expect(steps == (visit == .trusted ? [] : received + [.proofVerified, .saved]))
            #expect(prompt == (visit == .trusted ? [] : [true, false]))
            #expect(credentials.viewers == [phoneKey.publicKey.rawRepresentation])
            try await phone.send(tx.seal(DesktopInput(t: "ping", t0: 42).packet()))
            let ping = try await host.receive()
            #expect(ping.t0 == 42)
            #expect(host.uplink.summary(at: .now).contains("lastUplink=heartbeat"))
            let opus = MicPacket(opus: Data([1, 2, 3]), micros: 1234)
            try await phone.send(tx.seal(opus.bytes))
            guard case .microphone(let received) = try await host.nextRecord() else { throw LinkError.malformed }
            #expect(received.micros == 1234 && received.opus == opus.opus)
            #expect(host.uplink.summary(at: .now).contains("lastUplink=microphone"))
            host.control(.pong(.init(sentAt: 42)))
            let pong = try JSONDecoder().decode(DesktopInput.self, from: rx.open(await phone.receive()).dropFirst())
            #expect(pong.t == "pong" && pong.t0 == 42)
            #expect(host.submittedBytes > 20 && host.receivedBytes > 40)
            #expect(host.sessionID.count == 12)
            // #14 C19 下行断流时，上行最后一条已认证消息应释放旧连接并保留布局恢复资格。
            if visit == .reapply {
                host.lifetime.stage = .desktop
                try await phone.send(tx.seal(DesktopInput(t: "bye", kind: "reconnecting").packet()))
                let bye = try await host.receive()
                #expect(bye.t == "bye")
                host.close()
                #expect(host.lifetime.end == "end stage=desktop reason=viewerReconnecting")
                #expect(host.lifetime.canResumeLayout)
                continue
            }
            // #14 G09–G11 周期扫描不能占用输入所在的主线程。授权暂停前的刷新不得越过恢复快照。
            if visit == .trusted {
                let memory = NavigationMemory()
                let tools = Workspace(link: host, library: nil, scan: {
                    #expect(!Thread.isMainThread)
                    return Controls(window: nil, items: [NavigationItem(id: "home", label: "Home", selected: true)],
                                    iconFrames: ["home": CGRect(x: 8, y: 48, width: 36, height: 36)], app: "app")
                }, glyphs: { frames in
                    #expect(frames["home"]?.width == 36)
                    return ["home": Data(repeating: 127, count: 48 * 48)]
                }, memory: memory, onScreen: { _ in [:] }, allowed: { true }, record: { _ in },
                moves: WindowMoves(geometry: { _ in nil }), refreshLayout: { Issue.record("导航扫描不应触发窗口适配") }, follow: { _ in })
                let main = DesktopDisplay(id: 1, name: "Test", bounds: CGRect(x: 0, y: 0, width: 800, height: 600), scale: 1, main: true)
                tools.windowAccess = SharedWindowAccess(inventory: DisplayCatalog(items: [main], selected: 1, generation: 1),
                                                         permitted: [1])
                tools.refreshNavigation()
                tools.suspendNavigation()
                tools.refreshNavigation(force: true)
                tools.refreshNavigation()
                let message = try JSONDecoder().decode(DesktopInput.self, from: rx.open(await phone.receive()).dropFirst())
                #expect(message.t == "navigation" && message.kind == "list")
                let data = try #require(message.msg?.data(using: .utf8))
                let snapshot = try JSONDecoder().decode(NavigationSnapshot.self, from: data)
                #expect(snapshot.items.map(\.id) == ["home"] && snapshot.items.first?.selected == true)
                #expect(snapshot.items.first?.glyphSide == 48)
                // #47 手机看到按钮后立即折叠侧边栏，不等下一次轮询也能保留。
                await Task.yield()
                let collapsed = Controls(window: nil, reason: .noMatches, sidebar: SidebarToggle(label: "Show sidebar", frame: .zero), app: "app")
                let kept = memory.recall(collapsed)
                #expect(kept.recalled && kept.items.map(\.id) == ["home"])
                host.control(.pong(.init(sentAt: 43)))
                let next = try JSONDecoder().decode(DesktopInput.self, from: rx.open(await phone.receive()).dropFirst())
                #expect(next.t == "pong" && next.t0 == 43)
                let old = NavigationPress(token: UUID(), id: "home")
                let payload = String(decoding: try JSONEncoder().encode(old), as: UTF8.self)
                let press = DesktopInput(t: "navigation", kind: "press", msg: payload, t0: 44)
                await tools.perform(ViewerMessage(press), record: press)
                let receipt = try JSONDecoder().decode(DesktopInput.self, from: rx.open(await phone.receive()).dropFirst())
                #expect(receipt.t == "navigation" && receipt.kind == "stale" && receipt.t0 == 44)
                let refreshed = try JSONDecoder().decode(DesktopInput.self, from: rx.open(await phone.receive()).dropFirst())
                let newData = try #require(refreshed.msg?.data(using: .utf8))
                let newSnapshot = try JSONDecoder().decode(NavigationSnapshot.self, from: newData)
                #expect(newSnapshot.token != snapshot.token && newSnapshot.items == snapshot.items)
                tools.stop()
            }
            // #14 K01 收到已认证的退后台消息后，后续关闭不能覆盖退出原因。
            if visit == .trusted {
                host.lifetime.stage = .desktop
                try await phone.send(tx.seal(DesktopInput(t: "bye", kind: "background").packet()))
                let bye = try await host.receive()
                #expect(bye.t == "bye")
                host.close()
                #expect(host.lifetime.end == "end stage=desktop reason=viewerBackground")
                continue
            }
            // #14 C18 手机须在 TCP 关闭前识别 Mac 主动结束，避免误回连。
            host.close(reason: .hostEnded)
            let terminal = try JSONDecoder().decode(DesktopInput.self, from: rx.open(await phone.receive()).dropFirst())
            #expect(terminal.t == "endedAtMac")
            #expect(!host.authorized)
            // #14 C18/H02 写侧发出 FIN 后仍保留读侧，等待手机读完后关闭，避免退出时重置连接。
            await #expect(throws: LinkError.closed) { try await phone.receive() }
            #expect(host.socket.connection.state == .ready)
            phone.close()
        }
    }

    // #14 E10 自动档按显示器长边限制像素，固定档仍按宽度，极限尺寸与编码头一致。
    @Test func orientationAwareVideoEnvelope() async throws {
        let automatic = DesktopInput(t: "hello", w: 1080, h: 1920, scale: 2)
        let fixed = DesktopInput(t: "hello", w: 1280, h: 800, scale: 1)
        for (source, request, expected) in [
            (CGSize(width: 1920, height: 1080), automatic, CGSize(width: 3840, height: 2160)),
            (CGSize(width: 1080, height: 1920), automatic, CGSize(width: 2160, height: 3840)),
            (CGSize(width: 5120, height: 1440), automatic, CGSize(width: 3840, height: 1080)),
            (CGSize(width: 1080, height: 1920), fixed, CGSize(width: 1280, height: 2274)),
            (CGSize(width: 1280, height: 800), DesktopInput(t: "hello", w: 640, scale: 1), CGSize(width: 640, height: 400))
        ] {
            let mode = VideoMode(source: source, request: request)
            #expect(CGSize(width: mode.width, height: mode.height) == expected)
            try await verifyEncodedSize(mode, expected: expected)
        }
        let target = DesktopInput(t: "hello", w: 700, h: 1400, scale: 2)
        let vertical = VideoMode(source: CGSize(width: 1080, height: 1920), request: target)
        #expect(vertical.width == 1574 && vertical.height == 2800)
        let square = VideoMode(source: CGSize(width: 2048, height: 2048), request: automatic)
        #expect(square.width == 2160 && square.height == 2160)
    }

    private func verifyEncodedSize(_ mode: VideoMode, expected: CGSize) async throws {
        let (stream, sink) = AsyncStream<[Data]>.makeStream()
        let encoder = try HEVCEncoder(mode: mode, output: { frames, done in
            sink.yield(frames)
            done()
        }, fail: { sink.finish() })
        let timeout = Task { try await Task.sleep(for: .seconds(5)); sink.finish() }
        defer { timeout.cancel(); sink.finish() }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, mode.width, mode.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        try #require(status == kCVReturnSuccess)
        let image = try #require(buffer)
        encoder.encode(image, time: .zero)
        var iterator = stream.makeAsyncIterator()
        let batch = await iterator.next()
        let packets = try #require(batch)
        var decoder = DesktopVideo()
        let frames = try packets.compactMap { try decoder.consume($0) }
        #expect(frames.count == 1)
        #expect(frames.first?.size == expected)
        #expect(encoder.settings.width == Double(mode.width))
        #expect(encoder.settings.height == Double(mode.height))
        withExtendedLifetime(encoder) {}
    }
}

extension ProtocolTests {
    @MainActor @Test func perDeviceRevocationPersistsAndPreservesOtherKeys() throws {
        struct Prior: Codable { let secret: Data; let viewers: Set<Data> }
        let secret = NoiseXX.Key().rawRepresentation
        let a = NoiseXX.Key().publicKey.rawRepresentation
        let b = NoiseXX.Key().publicKey.rawRepresentation
        let bytes = try JSONEncoder().encode(Prior(secret: secret, viewers: [a]))
        var value = try JSONDecoder().decode(HostCredentials.self, from: bytes)
        let date = Date(timeIntervalSince1970: 30)
        value.trust(b, at: date)
        try value.connected(b, model: "iPhone", at: date)
        try value.connected(a, model: "iPad", at: date)
        #expect(value.details?[a]?.pairedAt == nil)
        #expect(value.details?[b]?.pairedAt == date)
        let host = HostService(store: CredentialStore(load: { value }, save: { value = $0 }),
                               activity: HostActivity { Issue.record("未进入桌面时不应申请保活"); return {} }, input: RemoteInput(post: { _ in }, now: { 0 }), name: "test", now: { date },
                               captureAllowed: { true }, trusted: { false }, pin: { "000042" }, device: { nil }, selection: { nil }, focused: { nil }, geometry: { _ in nil },
                               resources: { ProcessResources(resident: nil, footprint: nil, thermal: .nominal) })
        try host.revoke(a)
        let saved = try JSONDecoder().decode(HostCredentials.self, from: JSONEncoder().encode(value))
        #expect(saved.secret == secret)
        #expect(saved.viewers == [b])
        #expect(saved.details?[a] == nil)
        #expect(saved.label(for: b).hasPrefix("iPhone"))
        #expect(throws: LinkError.rejected) { try value.connected(a, model: "iPad", at: date) }
        try host.revokeAll()
        #expect(value.viewers.isEmpty && value.details == nil)
        #expect(value.secret == secret)
    }

    @MainActor @Test func textDeliveryRejectsOversizeBeforePosting() {
        var events = [CGEventType]()
        let input = RemoteInput(post: { events.append($0.type) }, now: { 0 })
        #expect(!input.insert(String(repeating: "中", count: 22_000)))
        #expect(events.isEmpty)
        #expect(input.insert(String(repeating: "中", count: 19) + "𠮷"))
        #expect(events == [.keyDown, .keyUp, .keyDown, .keyUp])
    }
}

extension ProtocolTests {
    @Test func sleepAndSwitchDoNotStartAnInactiveHost() {
        var state = SharingSuspension()
        state.suspend(sleep: true, sharing: false)
        #expect((state.resume(sleep: true)) == false)
        state.suspend(sleep: false, sharing: true)
        state.suspend(sleep: true, sharing: false)
        #expect((state.resume(sleep: true)) == false)
        #expect((state.resume(sleep: false)) == true)
        #expect((state.resume(sleep: false)) == false)
    }
}

extension ProtocolTests {
    // #14 B03 同一对长期身份重新握手后，旧会话的首条消息仍须被拒绝。
    @Test func desktopCipherRejectsTamperReorderingReplayAndReflection() throws {
        let mac = NoiseXX.Key(), phone = NoiseXX.Key()
        func session() throws -> (outgoing: WireCipher, incoming: WireCipher, reverse: WireCipher) {
            var host = NoiseXX(), viewer = NoiseXX()
            let answer = try host.answer(viewer.first(), identity: mac)
            let (third, outgoing, reverse) = try viewer.finish(answer, identity: phone, knownHost: mac.publicKey.rawRepresentation)
            let (_, incoming, _) = try host.accept(third)
            return (outgoing, incoming, reverse)
        }
        var first = try session()
        let events = DesktopInput.key(43)
        let down = try events[0].packet(), up = try events[1].packet()
        let sealed = try first.outgoing.seal(down)
        let second = try first.outgoing.seal(up)
        func rejects(_ record: Data, with initial: WireCipher) {
            var receiver = initial
            #expect(throws: CryptoKitError.authenticationFailure) { try receiver.open(record) }
        }
        var changed = sealed
        changed[changed.startIndex] ^= 1
        rejects(changed, with: first.incoming)
        var invalidTag = sealed
        invalidTag[invalidTag.endIndex - 1] ^= 1
        rejects(invalidTag, with: first.incoming)
        rejects(second, with: first.incoming)
        rejects(sealed, with: first.reverse)
        rejects(down, with: first.incoming)
        #expect(try first.incoming.open(sealed) == down)
        rejects(sealed, with: first.incoming)
        #expect(try first.incoming.open(second) == up)
        var revisit = try session()
        rejects(sealed, with: revisit.incoming)
        let current = try revisit.outgoing.seal(down)
        #expect(try revisit.incoming.open(current) == down)
    }

    @Test func encryptedVersionRangesSelectHighestCommonVersionBeforePairing() throws {
        var host = NoiseXX(versions: .init(minimum: 2, maximum: 4))
        var viewer = NoiseXX(versions: .init(minimum: 1, maximum: 3))
        let key = NoiseXX.Key()
        let answer = try host.answer(viewer.first(), identity: key)
        let (third, _, _) = try viewer.finish(answer, identity: .init(), knownHost: key.publicKey.rawRepresentation)
        let (_, _, known) = try host.accept(third)
        #expect(known && host.negotiated == 3 && viewer.negotiated == 3)
        #expect(host.hash == viewer.hash)
        #expect(host.diagnosticID == viewer.diagnosticID && host.diagnosticID.count == 12)
    }

    @Test func versionMismatchIdentifiesWhichSideNeedsUpdate() throws {
        for newerMac in [true, false] {
            let newer = DesktopVersions(minimum: 2, maximum: 3)
            var mac = NoiseXX(versions: newerMac ? newer : .original)
            var phone = NoiseXX(versions: newerMac ? .original : newer)
            let key = NoiseXX.Key()
            let response = try mac.answer(phone.first(), identity: key)
            #expect(throws: newerMac ? LinkError.updateViewer : .updateMac) {
                _ = try phone.finish(response, identity: .init(), knownHost: key.publicKey.rawRepresentation)
            }
        }
        #expect(throws: LinkError.malformed) {
            try DesktopVersions.negotiate(mac: .init(minimum: 2, maximum: 1), viewer: .original)
        }
    }
}

extension ProtocolTests {
    // #14 C11 每段静默只释放一次，恢复时间取第一条有效记录，暂停不算超时。
    @Test func uplinkSilenceIsBoundedAndRecoveryUsesFirstPacket() {
        let start = ContinuousClock.now
        var uplink = UplinkActivity()
        #expect(uplink.summary(at: start) == "lastUplink=none ageMs=-")
        uplink.received(.authenticated, at: start)
        let threshold = uplink.poll(at: start + .seconds(3), paused: false)
        let release = uplink.poll(at: start + .milliseconds(3001), paused: false)
        let repeated = uplink.poll(at: start + .seconds(4), paused: false)
        #expect(threshold == .none && release == .release && repeated == .none)
        uplink.received(.heartbeat, at: start + .seconds(5))
        uplink.received(.control, at: start + .milliseconds(5100))
        let resumed = uplink.poll(at: start + .seconds(6), paused: false)
        #expect(resumed == .recovered(.seconds(5)))
        #expect(uplink.summary(at: start + .seconds(6)) == "lastUplink=control ageMs=900")
        let next = uplink.poll(at: start + .seconds(7), paused: false)
        let again = uplink.poll(at: start + .seconds(9), paused: false)
        #expect(next == .none && again == .release)
        uplink.received(.control, at: start + .seconds(10))
        let suspended = uplink.poll(at: start + .seconds(14), paused: true)
        #expect(suspended == .none)
        uplink.received(.heartbeat, at: start + .seconds(15))
        let edge = uplink.poll(at: start + .seconds(27), paused: false)
        let expired = uplink.poll(at: start + .milliseconds(27001), paused: false)
        #expect(edge == .release && expired == .timeout)
    }

    // #14 A06、B10 关闭前必须送达对应的加密原因，撤销其他设备不得中断当前连接。
    enum Revocation: CaseIterable { case capture, device, all, failedSave, stop, disconnect, stopPreparing }
    @MainActor @Test(.timeLimit(.minutes(1)), arguments: Revocation.allCases)
    func revocationEndsAuthenticatedSession(_ action: Revocation) async throws {
        let mac = NoiseXX.Key(), owner = NoiseXX.Key()
        let other = NoiseXX.Key().publicKey.rawRepresentation
        let current = owner.publicKey.rawRepresentation
        var credentials = HostCredentials(secret: mac.rawRepresentation, viewers: [current, other])
        var posted: [CGEventType] = []
        let input = RemoteInput(post: { posted.append($0.type) }, now: { 0 })
        var granted = true
        var interrupt: () -> Void = {}
        weak var pending: HEVCEncoder?
        let (finished, completion) = AsyncStream<Void>.makeStream()
        let service = HostService(store: CredentialStore(load: { credentials }, save: {
            if action == .failedSave { throw LinkError.hostPairingStorage }
            credentials = $0
        }),
            activity: HostActivity { Issue.record("未进入桌面时不应申请保活"); return {} },
            input: input, name: "test", now: Date.init,
            captureAllowed: { granted }, trusted: { false }, pin: { "000000" }, device: { nil },
            selection: { nil }, focused: { nil }, geometry: { _ in nil },
            resources: { ProcessResources(resident: 42, footprint: 18, thermal: .nominal) },
            screens: {
                let display = DesktopDisplay(id: 1, name: "Test", bounds: CGRect(x: 0, y: 0, width: 640, height: 400),
                                             scale: 1, main: true)
                return HostScreens(items: [display], prepare: { mode, callbacks in
                    let encoder = try await callbacks.makeEncoder(mode: mode)
                    pending = encoder
                    interrupt()
                    return encoder
                }, open: { _, _, _, _ in
                    Issue.record("停止共享后不得再打开采集流")
                    throw LinkError.missingVideo
                })
            })
        interrupt = { [weak service] in service?.stop() }
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in Task { @MainActor in await service.accept(connection); completion.finish() } }
        listener.start(queue: .global())
        defer { listener.cancel(); service.stop() }
        let deadline = ContinuousClock.now + .seconds(5)
        while (listener.port?.rawValue ?? 0) == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let port = try #require(listener.port)
        let phone = DesktopSocket(.hostPort(host: "127.0.0.1", port: port))
        let timeout = Task { try await Task.sleep(for: .seconds(4)); phone.close() }
        defer { timeout.cancel(); phone.close() }
        var noise = NoiseXX()
        try await phone.send(noise.first())
        var (third, tx, rx) = try noise.finish(await phone.receive(), identity: owner, knownHost: mac.publicKey.rawRepresentation)
        try await phone.send(third)
        let data = try rx.open(await phone.receive())
        let response = try JSONDecoder().decode(AuthPacket.self, from: data.dropFirst())
        try #require(response.t == "ok")
        // 客户端可先读到 ok，等主机的写入回调完成后再触发撤销。
        let authorizedBy = ContinuousClock.now + .seconds(2)
        while !service.checkSession(), ContinuousClock.now < authorizedBy {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(service.checkSession())
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        input.handle(DesktopInput.key(43)[0], in: bounds)
        input.handle(.pointer("down", .zero), in: bounds)
        let event: String
        let reason: String
        switch action {
        case .capture:
            granted = false
            let active = service.checkSession()
            try #require(!active)
            event = "captureDenied"
            reason = "captureDenied"
        case .device:
            try service.revoke(other)
            #expect(credentials.viewers == [current])
            #expect(service.busy && service.checkSession())
            #expect(posted == [.keyDown, .leftMouseDown])
            try service.revoke(current)
            #expect(credentials.viewers.isEmpty)
            event = "endedAtMac"
            reason = "accessRevoked"
        case .all:
            try service.revokeAll()
            #expect(credentials.viewers.isEmpty)
            event = "endedAtMac"
            reason = "accessRevoked"
        case .failedSave:
            #expect(throws: LinkError.hostPairingStorage) { try service.revokeAll() }
            #expect(credentials.viewers == [current, other])
            event = "endedAtMac"
            reason = "sharingStopped"
        case .stopPreparing:
            try await phone.send(tx.seal(DesktopInput(t: "hello", w: 640, v: noise.negotiated).packet()))
            for await _ in finished {}
            #expect(pending == nil)
            event = "endedAtMac"
            reason = "sharingStopped"
        case .stop:
            service.stop()
            #expect(credentials.viewers == [current, other])
            event = "endedAtMac"
            reason = "sharingStopped"
        case .disconnect:
            service.disconnect()
            #expect(credentials.viewers == [current, other])
            event = "endedAtMac"
            reason = "hostEnded"
        }
        #expect(posted == [.keyDown, .leftMouseDown, .keyUp, .leftMouseUp])
        #expect(!service.busy)
        var message = try rx.open(await phone.receive())
        if action == .stopPreparing {
            let initial = try JSONDecoder().decode(DesktopInput.self, from: message.dropFirst())
            #expect(initial.t == "screens")
            message = try rx.open(await phone.receive())
        }
        #expect(message.first == 0x10)
        let terminal = try JSONDecoder().decode(DesktopInput.self, from: message.dropFirst())
        #expect(terminal.t == event)
        let kind = reason == "hostEnded" || reason == "captureDenied" ? nil : reason
        #expect(terminal.kind == kind)
        #expect(service.diagnostics.contains { $0.contains("end stage=\(action == .stopPreparing ? "capture" : "hello") reason=\(reason)") })
        await #expect(throws: LinkError.closed) { try await phone.receive() }
        // #14 C18 停止后紧接着退出也要等待最后一条消息。模拟不关闭读写端的手机。
        if action == .stop {
            let pending = try #require(service.prepareToQuit())
            let start = ContinuousClock.now
            await pending.value
            let elapsed = ContinuousClock.now - start
            #expect(elapsed >= .seconds(1) && elapsed < .seconds(3.5))
            #expect(!service.busy)
        }
    }

    // #14 A network handoff must not spend the entire retry budget waiting for the old socket.
    @MainActor @Test(.timeLimit(.minutes(1))) func onlySamePairedDeviceCanResumeSilentConnection() async throws {
        let mac = NoiseXX.Key(), owner = NoiseXX.Key(), other = NoiseXX.Key()
        var stored = HostCredentials(secret: mac.rawRepresentation,
                                          viewers: [owner.publicKey.rawRepresentation, other.publicKey.rawRepresentation])
        stored.details = [owner.publicKey.rawRepresentation: .init(model: "private-viewer-model")]
        let credentials = stored
        let origin = ContinuousClock.now
        let offset = Mutex(Duration.zero)
        var posted: [CGEventType] = []
        let input = RemoteInput(post: { posted.append($0.type) }, now: { 0 })
        let service = HostService(store: CredentialStore(load: { credentials }, save: { _ in }),
            activity: HostActivity { Issue.record("未进入桌面时不应申请保活"); return {} }, input: input, name: "private-host-label", now: { Date(timeIntervalSince1970: offset.withLock { $0 } / .seconds(1)) },
            captureAllowed: { true }, trusted: { false }, pin: { Issue.record("Cannot pair over a busy session"); return "000000" },
            device: { nil }, selection: { "private-selection" }, focused: { nil }, geometry: { _ in nil },
            resources: { ProcessResources(resident: 42, footprint: 18, thermal: .serious) },
            clock: { origin + offset.withLock { $0 } })
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in Task { @MainActor in await service.accept(connection) } }
        listener.start(queue: .global())
        defer { listener.cancel(); service.stop() }
        let deadline = ContinuousClock.now + .seconds(5)
        while (listener.port?.rawValue ?? 0) == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let port = try #require(listener.port)

        var busyIDs: [String] = []
        func login(_ key: NoiseXX.Key, expecting status: String = "ok") async throws -> DesktopSocket {
            let phone = DesktopSocket(.hostPort(host: "127.0.0.1", port: port))
            let timeout = Task { try await Task.sleep(for: .seconds(3)); phone.close() }
            defer { timeout.cancel() }
            var noise = NoiseXX()
            try await phone.send(noise.first())
            let reply = try await phone.receive()
            var (third, _, rx) = try noise.finish(reply, identity: key, knownHost: mac.publicKey.rawRepresentation)
            try await phone.send(third)
            let data = try rx.open(await phone.receive())
            let response = try JSONDecoder().decode(AuthPacket.self, from: data.dropFirst())
            #expect(response.t == status)
            if status == "busy" { busyIDs.append(noise.diagnosticID) }
            #expect(response.y == nil && response.n == nil && response.tag == nil)
            return phone
        }

        // #76 等待管理员密码以更换音频驱动时不接入会话，否则随后重启音频会打断它。
        service.refusesConnections = true
        await #expect(throws: (any Error).self) { try await login(owner) }
        #expect(!service.busy)
        service.refusesConnections = false
        let original = try await login(owner)
        defer { original.close() }
        // #14 C10 已配对设备能区分占用和断网，陌生设备不能探测会话或触发新配对。
        try await login(other, expecting: "busy").close()
        try await login(owner, expecting: "busy").close()
        await #expect(throws: (any Error).self) { try await login(.init()) }
        offset.withLock { $0 = .seconds(4) }
        try await login(other, expecting: "busy").close()
        await #expect(throws: (any Error).self) { try await login(.init()) }
        let resumed = try await login(owner)
        defer { resumed.close() }
        await #expect(throws: (any Error).self) { try await original.receive() }
        #expect(service.busy)
        let trace = service.diagnostics.joined(separator: "\n")
        // #14 K02 占用回复的诊断标识必须能和发起连接的手机对应。
        #expect(Set(busyIDs).count == 3)
        for id in busyIDs { #expect(trace.contains("paired viewer notified busy candidate=\(id)")) }
        #expect(trace.contains("end stage=hello reason=replaced"))
        #expect(trace.contains("residentBytes=42 footprintBytes=18 thermal=serious"))
        #expect(trace.contains("samples=0 missed=0 lastEncodedAgeMs=-"))
        #expect(!trace.contains(mac.rawRepresentation.base64EncodedString()))
        #expect(!trace.contains(owner.publicKey.rawRepresentation.base64EncodedString()))

        // #14 C11 真实回环接替后重新计时。在等待 hello 时注入按键，不触发真实屏幕采集。
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        input.handle(DesktopInput.key(43)[0], in: bounds)
        input.handle(.pointer("down", .zero), in: bounds)
        offset.withLock { $0 = .seconds(7) }
        #expect(service.checkSession())
        #expect(posted == [.keyDown, .leftMouseDown])
        offset.withLock { $0 = .seconds(8) }
        #expect(service.checkSession())
        #expect(service.checkSession())
        #expect(posted == [.keyDown, .leftMouseDown, .keyUp, .leftMouseUp])
        #expect(service.busy)
        offset.withLock { $0 = .seconds(17) }
        #expect(!service.checkSession())
        #expect(!service.busy && posted.count == 4)
        let lines = service.diagnostics
        #expect(lines.filter { $0.contains("uplink release keys=1 buttons=1 lastUplink=authenticated ageMs=4000") }.count == 1)
        #expect(lines.contains { $0.contains("uplink timeout lastUplink=authenticated ageMs=13000") })
        #expect(lines.contains { $0.contains("end stage=hello reason=uplinkTimeout") })
        await #expect(throws: (any Error).self) { try await resumed.receive() }

        // #14 K03 会话已结束时也能离线导出。取消不写入，确认后写入预览原文。
        var writes = 0
        service.exportDiagnostics(choose: { _ in nil }, write: { _, _ in writes += 1 })
        #expect(writes == 0)
        let target = URL(fileURLWithPath: "/Towa-Mac.txt")
        let before = service.diagnostics.joined(separator: "\n")
        var preview = ""
        service.exportDiagnostics(choose: { report in
            preview = report
            offset.withLock { $0 += .seconds(3) }
            return target
        }, write: { url, text in
            writes += 1
            #expect(url == target)
            #expect(text == preview)
        })
        #expect(writes == 1)
        #expect(preview.hasSuffix(before))
        // 保存面板附着在窗口上时异步等待：取消仍不写入，面板打开期间新增的记录不进入这次导出。
        await service.exportDiagnostics(choosing: { _ in nil }, write: { _, _ in writes += 1 })
        #expect(writes == 1)
        let opened = service.diagnostics.joined(separator: "\n")
        var sheet = "", written = ""
        await service.exportDiagnostics(choosing: { report in
            sheet = report
            await Task.yield()
            offset.withLock { $0 += .seconds(3) }
            return target
        }, write: { _, text in written = text })
        #expect(written == sheet && sheet.hasSuffix(opened))
        #expect(!sheet.hasSuffix(service.diagnostics.joined(separator: "\n")))
        #expect(!preview.hasSuffix(service.diagnostics.joined(separator: "\n")))
        #expect(preview.contains("end stage=hello reason=uplinkTimeout"))
        for secret in ["private-viewer-model", "private-host-label", "private-selection", "127.0.0.1",
                       credentials.label(for: owner.publicKey.rawRepresentation),
                       mac.rawRepresentation.base64EncodedString(), owner.publicKey.rawRepresentation.base64EncodedString()] {
            #expect(!preview.contains(secret))
        }
    }
}

extension ProtocolTests {
    // #14 E02 实际完整源帧和编码完成数各自累计，补帧、暂停不能冒充采集速率。
    @Test func measuredFrameRatesSeparateCaptureAndEncode() {
        var load = VideoWorkload()
        load.captured()
        #expect(load.pong(1, at: 100_000).captureFPS == nil)
        for _ in 0..<30 { load.captured() }
        for n in 0..<25 { load.encoded(at: 100_000 + n * 20_000) }
        let active = load.pong(2, at: 600_000)
        #expect(active.captureFPS == 60 && active.encodeFPS == 50)
        load.encoded(at: 1_400_000)
        let repair = load.pong(3, at: 1_600_000)
        #expect(repair.captureFPS == 0 && repair.encodeFPS == 1)
        load.resetRates()
        #expect(load.pong(4, at: 7_500_000).encodeFPS == nil)
        #expect(load.capturedFrames == 31 && load.encodedFrames == 26)
    }

    // #14 E04 采样包括尚未完成的写入；静止后不会重复上一次的拥塞计数。
    @Test func heartbeatMeasuresStalledWritesAndIndependentEncodeIntervals() throws {
        var load = VideoWorkload()
        load.begin(at: 0)
        #expect(load.pong(1, at: 130_000).encodeMS == 130)
        load.encoded(at: 150_000)
        load.supersede()
        let stalled = load.pong(2, at: 450_000)
        #expect(stalled.sentAt == 2 && stalled.replaced == 1)
        #expect(stalled.encodeMS == 150 && stalled.writeMS == 300)
        load.written(at: 550_000)
        load.begin(at: 560_000)
        load.encoded(at: 580_000)
        load.written(at: 600_000)
        let completed = load.pong(3, at: 610_000)
        #expect(completed.writeMS == 210 && completed.encodeMS == 20)
        let idle = load.pong(4, at: 1_000_000)
        #expect(idle.writeMS == 0 && idle.encodeMS == 0)
        #expect(idle.replaced == 0)
    }

    // 适配窗口时只采集该窗口，按原生 2 倍输出，超出编码上限时等比缩小。
    @Test func windowCropSamplesAtNativeRetina() {
        #expect(CaptureCrop.pixels(for: CGSize(width: 700, height: 1120)) == CGSize(width: 1400, height: 2240))
        #expect(CaptureCrop.pixels(for: CGSize(width: 2560, height: 1440)) == CGSize(width: 3840, height: 2160))
        let display = CGSize(width: 2560, height: 1440)
        let region = CGRect(x: 930.0 / 2560, y: 18.0 / 1440, width: 700.0 / 2560, height: 1120.0 / 1440)
        #expect(CaptureCrop.rect(region, in: display) == CGRect(x: 930, y: 18, width: 700, height: 1120))
        let edge = CGRect(x: 0.9, y: 0.5, width: 0.1000001, height: 0.5000001)
        #expect(CaptureCrop.rect(edge, in: display).maxX <= display.width)
        #expect(CaptureCrop.rect(edge, in: display).maxY <= display.height)
        // 声明的范围与采集范围一致：裁剪时是窗口，新采集流开始时是整块屏幕。
        let window = CaptureCrop.source(CGRect(x: 930, y: 18, width: 700, height: 1120), display: display,
                                        pixels: CGSize(width: 1400, height: 2240))
        #expect(window.frame == region && window.display == display && window.pixels == CGSize(width: 1400, height: 2240))
        #expect(CaptureCrop.source(nil, display: display, pixels: CGSize(width: 2240, height: 1260)).frame
                == CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    // 采集范围改变后帧尺寸随之改变。编码器按新尺寸重建会话，以关键帧开始，降档状态保持不变。
    @Test func encoderFollowsCroppedFrameSize() async throws {
        let mode = VideoMode(source: CGSize(width: 640, height: 400), request: DesktopInput(t: "hello", w: 640))
        let (stream, sink) = AsyncStream<Bool>.makeStream()
        let encoder = try HEVCEncoder(mode: mode, output: { packets, done in
            let key = packets.last?[1] == 1
            done()
            sink.yield(key)
        }, fail: { sink.finish() })
        let timeout = Task { try await Task.sleep(for: .seconds(10)); sink.finish() }
        defer { timeout.cancel(); encoder.stop(); sink.finish() }
        func image(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            try #require(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer) == kCVReturnSuccess)
            return try #require(buffer)
        }
        var iterator = stream.makeAsyncIterator()
        let full = try image(mode.width, mode.height)
        let cropped = try image(320, 512)
        var keys: [Bool] = []
        for (index, frame) in [full, full, cropped, cropped].enumerated() {
            if index == 2 { #expect(encoder.reduce(true)) }
            encoder.encode(frame, time: CMTime(value: Int64(index), timescale: Int32(mode.fps)))
            keys.append(try #require(await iterator.next()))
        }
        #expect(keys == [true, false, true, false])
        #expect(encoder.size.width == 320 && encoder.size.height == 512)
        #expect(encoder.settings.width == 320 && encoder.settings.height == 512)
        #expect(encoder.settings.kbps == mode.kbps / 2)
    }

    // #14 E07 连续滚动跨过两秒时避免无请求的全帧突发，主动恢复仍须立即获得独立画面。
    @Test(arguments: [15, 60]) func shortScrollAvoidsPeriodicKeyframeButCanRepairImmediately(fps: Int) async throws {
        let mode = VideoMode(source: CGSize(width: 640, height: 400), request: DesktopInput(t: "hello", w: 640, fps: fps))
        let (stream, sink) = AsyncStream<Bool>.makeStream()
        let encoder = try HEVCEncoder(mode: mode, output: { packets, done in
            let key = packets.last?[1] == 1
            done()
            sink.yield(key)
        }, fail: { sink.finish() })
        let timeout = Task { try await Task.sleep(for: .seconds(10)); sink.finish() }
        defer { timeout.cancel(); encoder.stop(); sink.finish() }
        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, mode.width, mode.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer) == kCVReturnSuccess)
        let image = try #require(buffer)
        var iterator = stream.makeAsyncIterator()
        let repair = 3 * mode.fps
        var keys: [Int] = []
        for index in 0...repair {
            if index == mode.fps || index == 2 * mode.fps {
                let reduced = index == mode.fps
                #expect(encoder.reduce(reduced))
                #expect(encoder.settings.kbps == (reduced ? mode.kbps / 2 : mode.kbps))
            }
            if index == repair { encoder.requestKeyframe() }
            encoder.encode(image, time: CMTime(value: Int64(index), timescale: Int32(mode.fps)))
            let key = await iterator.next()
            if try #require(key as Bool?) { keys.append(index) }
        }
        #expect(keys == [0, repair])
    }

    // #14 E07/E08 写入未完成时只保留最新源帧，静止后的修复不能依赖下一次鼠标移动。
    @Test func stillDesktopRepairSurvivesBackpressure() async throws {
        let mode = VideoMode(source: CGSize(width: 640, height: 400), request: DesktopInput(t: "hello", w: 640))
        typealias Delivery = ([Data], @Sendable () -> Void)
        let (stream, sink) = AsyncStream<Delivery>.makeStream()
        let encoder = try HEVCEncoder(mode: mode, output: { packets, done in
            sink.yield((packets, done))
        }, fail: { sink.finish() })
        let timeout = Task { try await Task.sleep(for: .seconds(3)); sink.finish() }
        defer { timeout.cancel(); sink.finish() }
        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, mode.width, mode.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer) == kCVReturnSuccess)
        let image = try #require(buffer)
        encoder.recordCapture()
        encoder.encode(image, time: .zero)
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        let first = try #require(initial)
        encoder.encode(image, time: CMTime(value: 1, timescale: 30))
        encoder.requestKeyframe()
        encoder.encode(image, time: CMTime(value: 2, timescale: 30))
        #expect(encoder.pressure.delayed == 2 && encoder.pressure.superseded == 1)
        let packet = try #require(first.0.last)
        let queued = packet.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt64.self)) }
        let encoded = packet.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: 10, as: UInt64.self)) }
        #expect(queued > 0 && encoded > queued)
        #expect(encoder.pong(10).replaced == 1)
        #expect(encoder.pong(11).replaced == 0)
        first.1()
        let next = await iterator.next()
        let repair = try #require(next)
        let interval = encoder.takeDurations()
        #expect(interval.encoding.summary.hasPrefix("n=2 "))
        #expect(interval.delivery.summary.hasPrefix("n=1 "))
        #expect(encoder.currentDurations.encoding.summary == "n=0")
        var freshDecoder = DesktopVideo()
        let frames = try repair.0.compactMap { try freshDecoder.consume($0) }
        #expect(frames.count == 1)
        // #14 E11 丢弃排队中的旧帧，恢复的第一帧必须能由新解码器独立解码。
        encoder.recordCapture()
        encoder.encode(image, time: CMTime(value: 3, timescale: 30))
        encoder.interruptCapture(.suspended)
        #expect(encoder.pressure.state == .suspended)
        repair.1()
        encoder.recordCapture()
        encoder.encode(image, time: CMTime(value: 4, timescale: 30))
        let resumed = await iterator.next()
        let delivery = try #require(resumed)
        defer { delivery.1() }
        var resumedDecoder = DesktopVideo()
        let decoded = try delivery.0.compactMap { try resumedDecoder.consume($0) }
        #expect(decoded.count == 1)
        withExtendedLifetime(encoder) {}
    }
}

extension ProtocolTests {
    // #14 E02 小画面持续滚动时实时码控在预热后掉帧。首选不可用时仍要尝试原来的低延迟硬件。
    @Test func compactSixtyRetriesRealtimeBeforeSystemEncoder() throws {
        func attempted(width: Int, height: Int, fps: Int, reading: Bool = false) throws -> [HEVCEncoder.Profile] {
            let mode = VideoMode(source: CGSize(width: width, height: height),
                                 request: DesktopInput(t: "hello", w: width, fps: fps, textPriority: reading))
            var tried = [HEVCEncoder.Profile]()
            _ = try HEVCEncoder(mode: mode, prepare: { mode, profile in
                tried.append(profile)
                guard profile == .system else { return nil }
                return HEVCEncoder.prepareSession(mode, profile)
            }, output: { _, done in done() }, fail: {})
            return tried
        }
        let all: [HEVCEncoder.Profile] = [.immediate, .lowLatency, .system]
        let original: [HEVCEncoder.Profile] = [.lowLatency, .system]
        #expect(try attempted(width: 1280, height: 800, fps: 60) == all)
        #expect(try attempted(width: 800, height: 1280, fps: 60) == all)
        #expect(try attempted(width: 1280, height: 800, fps: 30) == original)
        #expect(try attempted(width: 1280, height: 800, fps: 60, reading: true) == original)
        #expect(try attempted(width: 1920, height: 1200, fps: 60) == original)
    }

    // #14 E04 只改平均码率时，高运动画面降档后仍会占满原带宽。恢复时不能遗留低档上限。
    @Test func compactSixtyTightensByteLimitWhileReduced() throws {
        let mode = VideoMode(source: CGSize(width: 1280, height: 800),
                             request: DesktopInput(t: "hello", w: 1280, fps: 60, kbps: 4000))
        var session: VTCompressionSession?
        let encoder = try HEVCEncoder(mode: mode, prepare: { mode, profile in
            session = HEVCEncoder.prepareSession(mode, profile)
            return session
        }, output: { _, done in done() }, fail: {})
        guard encoder.profile == .immediate, let session else { return }
        func limits() -> [Int] {
            var value: CFTypeRef?
            _ = withUnsafeMutablePointer(to: &value) {
                VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, allocator: nil,
                                      valueOut: UnsafeMutableRawPointer($0))
            }
            return (value as? [NSNumber] ?? []).map(\.intValue)
        }
        #expect(limits() == [750_000, 1])
        #expect(encoder.reduce(true))
        #expect(limits() == [250_000, 1])
        #expect(encoder.reduce(false))
        #expect(limits() == [750_000, 1])
    }

    // #14 E04 不支持低延迟 HEVC 的 Mac 仍可连接，并能跟随手机调整码率。
    @Test func unavailableLowLatencyEncoderRetriesWithSystemDefaults() throws {
        let mode = VideoMode(source: CGSize(width: 1280, height: 800), request: DesktopInput(t: "hello"))
        var attempts: [Bool] = []
        let encoder = try HEVCEncoder(mode: mode, prepare: { mode, profile in
            attempts.append(profile.specification != nil)
            if let spec = profile.specification {
                let values = spec as NSDictionary
                #expect(values[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] as? Bool == true)
                #expect(values[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] as? Bool == true)
                return nil
            }
            return HEVCEncoder.prepareSession(mode, .system)
        }, output: { _, done in done() }, fail: {})
        #expect(attempts == [true, false])
        #expect(encoder.profile == .system)
        #expect(encoder.reduce(true))
        #expect(encoder.settings.kbps == mode.kbps / 2)
        #expect(encoder.reduce(false))
        #expect(encoder.settings.kbps == mode.kbps)
    }

    @Test func textPriorityLimitsMotionAndReportsEncoderRate() throws {
        let source = CGSize(width: 1440, height: 900)
        var request = DesktopInput(t: "hello", w: 1440, fps: 60, kbps: 12000)
        let normal = VideoMode(source: source, request: request)
        #expect(normal.fps == 60 && !normal.textPriority)
        request.textPriority = true
        let reading = VideoMode(source: source, request: request)
        #expect(reading.fps == 30 && reading.width == normal.width && reading.height == normal.height)
        let encoder = try HEVCEncoder(mode: reading, output: { _, done in done() }, fail: {})
        #expect(encoder.settings.kbps == 12000)
        #expect(encoder.reduce(true))
        #expect(encoder.settings.kbps == 6000)
        #expect(encoder.reduce(false))
        #expect(encoder.settings.kbps == 12000)
        request.fps = 15
        #expect(VideoMode(source: source, request: request).fps == 15)
    }

    @Test func refinementWaitsForActualStopAndDoesNotRepeatForCaretBlink() {
        var policy = StillRefinement()
        func observe(_ ms: Int) -> Bool { policy.observe(at: .milliseconds(ms)) }
        func fire(_ ms: Int) -> Duration? { policy.fire(at: .milliseconds(ms)) }
        for ms in [0, 500, 1000, 1500, 2000, 2500] { #expect(!observe(ms)) }
        #expect(fire(3000) == nil)
        for ms in [3500, 3540, 3580, 3620, 3660] { #expect(!observe(ms)) }
        #expect(observe(3700))
        #expect(!observe(3800))
        #expect(fire(4050) == .milliseconds(100))
        #expect(fire(4150) == .zero)
        #expect(fire(4500) == nil)
    }
}

extension ProtocolTests {
    @Test func diagnosticStagePreservesFirstCauseDuringClose() {
        var lifetime = LinkLifetime()
        lifetime.stage = .desktop
        lifetime.finish(.captureDenied)
        lifetime.finish(.transportClosed)
        #expect(lifetime.end == "end stage=desktop reason=captureDenied")
        var pairing = LinkLifetime()
        pairing.stage = .pairing
        pairing.finish(.pairingTimeout)
        #expect(pairing.end == "end stage=pairing reason=pairingTimeout")
    }

    // #14 E12、K13 采样以认证为起点，长暂停不补写虚构读数，切屏后不沿用上一帧。
    @Test func streamSamplingAccountsForLateTicksAndMissingFrames() {
        let origin = ContinuousClock.now
        var sampling = StreamSampling(start: origin)
        let early = sampling.due(at: origin + .seconds(29))
        #expect(!early)
        for i in 1...120 {
            let tick = sampling.due(at: origin + .seconds(30 * i) + .milliseconds(500))
            #expect(tick)
        }
        #expect(sampling.samples == 120 && sampling.missed == 0)
        let late = origin + .seconds(3700)
        let delayed = sampling.due(at: late)
        #expect(delayed)
        #expect(sampling.samples == 121 && sampling.missed == 2)
        let duplicate = sampling.due(at: late)
        #expect(!duplicate)
        sampling.lastFrame = late - .milliseconds(250)
        #expect(sampling.summary(at: late).contains("lastEncodedAgeMs=250"))
        sampling.lastFrame = nil
        #expect(sampling.summary(at: late).contains("lastEncodedAgeMs=-"))
        #expect(ProcessResources(resident: nil, footprint: nil, thermal: .fair).summary == "residentBytes=- footprintBytes=- thermal=fair")
    }

    // #14 E12 查看实时诊断不截断下次采样，多核进程可以超过单核 100%。
    @Test func processCPUUsesRealTimeAndSkipsUnavailableReadings() {
        let start = ContinuousClock.now
        func reading(_ cpu: Int64?) -> ProcessResources {
            ProcessResources(resident: 321, footprint: 123, thermal: .nominal, cpuMicros: cpu)
        }
        var sampler = StreamSampling(start: start, initial: reading(5_000_000))
        #expect(sampler.resources(reading(5_000_000), at: start).contains("cpuPermille=-"))
        #expect(sampler.resources(reading(8_000_000), at: start + .seconds(6)).contains("cpuPermille=500"))
        let tick = start + .seconds(31)
        #expect(sampler.resources(reading(51_500_000), at: tick).hasSuffix("cpuPermille=1500 intervalMs=31000"))
        sampler.advance(reading(51_500_000), at: tick)
        #expect(sampler.resources(reading(51_500_000), at: tick + .seconds(1)).contains("cpuPermille=0 "))
        #expect(sampler.resources(reading(nil), at: tick + .seconds(1)).contains("cpuPermille=-"))
        sampler.advance(reading(nil), at: tick + .seconds(1))
        #expect(sampler.resources(reading(55_000_000), at: tick + .seconds(2)).contains("cpuPermille=-"))
    }

    @Test func longTraceKeepsFirstFrameAndAllHalfMinuteIntervals() {
        var trace = HostTimeline()
        trace.append("renderer ready", as: .milestone)
        for i in 1...120 {
            for _ in 0..<20 { trace.append("text posted", as: .event) }
            trace.append("t=\(i * 30)", as: .sample)
        }
        let report = trace.lines
        #expect(report.first == "renderer ready")
        #expect(report.last == "t=3600" && report.contains("t=1800"))
        #expect(report.count == 1 + 120 + 256)
    }

    @Test func frameDurationsBoundMemoryAndUseNearestRank() {
        var values = FrameDurations()
        #expect(values.summary == "n=0")
        for i in (1...20).reversed() { values.add(i) }
        #expect(values.summary == "n=20 p50us=10 p95us=19")
        for _ in 1...4096 { values.add(123) }
        #expect(values.summary == "n=4096 p50us=123 p95us=123")
    }
}

extension ProtocolTests {
    @Test func usageSelectsMostConsumedLiveCodexWindowWithoutAccountData() throws {
        let report = Data(#"{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":32,"windowDurationMins":300,"resetsAt":200},"secondary":{"usedPercent":75,"windowDurationMins":10080,"resetsAt":150},"credits":{"balance":"private"}}},"rateLimits":{"limitId":"other","primary":{"usedPercent":80,"windowDurationMins":300}}}"#.utf8)
        let result = try #require(CodexUsageSource.decode(report, now: Date(timeIntervalSince1970: 100)))
        #expect(result.windowDurationMins == 10080 && result.usedPercent == 75)
        let wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
        #expect(Set(wire.keys) == ["windowDurationMins", "resetsAt", "usedPercent"])
        #expect(CodexUsageSource.decode(report, now: Date(timeIntervalSince1970: 150))?.usedPercent == 32)
        #expect(CodexUsageSource.decode(report, now: Date(timeIntervalSince1970: 200)) == nil)
        for id in ["other", "codex"] {
            let response = Data("{\"rateLimits\":{\"limitId\":\"\(id)\",\"primary\":{\"usedPercent\":45,\"windowDurationMins\":300}}}".utf8)
            #expect((CodexUsageSource.decode(response, now: .distantPast) != nil) == (id == "codex"))
        }
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func disablingUsageClearsSubtitleAndSkipsLookups() async {
        var lookups = 0
        let source = CodexUsageSource(running: {
            lookups += 1
            return URL(fileURLWithPath: "/Applications/ChatGPT.app")
        }, read: { _ in CodexUsage(usedPercent: 20, windowDurationMins: 300, resetsAt: nil) })
        let feed = UsageFeed(source: source)
        let events = AsyncStream<CodexUsage?>.makeStream()
        let start = ContinuousClock.now
        func refresh(_ enabled: Bool, _ seconds: Int) {
            feed.update(enabled: enabled, at: start + .seconds(seconds), now: .distantPast) { events.continuation.yield($0) }
        }
        refresh(false, 0)
        #expect(lookups == 0)
        refresh(true, 1)
        var iterator = events.stream.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first??.usedPercent == 20)
        refresh(false, 2)
        events.continuation.finish()
        let cleared = await iterator.next()
        #expect(cleared != nil && cleared! == nil && lookups == 1)
    }
}

extension ProtocolTests {
    // #14 E11 静止时可继续补帧，整屏中断后必须等到下一张有效画面。
    @Test func interruptedScreenDropsRepairSurface() {
        for (status, state) in [(SCFrameStatus.blank, DesktopCaptureState.blank), (.suspended, .suspended), (.stopped, .stopped)] {
            var cache = ScreenFrameCache<Int>()
            #expect(cache.receive(.complete, image: 1) == .available)
            #expect(cache.receive(.idle, image: nil) == nil)
            #expect(cache.latest == 1)
            #expect(cache.receive(status, image: nil) == state)
            #expect(cache.receive(.started, image: nil) == nil)
            #expect(cache.receive(.complete, image: nil) == nil)
            #expect(cache.latest == nil)
            #expect(cache.receive(.complete, image: 2) == .available)
            #expect(cache.latest == 2)
        }
    }

    @Test func interruptionIsNotACapturedFrame() {
        var work = VideoWorkload()
        #expect(work.pong(0, at: 0).captureState == nil)
        work.captured()
        #expect(work.pong(1, at: 1_000_000).captureState == "available")
        work.interrupted(.blank)
        let blank = work.pong(2, at: 2_000_000)
        #expect(blank.captureState == "blank")
        #expect(blank.captureFPS == 0)
        work.captured()
        #expect(work.pong(3, at: 3_000_000).captureState == "available")
    }
}

// 高运动整改：1 Mbps 下高运动画面实际只用约 2 Mbps，旧的单级降档只把 12 Mbps 上限减半，对实际输出没有约束，
// 回显 p95 达 8 至 13 秒。新版手机附带实收码率，主机必须逐级降到实收以下，并在低码率时降帧。
extension ProtocolTests {
    private var compact: VideoMode {
        VideoMode(source: CGSize(width: 1280, height: 800), request: DesktopInput(t: "hello", w: 1280, fps: 60, kbps: 12000))
    }

    @Test func ladderStepsBelowReceivedRateAndRecoversLevelByLevel() {
        let mode = compact
        // 无积压：降到实收六成，插入不超过实际编码码率的翻倍回升级。
        var ladder = VideoLadder()
        #expect(ladder.fps(mode) == 60)
        let first = ladder.lower(from: mode, received: 900, age: 0, output: 2100)
        #expect(first && ladder.levels == [1080, 540] && ladder.fps(mode) == 30)
        // 已降档后继续拥塞：回升路径上限不超过当前目标。
        let second = ladder.lower(from: mode, received: 450, age: 100, output: 900)
        #expect(second && ladder.levels == [1080, 540, 270] && ladder.fps(mode) == 15)
        // 回升逐级撤销，级数归零回到建流码率。
        var seen: [Int?] = []
        while !ladder.levels.isEmpty {
            _ = ladder.raise(to: mode)
            seen.append(ladder.kbps)
        }
        #expect(seen == [540, 1080, nil] && ladder.fps(mode) == 60)
        let empty = ladder.raise(to: mode)
        #expect(!empty)
        // 实收高于当前目标时取当前目标的 70%，保证每级都真的下降；不知实际编码码率时回升路径以当前目标为上限。
        var high = VideoLadder()
        let changed = high.lower(from: mode, received: 40_000)
        #expect(changed && high.levels == [8400] && high.fps(mode) == 60)
    }

    // 1 Mbps 实测降档前已积压 4 至 6 秒。按积压计算排空目标：积压越多降得越深，两秒以上直接到下限。
    @Test func ladderDrainsReportedBacklogWithinAboutTwoSeconds() {
        let mode = compact
        var mild = VideoLadder()
        _ = mild.lower(from: mode, received: 900, age: 800, output: 2100)
        #expect(mild.kbps == 540)
        var heavy = VideoLadder()
        _ = heavy.lower(from: mode, received: 900, age: 1500, output: 2100)
        #expect(heavy.levels == [2000, 1000, 500, 250] && heavy.fps(mode) == 15)
        var flooded = VideoLadder()
        _ = flooded.lower(from: mode, received: 900, age: 6000, output: 2100)
        #expect(flooded.kbps == VideoLadder.floor)
        // 已在下限：不加级，设置不变。
        let more = flooded.lower(from: mode, received: 200, age: 3000, output: 300)
        #expect(!more && flooded.levels == [2000, 1000, 500, 250])
    }

    // 链路未受限（实收接近实际编码码率）且没有积压时，往返变长不降档；有积压或实收明显低于编码码率才按链路降。
    // 数值取自不限速抖动（第三轮第 6 格）与 E04 上行延迟段的实测。
    @Test func latencyWithoutBacklogOnAnUnlimitedLinkKeepsTheLevel() {
        let mode = compact
        var jitter = VideoLadder()
        let jitterChanged = jitter.lower(from: mode, received: 1584, age: 150, output: 1700)
        #expect(!jitterChanged && jitter.levels.isEmpty && jitter.fps(mode) == 60)
        var delayed = VideoLadder()
        let delayedChanged = delayed.lower(from: mode, received: 44, age: 30, output: 40)
        #expect(!delayedChanged && delayed.levels.isEmpty)
        var backlog = VideoLadder()
        _ = backlog.lower(from: mode, received: 2012, age: 2179, output: 40)
        #expect(backlog.levels == [VideoLadder.floor])
        var limited = VideoLadder()
        _ = limited.lower(from: mode, received: 1400, age: 150, output: 2200)
        #expect(limited.kbps == 840 && limited.fps(mode) == 30)
    }

    // PR #24 审查：手机一秒没收到视频（实收 0，主机记为 nil）时，本机也没有产出说明桌面静止，
    // 往返变长不应一路降到 250 kbps；本机在产出而手机收不到仍是拥塞。
    @Test func idleDesktopKeepsTheLevelButAStallStillStepsDown() {
        let mode = compact
        var idle = VideoLadder()
        let idleChanged = idle.lower(from: mode, received: nil, age: nil, output: nil)
        let idleZero = idle.lower(from: mode, received: nil, age: nil, output: 0)
        #expect(!idleChanged && !idleZero && idle.levels.isEmpty)
        var stalled = VideoLadder()
        _ = stalled.lower(from: mode, received: nil, age: nil, output: 900)
        #expect(stalled.kbps == mode.kbps * 7 / 10)
    }

    // PR #24 审查：系统受限路径（低数据模式）的降档请求不按往返时延豁免，也不因桌面静止跳过。
    @Test func constrainedPathAlwaysStepsDown() {
        let mode = compact
        var busy = VideoLadder()
        _ = busy.lower(from: mode, received: 1584, age: 150, output: 1700, constrained: true)
        #expect(busy.kbps == 950 && busy.fps(mode) == 30)
        var idle = VideoLadder()
        _ = idle.lower(from: mode, received: nil, age: nil, output: nil, constrained: true)
        #expect(idle.kbps == mode.kbps * 7 / 10)
    }

    @Test func encoderAppliesLadderTargetsAndReportsThem() throws {
        let mode = compact
        var session: VTCompressionSession?
        let encoder = try HEVCEncoder(mode: mode, prepare: { mode, profile in
            session = HEVCEncoder.prepareSession(mode, profile)
            return session
        }, output: { _, done in done() }, fail: {})
        #expect(encoder.step(down: true, received: 860))
        #expect(encoder.settings.kbps == 516)
        #expect(encoder.settings.fps == 30)
        #expect(encoder.settings.depth == 5)
        #expect(encoder.limited)
        if encoder.profile == .immediate, let session {
            var value: CFTypeRef?
            _ = withUnsafeMutablePointer(to: &value) {
                VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, allocator: nil,
                                      valueOut: UnsafeMutableRawPointer($0))
            }
            #expect((value as? [NSNumber] ?? []).map(\.intValue) == [516_000 / 8, 1])
        }
        #expect(encoder.step(down: false, received: 900))
        #expect(encoder.settings.kbps == 1032)
        #expect(encoder.settings.fps == 60)
        #expect(encoder.settings.depth == 4)
        // 旧版手机的 full 一次回到建流码率。
        #expect(encoder.reduce(false))
        #expect(encoder.settings.kbps == 12000 && !encoder.limited && encoder.settings.depth == 0)
    }

    // 降帧只能推迟，滚动停下时最后一帧必须补发，否则手机停在旧画面。
    @Test func frameGateDefersTheLastFrameInsteadOfDroppingIt() async throws {
        let mode = compact
        let clock = Mutex(1_000_000)
        let frames = Mutex<[Int]>([])
        let encoder = try HEVCEncoder(mode: mode, micros: { clock.withLock { $0 } }, output: { packets, done in
            if let video = packets.last, video.count > 18 {
                let queued = video.withUnsafeBytes { Int(UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt64.self))) }
                frames.withLock { $0.append(queued) }
            }
            done()
        }, fail: {})
        #expect(encoder.step(down: true, received: 500))
        #expect(encoder.settings.fps == 15)
        var image: CVPixelBuffer?
        CVPixelBufferCreate(nil, mode.width, mode.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
        let source = try #require(image)
        // 按 60 帧节拍连续送入 8 帧（主机时钟推进，实际时间几乎不变）。15 帧档接收第 1、5 帧，
        // 其余推迟，到点时只补编最新的第 8 帧。
        for index in 0..<8 {
            clock.withLock { $0 = 1_000_000 + index * 16_667 }
            encoder.encode(source, time: CMTime(value: Int64(index), timescale: 60))
        }
        try await Task.sleep(for: .milliseconds(300))
        let encoded = frames.withLock { $0 }
        #expect(encoded == [1_000_000, 1_066_668, 1_116_669])
        #expect(encoder.throttledFrames == 6)
    }

    // PR #24 复审：编码产出样本只在新帧编码完成时清理。滚动停下后，停下前的码率不能继续算作产出，
    // 否则静止桌面的降档请求跳过静止豁免，一路降到 250 kbps。
    @Test func outputExpiresWhenTheDesktopGoesIdle() async throws {
        let mode = compact
        let clock = Mutex(1_000_000)
        let encoder = try HEVCEncoder(mode: mode, micros: { clock.withLock { $0 } }, output: { _, done in done() }, fail: {})
        var image: CVPixelBuffer?
        CVPixelBufferCreate(nil, mode.width, mode.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
        let source = try #require(image)
        for index in 0..<3 {
            clock.withLock { $0 = 1_000_000 + index * 300_000 }
            encoder.encode(source, time: CMTime(value: Int64(index), timescale: 60))
            try await Task.sleep(for: .milliseconds(150))
        }
        #expect((encoder.outputKbps ?? 0) > 0)
        clock.withLock { $0 = 4_000_000 }
        #expect(encoder.outputKbps == 0)
        #expect(!encoder.step(down: true, received: nil))
        #expect(encoder.currentLadder.levels.isEmpty)
    }

    // PR #24 审查：回升退出降帧时仍有延迟帧待释放，更新的源帧先入队后，旧帧不能再送入编码器，
    // 否则覆盖更新画面，或以更早的呈现时间送入编码器而失败断流。
    @Test func raisingWithADeferredFrameKeepsFramesInOrder() async throws {
        let mode = compact
        let clock = Mutex(1_000_000)
        let frames = Mutex<[Int]>([])
        let failed = Mutex(false)
        let encoder = try HEVCEncoder(mode: mode, micros: { clock.withLock { $0 } }, output: { packets, done in
            if let video = packets.last, video.count > 18 {
                let queued = video.withUnsafeBytes { Int(UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt64.self))) }
                frames.withLock { $0.append(queued) }
            }
            done()
        }, fail: { failed.withLock { $0 = true } })
        // 540 kbps 为 30 帧档，回升一级到 1080 kbps 即退出降帧。
        #expect(encoder.step(down: true, received: 900))
        #expect(encoder.settings.fps == 30)
        var image: CVPixelBuffer?
        CVPixelBufferCreate(nil, mode.width, mode.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
        let source = try #require(image)
        // 第 0 帧入队，第 1 帧被 30 帧档推迟约 15 毫秒；随即回升到 60 帧，第 2 帧在延迟帧到点前入队。
        for index in 0..<2 {
            clock.withLock { $0 = 1_000_000 + index * 16_667 }
            encoder.encode(source, time: CMTime(value: Int64(index), timescale: 60))
        }
        #expect(encoder.step(down: false, received: nil))
        #expect(encoder.settings.fps == 60)
        clock.withLock { $0 = 1_020_000 }
        encoder.encode(source, time: CMTime(value: 2, timescale: 60))
        try await Task.sleep(for: .milliseconds(300))
        #expect(frames.withLock { $0 } == [1_000_000, 1_020_000])
        #expect(!failed.withLock { $0 })
    }
}

// 验收发现：手机每发一次 low 深度加一、每次 full 减一，主机每级降幅却由实收码率决定。
// 1 Mbps 实收时一次降档就从 12000 降到 600，手机深度只有 1；回升时主机只翻倍到 1200，手机已认为恢复，
// 之后不再发送 full，主机永久停在低档。降到下限后继续收到的 low 若不计级数，回升同样停在建流目标之下。
// 主机在 videoSettings 回传级数，手机以此为深度（见 DesktopWireTests），按该级数发 full 必须回到建流目标。
extension ProtocolTests {
    private func ladderEncoder() throws -> HEVCEncoder {
        try HEVCEncoder(mode: compact, prepare: { mode, profile in HEVCEncoder.prepareSession(mode, profile) },
                        output: { _, done in done() }, fail: {})
    }

    /// 按手机行为回升：主机回报几级就发几次 full，返回每次之后的目标码率。
    private func recover(_ encoder: HEVCEncoder) -> [Int] {
        var path: [Int] = []
        for _ in 0..<(encoder.settings.depth ?? 0) {
            _ = encoder.step(down: false, received: 0)
            path.append(encoder.settings.kbps ?? 0)
        }
        return path
    }

    @Test func singleLargeDropReturnsToStreamTargetWhenPhoneRecovers() throws {
        let encoder = try ladderEncoder()
        _ = encoder.step(down: true, received: 1000)
        #expect(encoder.settings.kbps == 600 && encoder.limited)
        // 逐级翻倍试探，最后一次 full 回到建流目标，此前始终保持限制。
        #expect(recover(encoder) == [1200, 2400, 4800, 9600, 12000])
        #expect(encoder.settings.fps == 60 && encoder.settings.depth == 0)
        #expect(!encoder.limited)
    }

    @Test func dropsPastTheFloorStayInStepWithPhoneDepth() throws {
        let encoder = try ladderEncoder()
        var levels: [Int?] = []
        var depths: [Int?] = []
        for _ in 0..<5 {
            _ = encoder.step(down: true, received: 300, age: 400)
            levels.append(encoder.settings.kbps)
            depths.append(encoder.settings.depth)
        }
        // 第一次已到下限；其后的 low 不加级，回报级数不变，手机据此不会多算。
        #expect(levels == [250, 250, 250, 250, 250])
        #expect(Set(depths).count == 1)
        let path = recover(encoder)
        #expect(path.last == 12000 && path.dropLast().allSatisfy { $0 < 12000 } && !encoder.limited)
    }

    @Test func gradualDropsRecoverThroughTheSameLevels() throws {
        let encoder = try ladderEncoder()
        var down: [Int] = []
        for received in [1800, 900, 500] {
            _ = encoder.step(down: true, received: received)
            down.append(encoder.settings.kbps ?? 0)
        }
        #expect(down == [1080, 540, 300])
        #expect(recover(encoder) == [540, 1080, 2160, 4320, 8640, 12000])
        #expect(!encoder.limited)
    }
}
