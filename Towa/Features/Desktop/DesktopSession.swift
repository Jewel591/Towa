import CryptoKit
import Foundation
import Security
import Network
import CoreGraphics

nonisolated struct HostBinding {
    let account: String
    let credentials: Data
    let legacyAccount: String?
    var viewerKey: NoiseXX.Key {
        get throws { try NoiseXX.Key(rawRepresentation: credentials.prefix(32)) }
    }

    var viewerID: String {
        get throws { try ViewerIdentifier.shortID(publicKey: viewerKey.publicKey.rawRepresentation) }
    }

    var peer: Data { Data(credentials.suffix(32)) }
    var draftID: String { "\0towa.peer." + peer.base64EncodedString() }
    var fingerprint: Data { Data(SHA256.hash(data: peer)) }
    var archivedName: String { account + " · " + fingerprint.prefix(5).map { String(format: "%02x", $0) }.joined() }

    static func resolve(peer: Data, exact: Self?, repairing: Bool = false,
                        lookup: (Data) throws -> Self?) throws -> Self? {
        if let exact {
            if exact.peer == peer { return exact }
            guard repairing else { throw LinkError.identityChanged }
        }
        return try lookup(peer)
    }
}

nonisolated struct HostIdentity {
    let account: String
    var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "org.towa.community.Host.v1", kSecAttrAccount as String: account]
    }

    /// 仅在打开某台 Mac 的详情时读取它的配对。密钥不进入界面模型。
    @concurrent static func viewerID(for host: String) async throws -> String? {
        try Self(account: host).binding()?.viewerID
    }

    func load() throws -> Data? { try binding()?.credentials }

    func binding() throws -> HostBinding? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecReturnAttributes as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let row = item as? [String: Any],
              let data = row[kSecValueData as String] as? Data, data.count == 64 else { throw LinkError.pairingRead }
        // 旧版凭据没有标记，唯一可信的旧草稿索引是该凭据当时的账户名。
        let legacy: String?
        if let metadata = row[kSecAttrGeneric as String] as? Data {
            legacy = metadata.count > 1 ? String(data: metadata.dropFirst(), encoding: .utf8) : nil
        } else { legacy = account }
        return HostBinding(account: account, credentials: data, legacyAccount: legacy)
    }

    /// 先查属性，再逐项读取凭据。密码项不支持同时请求全部匹配项和密码数据。
    static func previousBinding(peer: Data) throws -> HostBinding? {
        for item in try accounts() {
            if let binding = try Self(account: item.host).binding(), binding.peer == peer { return binding }
        }
        return nil
    }

    func save(_ bytes: Data) throws {
        var q = query
        q[kSecValueData as String] = bytes
        q[kSecAttrComment as String] = Data(bytes.suffix(32)).base64EncodedString()
        q[kSecAttrGeneric as String] = Data([1])
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw LinkError.pairingWrite }
    }

    static func rename(_ binding: HostBinding, to name: String) throws {
        let old = Self(account: binding.account)
        guard try old.load() == binding.credentials else { throw LinkError.identityChanged }
        let changes: [String: Any] = [
            kSecAttrAccount as String: name,
            kSecAttrComment as String: binding.peer.base64EncodedString(),
            kSecAttrGeneric as String: Data([1]) + Data((binding.legacyAccount ?? "").utf8)
        ]
        guard SecItemUpdate(old.query as CFDictionary, changes as CFDictionary) == errSecSuccess else { throw LinkError.pairingWrite }
    }

    /// 删除这台 Mac 的配对身份。只在用户主动忘记这台 Mac 时调用，之后再连接会重新走配对码流程。
    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw LinkError.rejected }
    }
}

