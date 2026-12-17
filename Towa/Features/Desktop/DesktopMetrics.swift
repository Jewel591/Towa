import Foundation
import Network
import SwiftUI

/// 仅使用同一渲染器两次有效读数。AVFoundation 缺失统计时不能用入队数推算。
nonisolated struct RendererSampling {
    struct Reading: Equatable, Sendable {
        let displayedFPS: Double
        let dropped: Int
    }
    private var last: (at: ContinuousClock.Instant, total: Int, dropped: Int)?
    private(set) var reading: Reading?

    mutating func sample(total: Int?, dropped: Int?, at now: ContinuousClock.Instant) {
        reading = nil
        guard let total, let dropped, total > 0, dropped >= 0, dropped <= total else {
            last = nil
            return
        }
        defer { last = (now, total, dropped) }
        guard let last, now > last.at, dropped >= last.dropped else { return }
        let loss = dropped - last.dropped
        let displayed = total - last.total - loss
        guard displayed >= 0 else { return }
        reading = Reading(displayedFPS: Double(displayed) / ((now - last.at) / .seconds(1)), dropped: loss)
    }
}

nonisolated struct DesktopMetrics {
    struct Snapshot: Equatable, Sendable {
        let framesPerSecond: Double?
        let bitsPerSecond: Double?
        let latency: Duration?
        let jitter: Duration?
        let quality: Quality
        var captureState: DesktopCaptureState?
        var captureFPS: Double?
        var encodeFPS: Double?
        var renderer: RendererSampling.Reading?
        var sessionID: String?
        var samples = 0
        var p50: Duration?
        var p95: Duration?

        static let empty = Self(framesPerSecond: nil, bitsPerSecond: nil, latency: nil, jitter: nil, quality: .measuring)
    }

    enum Quality: Equatable, Sendable {
        case measuring, good, fair, poor, noRecentReply
    }

    private struct Heartbeat {
        let time: ContinuousClock.Instant
        let roundTrip: Duration
    }

    private let sessionID: String?
    private let startedAt: ContinuousClock.Instant
    private var lastSample: ContinuousClock.Instant
    private var videoBytes = 0
    private var enqueuedFrames = 0
    private var captureState: DesktopCaptureState?
    private var hostRates: (capture: Double?, encode: Double?)?
    private var heartbeats: [Heartbeat] = []

    init(startedAt: ContinuousClock.Instant, sessionID: String? = nil) {
        self.sessionID = sessionID
        self.startedAt = startedAt
        lastSample = startedAt
    }

    mutating func recordEncodedVideo(bytes: Int) {
        videoBytes += bytes
    }

    mutating func recordEnqueuedFrame() {
        enqueuedFrames += 1
    }

    mutating func recordHeartbeat(roundTrip: Duration, at now: ContinuousClock.Instant,
                                  captureFPS: Double? = nil, encodeFPS: Double? = nil,
                                  captureState: DesktopCaptureState? = nil) {
        self.captureState = captureState
        hostRates = (captureFPS, encodeFPS)
        heartbeats.removeAll { now - $0.time >= .seconds(60) }
        heartbeats.append(Heartbeat(time: now, roundTrip: roundTrip))
    }

    mutating func sample(at now: ContinuousClock.Instant) -> Snapshot {
        var result = current(at: now)
        result.sessionID = sessionID
        if result.quality != .noRecentReply {
            result.captureState = captureState
            result.captureFPS = hostRates?.capture
            result.encodeFPS = hostRates?.encode
        }
        let rtt = heartbeats.filter { now - $0.time < .seconds(60) }.map(\.roundTrip).sorted()
        if !rtt.isEmpty {
            result.samples = rtt.count
            result.p50 = rtt[(rtt.count * 50 + 99) / 100 - 1]
            result.p95 = rtt[(rtt.count * 95 + 99) / 100 - 1]
        }
        return result
    }

    private mutating func current(at now: ContinuousClock.Instant) -> Snapshot {
        let elapsed = now - lastSample
        guard elapsed > .zero else { return .empty }
        let seconds = Self.seconds(elapsed)
        let framesPerSecond = Double(enqueuedFrames) / seconds
        let bitsPerSecond = Double(videoBytes) * 8 / seconds
        lastSample = now
        enqueuedFrames = 0
        videoBytes = 0

        let heartbeat = heartbeats.last
        let waiting = now - (heartbeat?.time ?? startedAt)
        if waiting >= .seconds(3) {
            return Snapshot(framesPerSecond: framesPerSecond, bitsPerSecond: bitsPerSecond,
                            latency: nil, jitter: nil, quality: .noRecentReply)
        }
        guard let heartbeat else {
            return Snapshot(framesPerSecond: framesPerSecond, bitsPerSecond: bitsPerSecond,
                            latency: nil, jitter: nil, quality: .measuring)
        }

        // 抖动取最近五秒内相邻两次心跳往返延迟差的绝对值，再取平均。
        let recent = heartbeats.filter { now - $0.time < .seconds(5) }
        let changes = zip(recent, recent.dropFirst()).map { previous, next in
            max(previous.roundTrip, next.roundTrip) - min(previous.roundTrip, next.roundTrip)
        }
        let jitter = changes.isEmpty ? nil : changes.reduce(.zero, +) / changes.count
        return Snapshot(framesPerSecond: framesPerSecond, bitsPerSecond: bitsPerSecond,
                        latency: heartbeat.roundTrip, jitter: jitter,
                        quality: Self.quality(latency: heartbeat.roundTrip, jitter: jitter ?? .zero))
    }

    private static func quality(latency: Duration, jitter: Duration) -> Quality {
        if latency >= .milliseconds(150) || jitter >= .milliseconds(50) { return .poor }
        if latency >= .milliseconds(80) || jitter >= .milliseconds(20) { return .fair }
        return .good
    }

    fileprivate static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

nonisolated private enum DesktopMetricsLabels {
    static let session = LocalizedStringResource("Session ID")
    static let samples = LocalizedStringResource("RTT Samples (60 s)")
    static let quality = LocalizedStringResource("Connection Quality")
    static let frameRate = LocalizedStringResource("Video Frame Rate", comment: "Rate of video frames queued for display, measured in frames per second.")
    static let capture = LocalizedStringResource("Mac Capture Rate")
    static let encode = LocalizedStringResource("Mac Encoding Rate")
    static let presented = LocalizedStringResource("Displayed Frame Rate")
    static let dropped = LocalizedStringResource("Frames Dropped Since Last Sample")
    static let bitrate = LocalizedStringResource("Video Bitrate")
    static let latency = LocalizedStringResource("Round-Trip Latency", comment: "Time for a heartbeat to reach the Mac and return.")
    static let jitter = LocalizedStringResource("Jitter", comment: "Average variation in recent round-trip latency.")
}

extension DesktopMetrics.Snapshot {
    var captureNote: LocalizedStringResource? {
        switch captureState {
        case .available: "Screen capture is available. If only part of a window is blank, the app may be hiding protected content."
        case .blank: "The Mac display is blank. Check whether the display is awake."
        case .suspended: "macOS has paused screen updates. The last frame may still be visible."
        case .stopped: "macOS has stopped screen capture. Check screen sharing on your Mac."
        case nil: nil
        }
    }

    var shareSummary: String {
        let metrics = [
            (DesktopMetricsLabels.quality, qualityText),
            (DesktopMetricsLabels.frameRate, frameRateText),
            (DesktopMetricsLabels.bitrate, bitrateText),
            (DesktopMetricsLabels.latency, latencyText),
            (DesktopMetricsLabels.jitter, jitterText)
        ]
        var lines: [String] = []
        if let sessionID { lines.append(String(localized: DesktopMetricsLabels.session) + " · " + sessionID) }
        if samples > 0 {
            lines.append(String(localized: DesktopMetricsLabels.samples) + " · " + String(samples))
            lines.append("RTT p50 · " + String(localized: Self.millisecondsText(p50)))
            lines.append("RTT p95 · " + String(localized: Self.millisecondsText(p95)))
        }
        lines += metrics.map { label, value in
            String(localized: "\(String(localized: label)): \(String(localized: value))",
                   comment: "A connection metric label and its value in a shared report.")
        }
        if let captureState { lines.append("captureState=\(captureState.rawValue)") }
        for (label, rate) in stageRates {
            lines.append(String(localized: label) + " · " + String(localized: Self.rateText(rate)))
        }
        if let renderer {
            lines.append(String(localized: DesktopMetricsLabels.dropped) + " · " + String(renderer.dropped))
        }
        return lines.joined(separator: "\n")
    }

    fileprivate var qualityText: LocalizedStringResource {
        switch quality {
        case .measuring: "Measuring…"
        case .good: "Good"
        case .fair: "Fair"
        case .poor: "Poor"
        case .noRecentReply: "No Recent Reply"
        }
    }

    fileprivate var stageRates: [(LocalizedStringResource, Double)] {
        var rates: [(LocalizedStringResource, Double)] = []
        if let captureFPS { rates.append((DesktopMetricsLabels.capture, captureFPS)) }
        if let encodeFPS { rates.append((DesktopMetricsLabels.encode, encodeFPS)) }
        if let renderer { rates.append((DesktopMetricsLabels.presented, renderer.displayedFPS)) }
        return rates
    }

    fileprivate var frameRateText: LocalizedStringResource {
        guard let framesPerSecond else { return "Unavailable" }
        return Self.rateText(framesPerSecond)
    }

    fileprivate static func rateText(_ rate: Double) -> LocalizedStringResource {
        "\(rate, format: .number.precision(.fractionLength(0...1))) fps"
    }

    fileprivate var bitrateText: LocalizedStringResource {
        guard let bitsPerSecond else { return "Unavailable" }
        if bitsPerSecond < 1_000_000 {
            return "\(bitsPerSecond / 1_000, format: .number.precision(.fractionLength(0...1))) kbps"
        }
        return "\(bitsPerSecond / 1_000_000, format: .number.precision(.fractionLength(0...1))) Mbps"
    }

    fileprivate var latencyText: LocalizedStringResource { Self.millisecondsText(latency) }
    fileprivate var jitterText: LocalizedStringResource { Self.millisecondsText(jitter) }

    fileprivate static func millisecondsText(_ duration: Duration?) -> LocalizedStringResource {
        guard let duration else { return "Unavailable" }
        let milliseconds = DesktopMetrics.seconds(duration) * 1_000
        return "\(milliseconds, format: .number.precision(.fractionLength(0...1))) ms"
    }
}

struct DesktopMetricsRows: View {
    let snapshot: DesktopMetrics.Snapshot

    var body: some View {
        LabeledContent {
            Text(snapshot.qualityText)
        } label: {
            Text(DesktopMetricsLabels.quality)
        }
        LabeledContent {
            Text(snapshot.frameRateText).monospacedDigit()
        } label: {
            Text(DesktopMetricsLabels.frameRate)
        }
        LabeledContent {
            Text(snapshot.bitrateText).monospacedDigit()
        } label: {
            Text(DesktopMetricsLabels.bitrate)
        }
        LabeledContent {
            Text(snapshot.latencyText).monospacedDigit()
        } label: {
            Text(DesktopMetricsLabels.latency)
        }
        LabeledContent {
            Text(snapshot.jitterText).monospacedDigit()
        } label: {
            Text(DesktopMetricsLabels.jitter)
        }
    }
}

struct DesktopTraceRows: View {
    let snapshot: DesktopMetrics.Snapshot

    var body: some View {
        ForEach(Array(snapshot.stageRates.enumerated()), id: \.offset) { _, item in
            LabeledContent { Text(DesktopMetrics.Snapshot.rateText(item.1)).monospacedDigit() } label: { Text(item.0) }
        }
        if let renderer = snapshot.renderer {
            LabeledContent { Text(renderer.dropped.formatted()).monospacedDigit() } label: { Text(DesktopMetricsLabels.dropped) }
        }
        if let id = snapshot.sessionID {
            LabeledContent { Text(verbatim: id).monospaced() } label: { Text(DesktopMetricsLabels.session) }
        }
        if snapshot.samples > 0 {
            LabeledContent { Text(snapshot.samples.formatted()) } label: { Text(DesktopMetricsLabels.samples) }
            LabeledContent { Text(DesktopMetrics.Snapshot.millisecondsText(snapshot.p50)) } label: { Text(verbatim: "RTT p50") }
            LabeledContent { Text(DesktopMetrics.Snapshot.millisecondsText(snapshot.p95)) } label: { Text(verbatim: "RTT p95") }
        }
    }
}

/// 只接收会话指标。预览和系统分享使用同一份不可变文本，不读取调试轨迹。
@MainActor struct DesktopReport: Identifiable, Hashable {
    let text: String
    var id: String { text }

    enum End {
        case viewer(ViewerExit), link(LinkError), network(NWError?)

        var code: String {
            switch self {
            case .viewer(let reason): reason.rawValue
            case .link(let reason): String(describing: reason)
            case .network(let error): "network" + (error.map { " " + $0.networkDiagnostic } ?? "")
            }
        }
    }

    struct Connection {
        enum Stage: Int {
            case connecting, handshake, pairing, fieldShown, verifying, authenticated, receiving, ready
        }

        private let initialFrames: Int
        private let start: ContinuousClock.Instant
        private var id: String?
        private var timeline: [(stage: Stage, ms: Int)] = [(.connecting, 0)]

        init(initialFrames: Int, at start: ContinuousClock.Instant) {
            self.initialFrames = initialFrames
            self.start = start
        }

        mutating func handshake(_ identifier: String, at now: ContinuousClock.Instant) {
            guard id == nil else { return }
            id = identifier
            mark(.handshake, at: now)
        }

        mutating func mark(_ stage: Stage, at now: ContinuousClock.Instant) {
            // 输入框重挂载、迟到的显示回调不能重复或倒退时间线。
            guard let last = timeline.last, stage.rawValue > last.stage.rawValue else { return }
            timeline.append((stage, Int((now - start) / .milliseconds(1))))
        }

        func report(snapshot: DesktopMetrics.Snapshot, size: CGSize, frames: Int, attempts: Int,
                    responses: Int, repairs: Int, generation: Int?, picture: PictureTiming?, end: End?,
                    at now: ContinuousClock.Instant) -> DesktopReport {
            var lines = ["Towa LAN · HEVC · TCP"]
            for entry in timeline { lines.append("+\(entry.ms)ms stage=\(entry.stage)") }
            lines.append("elapsedMs=\(Int((now - start) / .milliseconds(1)))")
            if let end { lines.append("end=\(end.code)") }
            guard let id, let last = timeline.last, last.stage.rawValue >= Stage.receiving.rawValue else {
                if let id { lines.append(String(localized: DesktopMetricsLabels.session) + " · " + id) }
                lines.append("retries=\(attempts)")
                return DesktopReport(text: lines.joined(separator: "\n"))
            }
            let count = max(0, frames - initialFrames)
            var metrics = snapshot.sessionID == id ? snapshot : .empty
            metrics.sessionID = id
            if count > 0 { lines.append("\(Int(size.width)) × \(Int(size.height))") }
            lines.append("frames=\(count) retries=\(attempts) PONG=\(responses) IDR=\(repairs)")
            lines.append(metrics.shareSummary)
            if count > 0, let picture {
                lines.append("Picture generation=\(generation ?? 0) \(picture.summary)")
            }
            return DesktopReport(text: lines.joined(separator: "\n"))
        }
    }
}

struct DesktopReportPreview: View {
    let report: DesktopReport

    var body: some View {
        ScrollView {
            Text(verbatim: report.text)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("Diagnostics Preview")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ShareLink(item: report.text) {
                    Label("Share Diagnostics", systemImage: "square.and.arrow.up")
                }
            }
        }
    }
}
