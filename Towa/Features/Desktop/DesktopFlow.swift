import Foundation
import Network

/// 整个 App 进程只共享一次启动连接机会，新窗口沿用原有截止时间。
@MainActor final class DesktopLaunchConnection {
    private let now: () -> ContinuousClock.Instant
    private let deadline: ContinuousClock.Instant
    private var pending = true

    init(now: @escaping () -> ContinuousClock.Instant) {
        self.now = now
        deadline = now() + .seconds(5)
    }

    func target(last: String, online: [String], enabled: Bool) -> String? {
        guard pending, enabled, now() < deadline, !last.isEmpty, online.contains(last) else { return nil }
        return last
    }

    func didStartConnection() {
        pending = false
    }
}

// 只合并尚未发出的同类连续动作。按键、点击和松手都是不可越过的边界。
nonisolated struct PendingInput {
    static func accepts(_ events: [DesktopInput], typing: Bool) -> Bool {
        // 独立的抬键结束既有操作。整个快捷键批次必须一起通过或一起拦截。
        typing || !events.contains {
            switch $0.t {
            case "key": $0.down != false
            case "appShortcut", "macShortcut": true
            case "caret": $0.kind != "end"
            default: false
            }
        }
    }

    private(set) var events: [DesktopInput] = []

    // 返回值只在队列从空变为非空时为真。同一轮触控只需一次唤醒。
    @discardableResult
    mutating func append(_ batch: [DesktopInput]) -> Bool {
        let wasEmpty = events.isEmpty
        for var event in batch {
            if let previous = events.last, event.generation == previous.generation, event.t == previous.t, event.kind == previous.kind {
                if event.t == "pointer", event.kind == "move" || event.kind == "drag",
                   event.button == previous.button {
                    events.removeLast()
                } else if event.t == "scroll", previous.x == event.x, previous.y == event.y {
                    event.dx = (previous.dx ?? 0) + (event.dx ?? 0)
                    event.dy = (previous.dy ?? 0) + (event.dy ?? 0)
                    events.removeLast()
                }
            }
            events.append(event)
        }
        return wasEmpty && !events.isEmpty
    }

    mutating func take() -> [DesktopInput] {
        defer { events = [] }
        return events
    }
}

final class InputChannel {
    var generation: Int?
    private(set) var cursorSequence = 0
    private var pending = PendingInput()
    private var pausedID: Int?

    func pictureResumed(id: Int) {
        if id == pausedID { pausedID = nil }
    }

    private let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    /// 新画面的进度只携带诊断，不能提前切换交互使用的显示器序号。
    func reportPicture(_ timing: PictureTiming, generation: Int) {
        let event = DesktopInput(t: "pictureProgress", generation: generation, picture: timing)
        if pending.append([event]) { signal.continuation.yield(()) }
    }

    func submit(_ events: [DesktopInput]) {
        if let event = events.first, event.t == "viewerActive" {
            if event.down == false { pausedID = event.t0 }
            else if pausedID != event.t0 { return }
        } else if pausedID != nil { return }
        let tagged = events.map { event in
            var copy = event
            copy.generation = generation
            if event.t == "pointer" || event.t == "cursorSync" {
                cursorSequence += 1
                copy.t0 = cursorSequence
            }
            return copy
        }
        if pending.append(tagged) { signal.continuation.yield(()) }
    }

    func drain(send: ([DesktopInput]) async throws -> Void) async throws {
        for await _ in signal.stream {
            try Task.checkCancellation()
            try await send(pending.take())
        }
    }
}

nonisolated struct ReconnectPolicy {
    // 同一轮自动重试沿用首个已认证连接的标识，手动连接重建策略。
    private(set) var layoutID: String?

    mutating func authenticated(_ id: String) {
        if attempts == 0 || layoutID == nil { layoutID = id }
    }

    private(set) var attempts = 0
    private var started: ContinuousClock.Instant?

    var hasSession: Bool { started != nil || attempts > 0 }

    mutating func connected(at now: ContinuousClock.Instant) { started = now }

    mutating func retry(after error: Error, at now: ContinuousClock.Instant) -> Duration? {
        guard hasSession else { return nil }
        if let link = error as? LinkError {
            guard link == .closed || link == .missingVideo || link == .hostBusy else { return nil }
        } else if !(error is NWError) { return nil }
        if let started, now - started >= .seconds(15) { attempts = 0 }
        started = nil
        guard attempts < 4 else { return nil }
        defer { attempts += 1 }
        return [.milliseconds(300), .seconds(1), .seconds(2), .seconds(4)][attempts]
    }
}

