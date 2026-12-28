import Foundation
import CryptoKit
import Network
import Security

struct HostCredentials: Codable {
    var secret: Data
    var viewers: Set<Data> = []
    // Optional for existing keychain entries. Only viewers grants access.
    var details: [Data: ViewerDetails]?

    struct ViewerDetails: Codable, Equatable {
        var model: String?
        /// 机型代号，如 iPhone18,2。设备用新版连接过一次后才有。
        var identifier: String?
        var pairedAt: Date?
        var lastSeen: Date?
    }

    func label(for key: Data) -> String {
        let suffix = ViewerIdentifier.shortID(publicKey: key)
        return [details?[key]?.model, suffix].compactMap { $0 }.joined(separator: " · ")
    }

    mutating func trust(_ key: Data, at date: Date) {
        viewers.insert(key)
        if details == nil { details = [:] }
        details?[key] = ViewerDetails(pairedAt: date)
    }

    mutating func connected(_ key: Data, model: String?, identifier: String? = nil, at date: Date) throws {
        guard viewers.contains(key) else { throw LinkError.rejected }
        var detail = details?[key] ?? ViewerDetails()
        if model == "iPhone" || model == "iPad" || model == "Mac" { detail.model = model }
        if let identifier = DeviceModel.valid(identifier) { detail.identifier = identifier }
        detail.lastSeen = date
        if details == nil { details = [:] }
        details?[key] = detail
    }

    mutating func revoke(_ key: Data) {
        viewers.remove(key)
        details?[key] = nil
    }
}

struct CredentialStore {
    let load: () throws -> HostCredentials
    let save: (HostCredentials) throws -> Void

    static func keychain(service: String = "org.towa.community.Mac") -> Self {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "host-v1",
            kSecAttrSynchronizable as String: false]
        return Self(load: {
            var item: CFTypeRef?
            var read = query
            read[kSecReturnData as String] = true
            let status = SecItemCopyMatching(read as CFDictionary, &item)
            if status == errSecItemNotFound {
                let value = HostCredentials(secret: NoiseXX.Key().rawRepresentation)
                var create = query
                create[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                create[kSecValueData as String] = try JSONEncoder().encode(value)
                guard SecItemAdd(create as CFDictionary, nil) == errSecSuccess else { throw LinkError.rejected }
                return value
            }
            guard status == errSecSuccess, let data = item as? Data else { throw LinkError.rejected }
            return try JSONDecoder().decode(HostCredentials.self, from: data)
        }, save: { value in
            let fields = [kSecValueData as String: try JSONEncoder().encode(value)]
            guard SecItemUpdate(query as CFDictionary, fields as CFDictionary) == errSecSuccess else { throw LinkError.rejected }
        })
    }
}

/// 认证后的发送计数器只由本队列访问。控制、音频、画面和最后的结束通知按同一次序封装。
private final class HostWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Towa.host.writer", qos: .userInteractive)
    private var cipher: WireCipher

    init(_ cipher: WireCipher) { self.cipher = cipher }

    func enqueue(_ data: [Data], submit: @escaping @Sendable (Data?) -> Void) {
        queue.async { [self] in
            do { submit(DesktopSocket.framed(try data.map { try cipher.seal($0) })) }
            catch { submit(nil) }
        }
    }
}

@MainActor final class HostLink {
    let socket: DesktopSocket
    private(set) var finalWrite: Task<Void, Never>?
    private var tx: WireCipher?
    private var writer: HostWriter?
    private var rx: WireCipher?
    private(set) var viewer: Data?
    private(set) var version = DesktopVersions.original.maximum
    private(set) var sessionID = ""
    private(set) var authorized = false
    private let clock: @Sendable () -> ContinuousClock.Instant
    private(set) var uplink = UplinkActivity()

    func pollUplink(at now: ContinuousClock.Instant, paused: Bool) -> UplinkActivity.Action {
        uplink.poll(at: now, paused: paused)
    }
    private var deadline: Task<Void, Never>?
    private var closed = false
    var lifetime = LinkLifetime()
    private(set) var submittedBytes = 0
    private(set) var receivedBytes = 0

    init(socket: DesktopSocket, clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.socket = socket
        self.clock = clock
    }