nonisolated struct DesktopUpdate: Decodable, Sendable {
    let t: String
    let kind: String?
    let mirrored: Bool?
    let t0: Int?
    var encodeMS, writeMS, replaced: Int?
    let x, y, hx, hy: Double?
    let visible: Bool?
    let img: Data?
    let msg: String?
    let code: Int?
    var w, h: Double?
    var fps, kbps: Int?
    /// videoSettings 中新版主机的降档级数。
    var depth: Int?
    var captureFPS, encodeFPS: Double?
    var captureState: String?

    var terminalError: LinkError? {
        switch t {
        case "endedAtMac":
            switch kind {
            case "sharingStopped": .sharingStopped
            case "accessRevoked": .accessRevoked
            default: .endedAtMac
            }
        case "captureDenied": .captureDenied
        case "bye": .rejected
        default: nil
        }
    }

    var windowRegion: CGRect? {
        guard t == "windowRegion", kind == "active", let x, let y, let w, let h,
              w > 0, h > 0, x >= 0, y >= 0, x + w <= 1.000001, y + h <= 1.000001 else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

nonisolated enum DisplayMode: Equatable, Sendable {
    case unknown, extended, mirrored, exclusive

    init(_ update: DesktopUpdate) {
        guard update.t == "screens" else { self = .unknown; return }
        switch update.kind {
        case "only": self = .exclusive
        case "beside":
            if let mirrored = update.mirrored { self = mirrored ? .mirrored : .extended }
            else { self = .unknown }
        default: self = .unknown
        }
    }

    var canBringWindows: Bool { self == .extended }
}

actor DesktopSession: MicrophoneLink {
    private var micID: Int?
    private var micDemand: AsyncStream<Bool>.Continuation?
    private var micTimeout: Task<Void, Never>?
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
    private var noise = NoiseXX()
    private let identity = NoiseXX.Key()
    private var tx: WireCipher?
    private var rx: WireCipher?
    private var pairing: ViewerPairing?
    private var authorized = false

    private let resources: @Sendable () -> ProcessResources

    init(host: String, direct: DirectTarget? = nil, repairing: Bool = false, resources: @escaping @Sendable () -> ProcessResources) {
        self.resources = resources
        self.repairing = repairing && direct == nil
        self.direct = direct
        self.host = host
        store = HostIdentity(account: host)
        socket = DesktopSocket(direct?.address.endpoint ?? .service(name: host, type: "_towa._tcp", domain: "local.", interface: nil))
    }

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
        #if DEBUG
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
        #if DEBUG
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
        #if DEBUG
        LinkTrace.shared.record("pairing shareSent")
        #endif
    }

    func finishPairing() async throws {
        guard let pairing else { throw LinkError.closed }
        defer { self.pairing = nil }
        let packet = try await pairing.proof { try await self.auth() }
        try await write(Data([0x31]) + JSONEncoder().encode(packet))
        #if DEBUG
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
        #if DEBUG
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
        try send([DesktopInput(t: "mic", kind: purpose == .forward ? nil : purpose.rawValue, down: true, t0: id)])
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        micID = id
        micDemand = continuation
        micTimeout = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if self.micID == id { continuation.finish() }
        }
        return stream
    }

    private func micReply(_ update: DesktopUpdate) {
        guard let micID, update.t0 == micID else { return }
        micTimeout?.cancel()
        if update.t == "dictation" {
            if update.kind != "started" { micDemand?.finish() }
        } else if update.kind == "on" || update.kind == "waiting" {
            micDemand?.yield(update.kind == "on")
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
        try? sender?.send([DesktopInput(t: "mic", down: false, t0: id)]) { [weak self] error in
            Task { await self?.completed(error, ping: false) }
        }
    }

    private func completed(_ error: NWError?, ping: Bool) {
        if let error {
            #if DEBUG
            LinkTrace.shared.record("uplink error \(error.errorCode)")
            #endif
            socket.close()
            return
        }
        completedWrites += 1
        if ping { completedPings += 1 }
    }

    #if DEBUG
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
                #if DEBUG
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
            #if DEBUG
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
                updateDisplay: @MainActor @Sendable (DesktopUpdate) -> Void,
                firstVideo: @MainActor @Sendable (ContinuousClock.Instant) -> Void,
                render: @MainActor @Sendable (VideoFrame) throws -> Bool) async throws {
        guard authorized else { throw LinkError.rejected }
        for command in try options.packets(version: noise.negotiated) { try await write(command) }
        guard let cipher = tx else { throw LinkError.closed }
        tx = nil
        sender = StreamSender(cipher: cipher, submit: socket.submit)
        health = StreamHealth(now: .now)
        metrics = DesktopMetrics(startedAt: .now, sessionID: noise.diagnosticID)
        #if DEBUG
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
                guard let update = try? json.decode(DesktopUpdate.self, from: packet.dropFirst()) else { continue }
                if let error = update.terminalError { throw error }
                switch update.t {
                case "viewerResumed":
                    guard let pausedViewerID, update.t0 == pausedViewerID else { continue }
                    self.pausedViewerID = nil
                    awaitingVideo = true
                    health.resume(at: .now)
                    decoder.requireKeyframe()
                    await updateDisplay(update)
                case "mic", "dictation":
                    micReply(update)
                case "apps", "appWindows":
                    if let reply = DesktopAppReply(update) { await updateApps(reply) }
                case "displayChanged":
                    guard DisplayCatalog.decode(update.msg) != nil else { throw LinkError.missingVideo }
                    awaitingVideo = true
                    decoder = DesktopVideo()
                    health.resetVideo()
                    await updateDisplay(update)
                case "videoSettings":
                    if let depth = update.depth { health.adoptHostDepth(depth) }
                    await updateDisplay(update)
                case "codexUsage", "displayList", "sound", "caret", "selection", "windowRegion", "textReceipt", "cursor", "cursorImage", "screens", "navigation", "capabilities": await updateDisplay(update)
                case "pong":
                    if let t0 = update.t0 {
                        let previous = health.pongs
                        let now = DesktopInput.monotonicMicros
                        health.pong(t0, nowMicros: now)
                        if previous != health.pongs {
                            metrics.recordHeartbeat(roundTrip: .microseconds(now - t0), at: .now,
                                                    captureFPS: update.captureFPS, encodeFPS: update.encodeFPS,
                                                    captureState: update.captureState.flatMap(DesktopCaptureState.init(rawValue:)))
                            await updateDisplay(update)
                        }
                        if previous != health.pongs,
                           let kind = health.qualityChange(constrained: socket.connection.currentPath?.isConstrained == true, pong: update) {
                            let quality = qualityRequest(kind)
                            try send([quality])
                            await control(quality, health)
                        }
                    }
                default: break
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
                    #if DEBUG
                    enqueued += 1
                    sampling?.lastFrame = .now
                    #endif
                    health.recovered()
                } else {
                    decoder.requireKeyframe()
                    health.needsKeyframe(at: .now)
                    if health.action(at: .now) == .keyframe {
                        let request = DesktopInput(t: "keyframe")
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
}