/// 两端开机时间不同。以最近 30 个心跳区间的最小传输差作为基线，
/// 估算从 Mac 入队到手机收包的额外等待，无法据此推算绝对单程延迟。
nonisolated struct FrameAge {
    private var history: [Double?] = []
    private var minimum: Double?
    private var total = 0.0
    private var count = 0

    mutating func observe(_ packet: Data, received: Int) {
        guard packet.first == 1, packet.count > 18 else { return }
        let (queued, encoded) = packet.withUnsafeBytes { bytes in
            (UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 2, as: UInt64.self)),
             UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 10, as: UInt64.self)))
        }
        guard queued > 0, encoded >= queued else { return }
        let offset = Double(received) - Double(encoded)
        minimum = min(minimum ?? offset, offset)
        total += Double(received) - Double(queued)
        count += 1
    }

    mutating func sampleMS() -> Int? {
        if history.count == 30 { history.removeFirst() }
        history.append(minimum)
        defer { minimum = nil; count = 0; total = 0 }
        guard count > 0, let baseline = history.compactMap({ $0 }).min() else { return nil }
        return Int(max(0, (total / Double(count) - baseline) / 1000))
    }
}

nonisolated struct VideoLoad {
    var encodeMS = 0
    var writeMS = 0
    var replaced = 0
    var ageMS: Int?

    var congested: Bool {
        encodeMS >= 100 || writeMS >= 80 || (ageMS ?? 0) >= 150 || (replaced >= 3 && writeMS >= 40)
    }

    var healthy: Bool { encodeMS <= 65 && writeMS <= 35 && (ageMS ?? 0) <= 95 }

    var summary: String {
        "encodeMS=\(encodeMS) writeMS=\(writeMS) replaced=\(replaced) ageMS=\(ageMS ?? -1)"
    }
}

/// 接收循环交给主线程渲染或播放声音时等待的时长。每个心跳区间单独统计。
nonisolated struct LoopWait {
    private(set) var renderCount = 0, soundCount = 0
    private(set) var renderMaxUs = 0, soundMaxUs = 0
    private(set) var renderTotalUs = 0, soundTotalUs = 0

    mutating func render(_ micros: Int) {
        renderCount += 1
        renderTotalUs += micros
        renderMaxUs = max(renderMaxUs, micros)
    }

    mutating func sound(_ micros: Int) {
        soundCount += 1
        soundTotalUs += micros
        soundMaxUs = max(soundMaxUs, micros)
    }

    var summary: String {
        "renderWait n=\(renderCount) maxUs=\(renderMaxUs) totalUs=\(renderTotalUs) soundWait n=\(soundCount) maxUs=\(soundMaxUs) totalUs=\(soundTotalUs)"
    }
}