    // 先封闭输入与后续写入，再让最后一个加密通知排空。未认证的连接只接收配对结果。
    func close(reason: LinkLifetime.Reason = .transportClosed) {
        guard !closed else { return }
        lifetime.finish(reason)
        closed = true
        let wasAuthorized = authorized
        authorized = false
        deadline?.cancel()
        do {
            let message: Data
            if wasAuthorized, let notice = reason.notice {
                message = try notice.packet()
            } else if !wasAuthorized, lifetime.stage == .pairing, reason.endsAtMac || reason == .pairingTimeout {
                let type = reason.endsAtMac ? "pairingCancelled" : "pairingExpired"
                message = try Data([0x31]) + JSONEncoder().encode(AuthPacket(t: type))
            } else {
                socket.close()
                return
            }
            if let writer {
                finalWrite = Task { [socket] in
                    let packet = await withCheckedContinuation { continuation in
                        writer.enqueue([message]) { continuation.resume(returning: $0) }
                    }
                    guard let packet else { socket.close(); return }
                    await Self.finish(packet, on: socket)
                }
                return
            }
            guard let sealed = try tx?.seal(message) else { socket.close(); return }
            finalWrite = Task { [socket] in
                await Self.finish(DesktopSocket.framed([sealed]), on: socket)
            }
        } catch { socket.close() }
    }

