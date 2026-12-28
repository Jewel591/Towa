import CryptoKit
import Foundation
import Security
import Network
import CoreGraphics

nonisolated enum DisplayMode: Equatable, Sendable {
    case unknown, extended, mirrored, exclusive

    init(arrangement: String?, mirrored: Bool?) {
        switch arrangement {
        case "only": self = .exclusive
        case "beside":
            if let mirrored { self = mirrored ? .mirrored : .extended }
            else { self = .unknown }
        default: self = .unknown
        }
    }

    var canBringWindows: Bool { self == .extended }
}

#if os(iOS)
extension DesktopSession: MicrophoneLink {}
#endif

actor DesktopSession {
    #if os(iOS)
    private var micID: Int?
    private var micDemand: AsyncStream<Bool>.Continuation?
    private var micTimeout: Task<Void, Never>?
    #endif
    nonisolated let socket: DesktopSocket
    nonisolated let host: String
    nonisolated let direct: DirectTarget?
    var handshakeID: String { noise.diagnosticID }
    var verifiedKey: Data? { authorized ? noise.peer : nil }
    private let store: HostIdentity
    nonisolated let repairing: Bool
    private var matched: HostBinding?
    private var displaced: HostBinding?
    var verifiedRenames: [Data: String] {
        guard authorized, let matched else { return [:] }
        var names = [Data: String]()
        if let displaced { names[displaced.fingerprint] = displaced.archivedName }
        if matched.account != host { names[matched.fingerprint] = host }
        return names
    }
    var verifiedDraft: (id: String, legacy: String?)? {
        guard authorized, let matched else { return nil }
        return (matched.draftID, matched.legacyAccount)
    }
    private var noise: NoiseXX
    private let identity = NoiseXX.Key()
    private var tx: WireCipher?
    private var rx: WireCipher?
    private var pairing: ViewerPairing?
    private var authorized = false

    #if os(iOS)
    private let resources: @Sendable () -> ProcessResources

    init(host: String, direct: DirectTarget? = nil, repairing: Bool = false, resources: @escaping @Sendable () -> ProcessResources) {
        noise = NoiseXX()
        self.resources = resources
        self.repairing = repairing && direct == nil
        self.direct = direct
        self.host = host
        store = HostIdentity(account: host)
        socket = DesktopSocket(direct?.address.endpoint ?? .service(name: host, type: "_towa._tcp", domain: "local.", interface: nil))
    }

    #else
    init(host: String, socket: DesktopSocket, versions: DesktopVersions, direct: DirectTarget? = nil, repairing: Bool = false) {
        self.host = host
        self.socket = socket
        self.direct = direct
        self.repairing = repairing && direct == nil
        store = HostIdentity(account: host)
        noise = NoiseXX(versions: versions)
    }
    #endif

    private func next() async throws -> Data {
        let frame = try await socket.receive()
        guard let clear = try rx?.open(frame) else { throw LinkError.closed }
        return clear
    }

    private func auth() async throws -> AuthPacket {
        let data = try await next()
        guard data.first == 0x31 else { throw LinkError.malformed }
        return try JSONDecoder().decode(AuthPacket.self, from: data.dropFirst())
    }

    private func write(_ bytes: Data) async throws {
        guard let ciphertext = try tx?.seal(bytes) else { throw LinkError.closed }
        try await socket.send(ciphertext)
    }

    func connect(onHandshake: (@MainActor @Sendable (String) -> Void)? = nil) async throws -> Bool {
        let exact = try store.binding()
        try direct?.check(exact?.credentials)
        let discover = direct == nil
        try await socket.send(noise.first())
        #if DEBUG && os(iOS)
        socket.dial.record("noise firstSent")
        #endif
        let reply = try await socket.receive()
        let replacing = repairing, fresh = identity
        var selected: HostBinding?
        let (third, sendKey, receiveKey) = try noise.finish(reply) { peer in
            selected = try HostBinding.resolve(peer: peer, exact: exact, repairing: replacing) { key in
                discover ? try HostIdentity.previousBinding(peer: key) : nil
            }
            guard let selected else { return (fresh, false) }
            return (try selected.viewerKey, true)
        }
        matched = selected
        if replacing, let old = exact, old.peer != noise.peer { displaced = old }
        #if DEBUG && os(iOS)
        let id = noise.diagnosticID
        LinkTrace.shared.record("session \(id) handshake")
        socket.dial.record("noise hostVerified session=\(id)")
        #endif
        tx = sendKey
        rx = receiveKey
        try await socket.send(third)
        await onHandshake?(noise.diagnosticID)
        let packet = try await auth().checked()
        if packet.t == "ok", matched != nil { try authorize(); return true }
        guard packet.t == "pair", let n = packet.n else { throw LinkError.rejected }
        pairing = ViewerPairing(hash: noise.hash, attempt: n)
        return false
    }

    func submitPairingCode(_ code: String) async throws {
        guard let pairing else { throw LinkError.closed }
        let packet = try await pairing.share(code: code)
        try await write(Data([0x31]) + JSONEncoder().encode(packet))
        #if DEBUG && os(iOS)
        LinkTrace.shared.record("pairing shareSent")
        #endif
    }

    func finishPairing() async throws {
        guard let pairing else { throw LinkError.closed }
        defer { self.pairing = nil }
        let packet = try await pairing.proof { try await self.auth() }
        try await write(Data([0x31]) + JSONEncoder().encode(packet))
        #if DEBUG && os(iOS)
        LinkTrace.shared.record("pairing proofSent")
        #endif
        guard try await auth().checked().t == "ok" else { throw LinkError.rejected }
        try authorize()
    }

    // 在对端确认后才更新账户，取消或输错配对码不会影响旧设备。
    private func authorize() throws {
        if let displaced { try HostIdentity.rename(displaced, to: displaced.archivedName) }
        if let matched {
            if matched.account != host { try HostIdentity.rename(matched, to: host) }
        } else {
            let bytes = identity.rawRepresentation + noise.peer
            try store.save(bytes)
            matched = HostBinding(account: host, credentials: bytes, legacyAccount: nil)
        }
        authorized = true
        #if DEBUG && os(iOS)
        socket.dial.record("authenticated session=\(noise.diagnosticID)")
        #endif
    }

    private var sender: StreamSender?
    private var soundDecoder: SoundOpusDecoder?
    /// Detach the cipher before suspending. No heartbeat or input can follow the last record.
    func finish(_ reason: ViewerExit) async {
        guard var outbound = sender else { socket.close(); return }
        sender = nil
        let transport = socket
        let timeout = Task {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            transport.close()
        }
        defer { timeout.cancel(); transport.close() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            do { try outbound.send([reason.event]) { _ in done.resume() } }
            catch { done.resume() }
        }
    }

    #if os(iOS)
    private var pausedViewerID: Int?
    private var completedWrites = 0
    private var completedPings = 0

    func send(_ events: [DesktopInput], sent: (@MainActor @Sendable (Int, Int?) -> Void)? = nil) throws {
        try Task.checkCancellation()
        guard sender != nil else { throw LinkError.closed }
        // 暂停和恢复与输入共用有序写队列。收到匹配的主机回执前不重启心跳。
        for event in events where event.t == "viewerActive" && event.down == false {
            pausedViewerID = event.t0
        }
        let isPing = events.contains { $0.t == "ping" }
        let text = events.first { $0.t == "text" }?.t0
        let count = events.count
        try sender?.send(events) { [weak self] error in
            Task {
                guard let self else { return }
                await self.completed(error, ping: isPing)
                if error == nil { await sent?(count, text) }
            }
        }
    }

    func beginMic(id: Int, purpose: MicPurpose) throws -> AsyncStream<Bool> {
        guard micID == nil else { throw LinkError.rejected }
        try send([ViewerMessage.microphone(requestID: id, active: true, mode: purpose == .forward ? nil : purpose.rawValue).record])
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        micID = id
        micDemand = continuation
        micTimeout = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if self.micID == id { continuation.finish() }
        }
        return stream
    }

    private func micReply(requestID: Int?, state: String?, dictation: Bool) {
        guard let micID, requestID == micID else { return }
        micTimeout?.cancel()
        if dictation {
            if state != "started" { micDemand?.finish() }
        } else if state == "on" || state == "waiting" {
            micDemand?.yield(state == "on")
        } else { micDemand?.finish() }
    }

    func sendMic(_ packet: MicPacket) async throws {
        try Task.checkCancellation()
        guard sender != nil else { throw LinkError.closed }
        // 每次只允许一笔语音写入等待完成。等待期间 actor 仍可提交心跳和按键。
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            do {
                try sender?.sendMic(packet) { [weak self] error in
                    Task { await self?.completed(error, ping: false) }
                    if let error { reply.resume(throwing: error) }
                    else { reply.resume() }
                }
            } catch { reply.resume(throwing: error) }
        }
    }

    func endMic(id: Int) {
        guard micID == id else { return }
        micID = nil
        micTimeout?.cancel()
        micTimeout = nil
        micDemand?.finish()
        micDemand = nil
        // The host owns dictation focus. A stop never sends an unqualified Escape.
        try? sender?.send([ViewerMessage.microphone(requestID: id, active: false).record]) { [weak self] error in
            Task { await self?.completed(error, ping: false) }
        }
    }

    private func completed(_ error: NWError?, ping: Bool) {
        if let error {
            #if DEBUG && os(iOS)
            LinkTrace.shared.record("uplink error \(error.errorCode)")
            #endif
            socket.close()
            return
        }
        completedWrites += 1
        if ping { completedPings += 1 }
    }

    #if DEBUG && os(iOS)
    private var sampling: StreamSampling?
    private var enqueued = 0

    private func recordResources(_ stage: String, at now: ContinuousClock.Instant) {
        guard let sampling else { return }
        let value = resources()
        LinkTrace.shared.record("resources \(noise.diagnosticID) \(stage) enqueued=\(enqueued) pongs=\(health.pongs) " +
            sampling.summary(at: now, viewer: true) + " " + sampling.resources(value, at: now))
        self.sampling?.advance(value, at: now)
    }

    private var uplinkStats: String {
        "writes \(sender?.submitted ?? 0)/\(completedWrites) ping \(sender?.pings ?? 0)/\(completedPings) pong \(health.pongs)"
    }
    #endif

    private var health = StreamHealth(now: .now)

    /// 附带最近一秒实收视频码率，新版主机据此逐级降到链路吞吐以下。0 表示尚无统计。
    private func qualityRequest(_ kind: String) -> DesktopInput {
        health.request(kind, constrained: socket.connection.currentPath?.isConstrained == true)
    }
    private var metrics = DesktopMetrics(startedAt: .now)

    private func watch(_ control: @escaping @MainActor @Sendable (DesktopInput, StreamHealth) -> Void) async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard sender != nil else { return }
            if pausedViewerID != nil { continue }
            let action = health.action(at: .now)
            if action == .reconnect {
                #if DEBUG && os(iOS)
                LinkTrace.shared.record("watchdog repairs \(health.repairs) \(uplinkStats)")
                #endif
                // #14 C19 下行断流时 Mac 可能仍收到心跳。用旧会话通知它释放占用，
                // 发送失败或超时仍由本机关闭传输，下一次连接重新认证。
                await finish(.reconnecting)
                return
            }
            health.snapshot = metrics.sample(at: .now)
            if let kind = health.overdueChange(constrained: socket.connection.currentPath?.isConstrained == true,
                                               nowMicros: DesktopInput.monotonicMicros) {
                let quality = qualityRequest(kind)
                do { try send([quality]) } catch {
                    socket.close()
                    return
                }
                let snapshot = health
                Task { @MainActor in control(quality, snapshot) }
            }
            let interval = health
            health.loopWait = LoopWait()
            // 心跳和按键共享加密序号，但心跳不经过界面队列，也不等上次写入回调。
            let events = action.periodicEvents
            for event in events where event.t == "ping" { if let t0 = event.t0 { health.pinged(at: t0) } }
            do { try send(events) } catch {
                socket.close()
                return
            }
            #if DEBUG && os(iOS)
            let now = ContinuousClock.now
            if sampling?.due(at: now) == true { recordResources("sample", at: now) }
            if let sender, sender.pings.isMultiple(of: 15) || sender.pings - health.pongs == 3 {
                LinkTrace.shared.record("uplink \(uplinkStats)")
            }
            #endif
            Task { @MainActor in
                for event in events { control(event, interval) }
            }
        }
    }

    func stream(options: StreamOptions, control: @escaping @MainActor @Sendable (DesktopInput, StreamHealth) -> Void,
                sound: @MainActor @Sendable (DesktopSound) -> Void,
                updateApps: @MainActor @Sendable (DesktopAppReply) -> Void,
                updateDisplay: @MainActor @Sendable (HostMessage) -> Void,
                firstVideo: @MainActor @Sendable (ContinuousClock.Instant) -> Void,
                render: @MainActor @Sendable (VideoFrame) throws -> Bool) async throws {
        guard authorized else { throw LinkError.rejected }
        for command in try options.packets(version: noise.negotiated) { try await write(command) }
        guard let cipher = tx else { throw LinkError.closed }
        tx = nil
        sender = StreamSender(cipher: cipher) { [socket] in socket.submit($0, completion: $1) }
        health = StreamHealth(now: .now)
        metrics = DesktopMetrics(startedAt: .now, sessionID: noise.diagnosticID)
        #if DEBUG && os(iOS)
        let start = ContinuousClock.now
        sampling = StreamSampling(start: start)
        enqueued = 0
        recordResources("start", at: start)
        defer {
            recordResources("end", at: .now)
            sampling = nil
        }
        #endif
        let monitor = Task { await watch(control) }
        defer { monitor.cancel(); micTimeout?.cancel(); micDemand?.finish(); sender = nil }
        var awaitingVideo = true
        var decoder = DesktopVideo()
        let json = JSONDecoder()
        while !Task.isCancelled {
            let packet = try await next()
            health.lastReceived = .now
            if packet.first == SoundOpusPacket.type {
                // 解码在接收循环内完成，每包约 20 ms 音频，解码耗时远小于包间隔。
                if let opus = SoundOpusPacket(packet: packet) {
                    if soundDecoder?.id != opus.id { soundDecoder = try? SoundOpusDecoder(id: opus.id) }
                    if let block = try? soundDecoder?.decode(opus, wireBytes: packet.count) {
                        let waited = DesktopInput.monotonicMicros
                        await sound(block)
                        health.loopWait.sound(DesktopInput.monotonicMicros - waited)
                    }
                }
                continue
            }
            if packet.first == DesktopSound.type {
                if let block = DesktopSound(packet: packet) {
                    let waited = DesktopInput.monotonicMicros
                    await sound(block)
                    health.loopWait.sound(DesktopInput.monotonicMicros - waited)
                }
                continue
            }
            if packet.first == 0x10 {
                guard let record = try? json.decode(DesktopUpdate.self, from: packet.dropFirst()) else { continue }
                let message = HostMessage(record)
                if let error = message.terminalError { throw error }
                switch message {
                case .endedAtMac, .captureDenied, .bye: break
                case .viewerResumed(let id):
                    guard let pausedViewerID, id == pausedViewerID else { continue }
                    self.pausedViewerID = nil
                    awaitingVideo = true
                    health.resume(at: .now)
                    decoder.requireKeyframe()
                    await updateDisplay(message)
                case .microphone(let id, let state):
                    micReply(requestID: id, state: state, dictation: false)
                case .dictation(let id, let state):
                    micReply(requestID: id, state: state, dictation: true)
                case .app(let reply):
                    await updateApps(reply)
                case .displayChanged(let catalog):
                    guard DisplayCatalog.decode(catalog) != nil else { throw LinkError.missingVideo }
                    awaitingVideo = true
                    decoder = DesktopVideo()
                    health.resetVideo()
                    await updateDisplay(message)
                case .videoSettings(let settings):
                    if let depth = settings.depth { health.adoptHostDepth(depth) }
                    await updateDisplay(message)
                case .codexUsage, .displayList, .sound, .caret, .textFocus, .selection, .windowRegion, .videoSource, .textReceipt,
                     .cursor, .screens, .navigation, .capabilities:
                    await updateDisplay(message)
                case .pong(let pong):
                    if let t0 = pong.sentAt {
                        let previous = health.pongs
                        let now = DesktopInput.monotonicMicros
                        health.pong(t0, nowMicros: now)
                        if previous != health.pongs {
                            metrics.recordHeartbeat(roundTrip: .microseconds(now - t0), at: .now,
                                                    captureFPS: pong.captureFPS, encodeFPS: pong.encodeFPS,
                                                    captureState: pong.captureState.flatMap(DesktopCaptureState.init(rawValue:)))
                            await updateDisplay(message)
                        }
                        if previous != health.pongs,
                           let kind = health.qualityChange(constrained: socket.connection.currentPath?.isConstrained == true, pong: pong) {
                            let quality = qualityRequest(kind)
                            try send([quality])
                            await control(quality, health)
                        }
                    }
                case .unknown:
                    // 本版本不认识的消息交给界面层决定，产品界面忽略，测试探针借此接收协议以外的记录。
                    await updateDisplay(message)
                }
                continue
            }
            guard pausedViewerID == nil else { continue }
            if packet.first == 1, packet.count > 18 {
                health.video(packet, received: DesktopInput.monotonicMicros)
                if awaitingVideo {
                    awaitingVideo = false
                    await firstVideo(health.lastReceived)
                }
                metrics.recordEncodedVideo(bytes: packet.count - 18)
            }
            if let frame = try decoder.consume(packet) {
                let waited = DesktopInput.monotonicMicros
                let shown = try await render(frame)
                health.loopWait.render(DesktopInput.monotonicMicros - waited)
                if shown {
                    metrics.recordEnqueuedFrame()
                    #if DEBUG && os(iOS)
                    enqueued += 1
                    sampling?.lastFrame = .now
                    #endif
                    health.recovered()
                } else {
                    decoder.requireKeyframe()
                    health.needsKeyframe(at: .now)
                    if health.action(at: .now) == .keyframe {
                        let request = ViewerMessage.keyframe.record
                        try send([request])
                        await control(request, health)
                    }
                }
            } else if packet.first == 1 {
                health.needsKeyframe(at: .now)
            }
        }
        throw CancellationError()
    }

    #else
    func beginDesktop(_ hello: DesktopInput) throws {
        guard authorized, let cipher = tx, hello.v == noise.negotiated else { throw LinkError.rejected }
        tx = nil
        sender = StreamSender(cipher: cipher) { [socket] in socket.submit($0, completion: $1) }
        try send([hello])
    }

    func send(_ events: [DesktopInput]) throws {
        guard sender != nil else { throw LinkError.closed }
        try sender?.send(events) { [socket] error in
            if error != nil { socket.close() }
        }
    }

    func receiveDesktop() async throws -> Data {
        guard authorized else { throw LinkError.rejected }
        return try await next()
    }

    func decodeSound(_ packet: Data) throws -> DesktopSound? {
        if let opus = SoundOpusPacket(packet: packet) {
            if soundDecoder?.id != opus.id { soundDecoder = try SoundOpusDecoder(id: opus.id) }
            return try soundDecoder?.decode(opus, wireBytes: packet.count)
        }
        return DesktopSound(packet: packet)
    }
    #endif
}