nonisolated struct StreamHealth {
    var snapshot = DesktopMetrics.Snapshot.empty
    var loopWait = LoopWait()
    var lastReceived: ContinuousClock.Instant
    private var lastReply: ContinuousClock.Instant
    private(set) var lastPong: Int?
    private var frameAge = FrameAge()
    private(set) var load = VideoLoad()
    private var slow = 0
    private var fast = 0
    /// 降档深度。新版主机在 videoSettings 回传自己的级数（一次大幅降档可含多级回升路径），
    /// 收到后以主机为准；旧版主机只区分降档与否，本地最多计五级。
    private(set) var depth = 0
    static let maxDepth = 5
    private var hostDepth = false
    /// 回升一级所需的连续健康区间。回升后二十个区间内再次降档，说明链路容不下上一档，下次回升等待加倍，最多 40。
    private(set) var recoveryIntervals = 10
    private var sinceFull: Int?
    private(set) var roundTripMS: Int?
    private(set) var pongs = 0
    private(set) var repairs = 0
    private var waitingSince: ContinuousClock.Instant?
    private var lastRequest: ContinuousClock.Instant?
    /// 尚未收到回复的心跳发送时刻，按发送顺序。
    private var unanswered: [Int] = []
    /// 本心跳区间已按回复评估过，本地时钟不再重复计数。
    private var evaluated = false

    init(now: ContinuousClock.Instant) {
        lastReceived = now
        lastReply = now
    }

    mutating func resume(at now: ContinuousClock.Instant) {
        lastReceived = now
        lastReply = now
        waitingSince = nil
        lastRequest = nil
        resetVideo()
    }

    mutating func resetVideo() {
        frameAge = FrameAge()
        load = VideoLoad()
        slow = 0
        fast = 0
    }

    mutating func pong(_ timestamp: Int, nowMicros: Int) {
        guard timestamp <= nowMicros, timestamp > 0, timestamp != lastPong else { return }
        roundTripMS = (nowMicros - timestamp) / 1000
        lastReply = lastReceived
        lastPong = timestamp
        pongs += 1
        unanswered.removeAll { $0 <= timestamp }
    }

    /// 质量请求附带最近一秒实收码率与估计帧龄。系统受限路径（低数据模式）下的降档标记 msg=constrained，
    /// 主机据此始终降一级，不按往返时延或桌面静止豁免。
    func request(_ kind: String, constrained: Bool) -> DesktopInput {
        var request = DesktopInput(t: "data", kind: kind, kbps: Int((snapshot.bitsPerSecond ?? 0) / 1000))
        request.age = load.ageMS
        if kind == "low" && constrained { request.msg = "constrained" }
        return request
    }

    mutating func adoptHostDepth(_ value: Int) {
        hostDepth = true
        depth = max(0, value)
    }

    mutating func pinged(at micros: Int) {
        unanswered.append(micros)
        if unanswered.count > 16 { unanswered.removeFirst() }
    }

    mutating func video(_ packet: Data, received: Int) {
        frameAge.observe(packet, received: received)
    }

    // 每个有效心跳只消费一次负载。受限网络上的快回复不计入恢复窗口。
    // 降档后仍持续拥塞就再降一级。积压正在消退（帧龄比上一区间下降两成以上）时不再加码，
    // 避免排空期间一路降到底。健康持续十个区间回升一级。
    mutating func qualityChange(constrained: Bool, pong: DesktopUpdate? = nil) -> String? {
        guard let ms = roundTripMS else { return nil }
        evaluated = true
        return evaluate(ms: ms, constrained: constrained, pong: pong)
    }

    /// 回复与视频走同一条下行。下行积压时回复迟到数秒，只按回复评估会让首次降档推迟到积压已达数秒之后
    /// （1 Mbps 实测首个回复 4.1 秒到达、往返 2.6 秒，首次降档 8.6 秒）。本地心跳时钟每秒调用一次：
    /// 本区间没有回复参与评估、且最早未回复的心跳已等待一整个区间时，以等待时长作为往返下限，
    /// 连同视频帧龄计一个区间。
    mutating func overdueChange(constrained: Bool, nowMicros: Int) -> String? {
        defer { evaluated = false }
        guard !evaluated, let oldest = unanswered.first, nowMicros - oldest >= 1_000_000 else { return nil }
        return evaluate(ms: (nowMicros - oldest) / 1000, constrained: constrained, pong: nil)
    }

    private mutating func evaluate(ms: Int, constrained: Bool, pong: DesktopUpdate?) -> String? {
        let previousAge = load.ageMS
        load = VideoLoad(encodeMS: pong?.encodeMS ?? 0, writeMS: pong?.writeMS ?? 0,
                         replaced: pong?.replaced ?? 0, ageMS: frameAge.sampleMS())
        let draining = depth > 0 && previousAge.map { previous in (load.ageMS ?? 0) * 5 < previous * 4 } == true
        slow = (ms >= 150 || load.congested) && !draining ? slow + 1 : 0
        fast = !constrained && ms <= 80 && load.healthy ? fast + 1 : 0
        sinceFull = sinceFull.map { $0 + 1 }
        if (hostDepth || depth < Self.maxDepth) && ((constrained && depth == 0) || slow >= 3) {
            depth += 1
            slow = 0
            fast = 0
            if let since = sinceFull, since <= 20 { recoveryIntervals = min(40, recoveryIntervals * 2) }
            sinceFull = nil
            return "low"
        }
        if depth > 0 && !constrained && fast >= recoveryIntervals {
            depth -= 1
            fast = 0
            slow = 0
            sinceFull = 0
            return "full"
        }
        return nil
    }

    mutating func needsKeyframe(at now: ContinuousClock.Instant) {
        if waitingSince == nil { waitingSince = now }
    }

    mutating func recovered() {
        waitingSince = nil
    }

    enum Action {
        case ping, keyframe, reconnect

        var periodicEvents: [DesktopInput] {
            switch self {
            case .reconnect: []
            case .ping: [.heartbeat()]
            case .keyframe: [.heartbeat(), DesktopInput(t: "keyframe")]
            }
        }
    }

    mutating func action(at now: ContinuousClock.Instant) -> Action {
        // #1 视频仍在到达时，上行可能已中断，不能用视频替代心跳回复。
        if now - lastReply >= .seconds(6) { return .reconnect }
        if now - lastReceived >= .seconds(6) { return .reconnect }
        if let waitingSince {
            if now - waitingSince >= .seconds(6) { return .reconnect }
            if lastRequest.map({ now - $0 >= .seconds(1) }) ?? true {
                repairs += 1
                lastRequest = now
                return .keyframe
            }
        }
        return .ping
    }
}