    // contentProcessed 只代表本地已处理。只关闭写侧，让手机读完结束原因后主动关闭。
    // 读侧只丢弃尚在途的数据，不再解密或执行输入。离线手机最多占用两秒。
    private static func finish(_ packet: Data, on socket: DesktopSocket) async {
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            socket.close()
        }
        defer { deadline.cancel(); socket.close() }
        let connection = socket.connection
        let sent = await withCheckedContinuation { done in
            connection.send(content: packet, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { done.resume(returning: $0 == nil) })
        }
        guard sent else { return }
        while true {
            let ended = await withCheckedContinuation { done in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, complete, error in
                    done.resume(returning: complete || error != nil)
                }
            }
            if ended { return }
        }
    }

    private func expire(after seconds: Int, reason: LinkLifetime.Reason) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.close(reason: reason)
        }
    }

    private func auth(_ packet: AuthPacket) async throws {
        let bytes = try JSONEncoder().encode(packet)
        guard !closed, let sealed = try tx?.seal(Data([0x31]) + bytes) else { throw LinkError.closed }
        try await socket.send(sealed)
    }

    private func readAuth(_ type: String) async throws -> AuthPacket {
        let record = try await socket.receive(limit: 2048)
        guard !closed, let bytes = try rx?.open(record), bytes.first == 0x31 else { throw LinkError.rejected }
        let packet = try JSONDecoder().decode(AuthPacket.self, from: bytes.dropFirst())
        guard packet.t == type else { throw LinkError.rejected }
        return packet
    }

    func readCredentials(_ store: CredentialStore) throws -> HostCredentials {
        do { return try store.load() }
        catch {
            lifetime.finish(.credentialReadFailed)
            throw error
        }
    }

    enum PairingStep: String {
        case requested, shareReceived, challengeSent, proofReceived, proofRejected, proofVerified, saved
    }

    func authenticate(store: CredentialStore, code: () -> String, now: () -> Date,
                      mayResume: ((Data) -> Bool)? = nil, progress: (PairingStep) -> Void = { _ in },
                      show: (String?) -> Void) async throws {
        expire(after: 8, reason: .handshakeTimeout)
        let credentials = try readCredentials(store)
        var handshake = NoiseXX(versions: MacDesktop.hostVersions)
        let first = try await socket.receive(limit: 34)
        try await socket.send(handshake.answer(first, identity: .init(rawRepresentation: credentials.secret)))
        let third = try await socket.receive(limit: 4096)
        let (send, receive, knows) = try handshake.accept(third)
        guard !closed else { throw LinkError.closed }
        tx = send
        rx = receive
        sessionID = handshake.diagnosticID
        if let mayResume {
            // 占用信息仅发给已证明身份、当前仍有授权的设备，不暴露使用者信息。
            guard knows, credentials.viewers.contains(handshake.peer),
                  try readCredentials(store).viewers.contains(handshake.peer) else { throw LinkError.rejected }
            guard mayResume(handshake.peer) else {
                try await auth(AuthPacket(t: "busy"))
                throw LinkError.hostBusy
            }
        }
        version = handshake.negotiated
        viewer = handshake.peer
        if !knows || !credentials.viewers.contains(handshake.peer) {
            lifetime.stage = .pairing
            expire(after: 120, reason: .pairingTimeout)
            let pin = code()
            show(pin)
            defer { show(nil) }
            let exchange = try Pairing(code: pin, hash: handshake.hash, attempt: 1)
            try await auth(AuthPacket(t: "pair", n: 1))
            progress(.requested)
            guard let viewer = try await readAuth("pair1").y else { throw LinkError.rejected }
            progress(.shareReceived)
            let (tag, key) = try exchange.challenge(viewer: viewer)
            try await auth(AuthPacket(t: "pair2", y: exchange.share, tag: tag))
            progress(.challengeSent)
            let reply = try await readAuth("pair3")
            guard !closed else { throw LinkError.closed }
            progress(.proofReceived)
            guard let proof = reply.tag, Pairing.confirm(proof, key: key) else {
                progress(.proofRejected)
                throw LinkError.wrongCode
            }
            progress(.proofVerified)
            // Pairing can take two minutes. Preserve other revocations made while waiting.
            var latest: HostCredentials
            do { latest = try readCredentials(store) }
            catch {
                try? await auth(AuthPacket(t: "storageFailed"))
                throw error
            }
            guard latest.secret == credentials.secret else { throw LinkError.identityChanged }
            latest.trust(handshake.peer, at: now())
            do {
                try store.save(latest)
                progress(.saved)
            } catch {
                lifetime.finish(.credentialWriteFailed)
                try? await auth(AuthPacket(t: "storageFailed"))
                throw error
            }
        }
        try await auth(AuthPacket(t: "ok"))
        guard !closed else { throw LinkError.closed }
        deadline?.cancel()
        guard let tx else { throw LinkError.closed }
        writer = HostWriter(tx)
        self.tx = nil
        authorized = true
        uplink.received(.authenticated, at: clock())
    }

    enum Incoming {
        case control(DesktopInput)
        case microphone(MicPacket)
    }

    func receive() async throws -> DesktopInput {
        guard case .control(let input) = try await nextRecord() else { throw LinkError.malformed }
        return input
    }

    func nextRecord() async throws -> Incoming {
        guard authorized else { throw LinkError.rejected }
        let bytes = try await socket.receive(limit: 1_048_576)
        guard authorized, let clear = try rx?.open(bytes) else { throw LinkError.malformed }
        receivedBytes += 4 + bytes.count
        if let mic = MicPacket.parse(clear) {
            uplink.received(.microphone, at: clock())
            return .microphone(mic)
        }
        guard clear.first == 0x10 else { throw LinkError.malformed }
        let event = try JSONDecoder().decode(DesktopInput.self, from: clear.dropFirst())
        uplink.received(event.t == "ping" ? .heartbeat : .control, at: clock())
        if event.t == "bye" {
            switch event.kind.flatMap(ViewerExit.init(rawValue:)) {
            case .background: lifetime.finish(.viewerBackground)
            case .disappeared: lifetime.finish(.viewerDisappeared)
            case .videoSettings: lifetime.finish(.videoSettingsChanged)
            case .reconnecting: lifetime.finish(.viewerReconnecting)
            case .user, nil: lifetime.finish(.viewerEnded)
            }
        }
        return .control(event)
    }

    /// `timing` 在本机网络栈确认后回报提交套接字与完成的时刻，供拆分 delivery。
    func publish(_ data: [Data], timing: (@Sendable (_ submitted: ContinuousClock.Instant, _ completed: ContinuousClock.Instant) -> Void)? = nil,
                 completion: @escaping @Sendable () -> Void = {}) {
        guard authorized, let writer else { completion(); return }
        // 每条记录包含四字节长度与十六字节认证标签。
        submittedBytes += data.reduce(0) { $0 + $1.count + 20 }
        writer.enqueue(data) { [weak self, clock, socket] packet in
            guard let packet else {
                completion()
                Task { @MainActor in self?.close(reason: .writeFailed) }
                return
            }
            let submitted = timing == nil ? nil : clock()
            socket.submit(packet) { [weak self] error in
                if let timing, let submitted { timing(submitted, clock()) }
                completion()
                if error != nil { Task { @MainActor in self?.close(reason: .writeFailed) } }
            }
        }
    }

    /// 缩略图逐张等待传输完成，避免慢链路上排队挤占桌面和输入。
    func sendPreview(_ message: HostMessage) async {
        guard let packet = try? message.packet() else { return }
        await withCheckedContinuation { continuation in
            publish([packet], completion: { continuation.resume() })
        }
    }

    func control(_ message: HostMessage) { control(record: message.record) }

    /// 测试探针另带协议以外的字段时直接发送记录。
    func control(record: some Encodable) {
        guard let body = try? JSONEncoder().encode(record) else { return }
        publish([Data([0x10]) + body])
    }
}
