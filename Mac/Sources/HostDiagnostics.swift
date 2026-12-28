import Foundation
import Network

/// Bonjour 可能为重名主机分配另一个名称。旧注册的移除回调不能清空新名称。
struct HostPublication {
    /// TXT 的 model 用于发现卡片及机身选图。仅接受产品名，不直接广播硬件标识。
    static func model(product: Data?, identifier: @autoclosure () -> String) -> String {
        let families = ["MacBook Pro", "MacBook Air", "MacBook", "Mac mini", "Mac Studio", "Mac Pro", "iMac Pro", "iMac"]
        if let product, let name = String(bytes: product.prefix { $0 != 0 }, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           name.utf8.count <= 255 - "model=".utf8.count,
           families.contains(where: { name == $0 || (name.hasPrefix($0 + " (") && name.hasSuffix(")")) }) {
            return name
        }
        let prefix = identifier().prefix(while: { $0.isLetter })
        return families.first { $0.filter { !$0.isWhitespace } == prefix } ?? "Mac"
    }

    let started: ContinuousClock.Instant
    private(set) var registered: String?

    mutating func observe(_ change: NWListener.ServiceRegistrationChange, requested: String,
                          at now: ContinuousClock.Instant) -> String? {
        let event: String
        switch change {
        case .add(.service(let name, _, _, _)):
            guard registered != name else { return nil }
            registered = name
            event = "registered renamed=\(name != requested)"
        case .remove(.service(let name, _, _, _)):
            guard registered == name else { return nil }
            registered = nil
            event = "removed"
        default: return nil
        }
        return line(event, at: now)
    }

    func line(_ event: String, at now: ContinuousClock.Instant) -> String {
        "listener \(event) elapsedMs=\(Int((now - started) / .milliseconds(1)))"
    }
}


/// One bounded interval. Values are microseconds, with nearest-rank percentiles.
struct FrameDurations {
    private var micros: [Int] = []
    private var cursor = 0
    private static let capacity = 4096

    mutating func add(_ value: Int) {
        if micros.count < Self.capacity { micros.append(value) }
        else {
            micros[cursor] = value
            cursor = (cursor + 1) % Self.capacity
        }
    }

    var summary: String {
        guard !micros.isEmpty else { return "n=0" }
        let sorted = micros.sorted()
        func rank(_ percentile: Int) -> Int { sorted[(percentile * sorted.count + 99) / 100 - 1] }
        return "n=\(sorted.count) p50us=\(rank(50)) p95us=\(rank(95))"
    }
}

struct VideoDurations {
    /// 画面进入编码队列到开始编码。
    var waiting = FrameDurations()
    var encoding = FrameDurations()
    var delivery = FrameDurations()
    /// delivery 的三段拆分。dispatch 从编码队列封装完视频包起，到进入主线程发布闭包止，含主线程排队；
    /// seal 含主屏与代次校验、加密、组帧和提交套接字；drain 从提交到本机网络栈确认。
    /// delivery 从 VideoToolbox 回调到达起算，比 dispatch 起点早一次封装，三段之和略小于 delivery。
    var dispatch = FrameDurations()
    var seal = FrameDurations()
    var drain = FrameDurations()
    /// 雷雳无损条带的生成耗时与数据量。两者的张数就是无损画面数，其余画面走视频。
    var bands = FrameDurations()
    var bandBytes = 0, bandPeak = 0
    var summary: String {
        "bands \(bands.summary) bandBytes \(bandBytes) bandPeak \(bandPeak) wait \(waiting.summary) encode \(encoding.summary) delivery \(delivery.summary) dispatch \(dispatch.summary) seal \(seal.summary) drain \(drain.summary)"
    }
}

/// 窗口状态与码值分开。系统报告窗口部分可见，不代表用户已看到配对码。
struct PairingWindow: Equatable {
    enum Visibility: String { case minimized, hidden, offSpace, occluded, visible, key }
    let visibility: Visibility
    let mounted: Bool

    init(minimized: Bool, visible: Bool, activeSpace: Bool, occluded: Bool, key: Bool, mounted: Bool) {
        self.mounted = mounted
        if minimized { visibility = .minimized }
        else if !visible { visibility = .hidden }
        else if !activeSpace { visibility = .offSpace }
        else if occluded { visibility = .occluded }
        else { visibility = key ? .key : .visible }
    }

    var summary: String {
        "pairing window=\(visibility.rawValue) content=\(mounted ? "mounted" : "pending")"
    }
}

/// 只统计通过解密和解析的消息。授权完成后开始计时，等待配对不算上行静默。
struct UplinkActivity {
    enum Kind: String { case authenticated, heartbeat, control, microphone }
    enum Action: Equatable { case none, release, recovered(Duration), timeout }
    static let staleAfter = Duration.seconds(3)
    private var last: (kind: Kind, time: ContinuousClock.Instant)?
    private var released = false
    private var recovered: Duration?

    func silence(at now: ContinuousClock.Instant) -> Duration {
        last.map { now - $0.time } ?? .zero
    }

    mutating func received(_ kind: Kind, at now: ContinuousClock.Instant) {
        if released { recovered = silence(at: now) }
        released = false
        last = (kind, now)
    }