#if DEBUG
/// 每个浏览器和拨号尝试独立计时，重试或多窗口的异步回调按本地编号关联。
nonisolated struct NetworkAttempt: Sendable {
    let id: String
    let start: ContinuousClock.Instant

    init(id: String = String(UUID().uuidString.prefix(8)), start: ContinuousClock.Instant = .now) {
        self.id = id
        self.start = start
    }

    func line(_ stage: String, at now: ContinuousClock.Instant = .now) -> String {
        "network \(id) \(stage) elapsedMs=\(Int((now - start) / .milliseconds(1)))"
    }
}

nonisolated struct DialTrace: Sendable {
    let attempt = NetworkAttempt()

    func record(_ stage: String) {
        LinkTrace.shared.record(attempt.line(stage))
    }

    func observe(_ connection: NWConnection) {
        if case .service = connection.endpoint { record("dial bonjour") }
        else { record("dial direct") }
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .waiting(let error): record("waiting \(error.networkDiagnostic)")
            case .failed(let error): record("failed \(error.networkDiagnostic)")
            case .ready:
                record("ready")
                connection?.requestEstablishmentReport(queue: .global(qos: .utility)) { report in
                    guard let report else { record("establishment unavailable"); return }
                    let resolutions = report.resolutions.map { item -> String in
                        let source: String
                        switch item.source {
                        case .query: source = "query"
                        case .cache: source = "cache"
                        case .expiredCache: source = "expired"
                        @unknown default: source = "other"
                        }
                        return "\(source):\(Int(item.duration * 1000))"
                    }
                    let tcp = report.handshakes.filter { $0.definition == NWProtocolTCP.definition }
                    record(Self.report(duration: report.duration, resolutions: resolutions,
                                       tcp: tcp.map(\.handshakeDuration), retries: report.previousAttemptCount))
                }
            default: break
            }
        }
        connection.pathUpdateHandler = { path in
            let route = path.usesInterfaceType(.wifi) ? "wifi" : path.usesInterfaceType(.cellular) ? "cellular"
                : path.usesInterfaceType(.wiredEthernet) ? "wired" : path.usesInterfaceType(.loopback) ? "loopback" : "other"
            record("path \(route) satisfied=\(path.status == .satisfied) constrained=\(path.isConstrained)")
        }
        connection.viabilityUpdateHandler = { viable in record("viable=\(viable)") }
    }

    /// 解析和握手可以并行。系统没有提供的阶段不能推断为零耗时。
    static func report(duration: TimeInterval, resolutions: [String], tcp: [TimeInterval], retries: Int) -> String {
        let dns = resolutions.isEmpty ? "unknown" : resolutions.joined(separator: ",")
        let connects = tcp.isEmpty ? "unknown" : tcp.map { String(Int($0 * 1000)) }.joined(separator: ",")
        return "establishment totalMs=\(Int(duration * 1000)) resolutionMs=\(dns) tcpMs=\(connects) previous=\(retries)"
    }
}

// 仅记录受控状态和数值，串行落盘避免阻塞视频呈现。
nonisolated final class LinkTrace: Sendable {
    static let shared = LinkTrace()
    private let queue = DispatchQueue(label: "Towa.LinkTrace", qos: .utility)

    static func updated(_ previous: String, with line: String) -> String {
        // Keep the recent tail in full, plus lifecycle and periodic samples from earlier in the run.
        let existing = previous.split(separator: "\n")
        var milestones = 64, samples = 240, resources = 240, navigation = 64, network = 160
        let retained = existing.dropLast(79).reversed().filter { row in
            let parts = row.split(separator: " ", maxSplits: 3)
            guard parts.count >= 2 else { return false }
            switch parts[1] {
            case "resources":
                guard resources > 0 else { return false }
                resources -= 1
            case "seconds":
                guard samples > 0, parts.count > 2, let elapsed = Int(parts[2]),
                      elapsed.isMultiple(of: 30) else { return false }
                samples -= 1
            case "network":
                guard network > 0 else { return false }
                network -= 1
            case "navigation":
                guard navigation > 0, parts.count > 2, !parts[2].hasPrefix("items=") else { return false }
                navigation -= 1
            case "session", "pairing", "picture", "end", "suspended", "foreground", "watchdog",
                 "retry", "failed", "timeout", "ended", "quality":
                guard milestones > 0 else { return false }
                milestones -= 1
            default: return false
            }
            return true
        }
        var result = Array(retained.reversed())
        result.append(contentsOf: existing.suffix(79))
        result.append(line[...])
        return result.joined(separator: "\n")
    }

    func record(_ message: String) {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        queue.async {
            let current = URL.documentsDirectory.appending(path: "TowaStatus.txt")
            let history = URL.cachesDirectory.appending(path: "TowaLinkTrace.txt")
            let previous = (try? String(contentsOf: history, encoding: .utf8)) ?? ""
            let next = Self.updated(previous, with: "\(stamp) \(message)")
            try? next.write(to: history, atomically: true, encoding: .utf8)
            try? message.write(to: current, atomically: true, encoding: .utf8)
        }
    }
}
#endif