    mutating func poll(at now: ContinuousClock.Instant, paused: Bool) -> Action {
        // 手机主动暂停时已释放输入，退出时间由后台保留期限决定。
        guard !paused else { return .none }
        let age = silence(at: now)
        if age > .seconds(12) { return .timeout }
        if age > Self.staleAfter, !released {
            released = true
            recovered = nil
            return .release
        }
        if let gap = recovered {
            recovered = nil
            return .recovered(gap)
        }
        return .none
    }

    func summary(at now: ContinuousClock.Instant) -> String {
        guard let last else { return "lastUplink=none ageMs=-" }
        return "lastUplink=\(last.kind.rawValue) ageMs=\(Int(silence(at: now) / .milliseconds(1)))"
    }
}

struct LinkLifetime {
    enum Stage: String { case handshake, pairing, hello, display, capture, desktop }
    enum Reason: String {
        case credentialReadFailed, credentialWriteFailed
        case handshakeTimeout, pairingTimeout, captureDenied, captureStopped, encodingFailed
        case displayChangeFailed, uplinkTimeout, replaced, viewerEnded, hostEnded
        case writeFailed, transportClosed, authenticationFailed, displayUnavailable
        case viewerBackground, viewerDisappeared, videoSettingsChanged, viewerReconnecting
        case sharingStopped, accessRevoked

        var endsAtMac: Bool {
            self == .hostEnded || self == .sharingStopped || self == .accessRevoked
        }

        /// 已认证的连接结束时发给手机的通知。旧版手机仍按 endedAtMac 结束，不会把未知原因当成网络故障。
        var notice: HostMessage? {
            if endsAtMac { return .endedAtMac(reason: self == .hostEnded ? nil : rawValue) }
            return self == .captureDenied ? .captureDenied : nil
        }
    }
    var stage = Stage.handshake
    private(set) var end: String?
    private(set) var canResumeLayout = false

    mutating func finish(_ reason: Reason) {
        guard end == nil else { return }
        canResumeLayout = stage == .desktop && [.transportClosed, .writeFailed, .replaced, .uplinkTimeout, .viewerReconnecting].contains(reason)
        end = "end stage=\(stage.rawValue) reason=\(reason.rawValue)"
    }
}

/// Keep milestones and periodic counters independent of noisy control traffic.
/// Merge by insertion order so a wall-clock adjustment cannot reverse the trace.
struct HostTimeline {
    enum Kind { case event, milestone, sample }
    private struct Entry {
        let index: Int
        let line: String
    }
    private var events: [Entry] = []
    private var milestones: [Entry] = []
    private var samples: [Entry] = []
    private var next = 0

    mutating func append(_ line: String, as kind: Kind) {
        let entry = Entry(index: next, line: line)
        next += 1
        switch kind {
        case .event:
            events.append(entry)
            if events.count > 256 { events.removeFirst() }
        case .milestone:
            milestones.append(entry)
            if milestones.count > 128 { milestones.removeFirst() }
        case .sample:
            samples.append(entry)
            if samples.count > 240 { samples.removeFirst() }
        }
    }

    var lines: [String] {
        (events + milestones + samples).sorted { $0.index < $1.index }.map(\.line)
    }
}

/// 每次心跳独立取样，不消耗诊断的长周期统计。正在阻塞的单帧也计入本轮。
struct VideoWorkload {
    private struct Stage {
        var started: Int?
        var elapsed = 0
        var count = 0

        mutating func finish(at now: Int) {
            guard let started else { return }
            elapsed += now - started
            count += 1
            self.started = nil
        }

        mutating func sample(at now: Int) -> Int {
            let completed = count == 0 ? 0 : elapsed / count
            let active = started.map { now - $0 } ?? 0
            count = 0
            elapsed = 0
            return max(completed, active) / 1000
        }
    }

    private(set) var captureState: DesktopCaptureState?
    private(set) var capturedFrames = 0
    private(set) var encodedFrames = 0
    private var previous: (time: Int, captured: Int, encoded: Int)?

    mutating func captured() {
        captureState = .available
        capturedFrames += 1
    }
    mutating func interrupted(_ state: DesktopCaptureState) { captureState = state }
    mutating func resetRates() { previous = nil }

    private var encoding = Stage()
    private var writing = Stage()
    private var replaced = 0

    mutating func begin(at now: Int) { encoding.started = now }

    mutating func encoded(at now: Int) {
        encodedFrames += 1
        encoding.finish(at: now)
        writing.started = now
    }

    mutating func written(at now: Int) { writing.finish(at: now) }
    mutating func supersede() { replaced += 1 }

    mutating func pong(_ id: Int, at now: Int) -> HostMessage.Pong {
        defer { replaced = 0 }
        var result = HostMessage.Pong(sentAt: id, encodeMS: encoding.sample(at: now), writeMS: writing.sample(at: now),
                                      replaced: replaced, captureState: captureState?.rawValue)
        defer { previous = (now, capturedFrames, encodedFrames) }
        // 同一编码器的两个采样点才能计算速率。补帧增加编码数，不增加源帧数。
        if let previous, now > previous.time {
            let seconds = Double(now - previous.time) / 1_000_000
            result.captureFPS = Double(capturedFrames - previous.captured) / seconds
            result.encodeFPS = Double(encodedFrames - previous.encoded) / seconds
        }
        return result
    }
}