// 会话与输入框共享的提示词状态。
nonisolated struct PromptDraft: Equatable {
    var text = ""
    private(set) var pending: String?
    private(set) var recent: String?
    private(set) var needsReview = false
    private(set) var awaitingResponse = false
    private var sequence = 0
    private(set) var receiptID: Int?

    var record: DraftRecord {
        DraftRecord(text: text, uncertain: pending ?? ((needsReview || awaitingResponse) ? recent : nil))
    }

    init() {}

    init(record: DraftRecord) {
        text = record.text
        recent = record.uncertain
        needsReview = recent != nil
    }

    // #14 F12。取按下时的编号，避免排队期间收到拒绝回执后丢失这次依赖。
    func linkingReturn(_ events: [DesktopInput]) -> [DesktopInput] {
        guard let receiptID, events.contains(where: \.isReturnPress) else { return events }
        return events.map { event in
            var copy = event
            if copy.isReturnPress { copy.afterText = receiptID }
            return copy
        }
    }

    // A TCP completion and a heartbeat cannot acknowledge a particular prompt.
    mutating func received(_ event: DesktopUpdate) {
        guard event.t == "textReceipt", let id = receiptID, id == event.t0 else { return }
        receiptID = nil
        pending = nil
        awaitingResponse = false
        if event.kind != "posted" {
            needsReview = true
            if text.isEmpty { text = recent ?? "" }
        }
    }

    var tooLong: Bool { text.utf8.count > DesktopInput.textByteLimit }

    mutating func dismissReview() { needsReview = false }

    var canSubmit: Bool { !text.isEmpty && !tooLong && pending == nil && !awaitingResponse && !needsReview }

    mutating func enqueue() -> DesktopInput? {
        guard canSubmit else { return nil }
        needsReview = false
        awaitingResponse = false
        sequence += 1
        receiptID = sequence
        pending = text
        recent = text
        let event = DesktopInput(t: "text", msg: text, t0: sequence)
        text = ""
        return event
    }

    mutating func written(_ id: Int) {
        guard receiptID == id, pending != nil else { return }
        pending = nil
        awaitingResponse = true
    }

    // TCP 写入不代表远端应用已接收，保留上次文本，禁止重连时自动重发。
    mutating func retry() {
        if pending != nil || awaitingResponse { needsReview = true }
        awaitingResponse = false
        receiptID = nil
        if text.isEmpty, let pending { text = pending }
        pending = nil
    }

    mutating func restore() {
        guard text.isEmpty, pending == nil, let recent else { return }
        text = recent
        needsReview = false
    }
}

nonisolated struct DraftShelf {
    private var saved: [String: PromptDraft] = [:]

    mutating func store(_ prompt: PromptDraft, for host: String) {
        var copy = prompt
        copy.retry()
        saved[host] = copy
    }

    func contains(_ host: String) -> Bool { saved[host] != nil }

    mutating func take(for host: String) -> PromptDraft {
        saved.removeValue(forKey: host) ?? PromptDraft()
    }
}

/// A reply is valid only for the outstanding request on this connection.
nonisolated struct DesktopSelection {
    enum Result: Equatable {
        case text(String), unavailable, oversized
    }
    private(set) var pending: Int?
    private(set) var result: Result?

    mutating func request(id: Int) -> DesktopInput {
        pending = id
        result = nil
        return DesktopInput(t: "selection", t0: id)
    }

    mutating func receive(_ update: DesktopUpdate) {
        guard update.t == "selection", let pending, update.t0 == pending else { return }
        self.pending = nil
        if update.kind == "oversized" { result = .oversized }
        else if update.kind == "text", let text = update.msg, !text.isEmpty,
                text.utf8.count <= DesktopInput.textByteLimit { result = .text(text) }
        else { result = .unavailable }
    }

    mutating func timeout(_ id: Int) {
        guard pending == id else { return }
        pending = nil
        result = .unavailable
    }
}

nonisolated struct DesktopCaret {
    enum Phase { case waiting, ready, unavailable, changed }
    let id: Int
    private(set) var phase = Phase.waiting

    func begin(bundle: String?) -> DesktopInput {
        DesktopInput(t: "caret", kind: "begin", msg: bundle, t0: id)
    }

    mutating func receive(id: Int?, kind: String?) {
        guard id == self.id else { return }
        switch (phase, kind) {
        case (.waiting, "ready"): phase = .ready
        case (.waiting, "unavailable"): phase = .unavailable
        case (.ready, "changed"): phase = .changed
        default: break
        }
    }

    func move(_ count: Int, unit: CaretUnit, extending: Bool) -> DesktopInput? {
        guard phase == .ready, count != 0 else { return nil }
        return DesktopInput(t: "caret", kind: unit.rawValue, code: min(4, max(-4, count)), down: extending, t0: id)
    }
}

nonisolated struct CaretDrag {
    private var last: CGFloat = 0
    private var remainder: CGFloat = 0

    mutating func steps(translation: CGFloat) -> Int {
        let delta = translation - last
        last = translation
        if delta * remainder < 0 { remainder = 0 }
        remainder += delta
        let count = Int(remainder / 16)
        remainder -= CGFloat(count) * 16
        return count
    }
}
