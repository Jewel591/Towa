import Foundation
import Network
import Testing
@testable import Towa

@Suite struct DesktopMetricsTests {
    // #14 E02 渲染器丢帧量是累积值。换层、计数清零、缺失读数时重新建立基线。
    @Test func presentationUsesOnlyValidRendererIntervals() {
        var sampler = RendererSampling()
        let start = ContinuousClock.now
        sampler.sample(total: 40, dropped: 4, at: start)
        #expect(sampler.reading == nil)
        sampler.sample(total: 70, dropped: 6, at: start + .milliseconds(500))
        #expect(sampler.reading == .init(displayedFPS: 56, dropped: 2))
        sampler.sample(total: 70, dropped: 6, at: start + .seconds(1))
        #expect(sampler.reading == .init(displayedFPS: 0, dropped: 0))
        sampler.sample(total: 3, dropped: 0, at: start + .seconds(2))
        #expect(sampler.reading == nil)
        sampler.sample(total: nil, dropped: nil, at: start + .seconds(3))
        sampler.sample(total: 43, dropped: 1, at: start + .seconds(4))
        #expect(sampler.reading == nil)
        sampler.sample(total: 0, dropped: 0, at: start + .seconds(5))
        #expect(sampler.reading == nil)
    }

    @Test func hostRatesAreOptionalAndDoNotReplaceTheQueueRate() throws {
        let start = ContinuousClock.now
        let update = try JSONDecoder().decode(DesktopUpdate.self, from: Data(#"{"t":"pong","captureFPS":59.5,"encodeFPS":50}"#.utf8))
        var metrics = DesktopMetrics(startedAt: start)
        metrics.recordEnqueuedFrame()
        metrics.recordHeartbeat(roundTrip: .milliseconds(10), at: start, captureFPS: update.captureFPS, encodeFPS: update.encodeFPS)
        let reading = metrics.sample(at: start + .seconds(1))
        #expect(reading.captureFPS == 59.5 && reading.encodeFPS == 50 && reading.framesPerSecond == 1)
        #expect(reading.renderer == nil)
        let expired = metrics.sample(at: start + .seconds(4))
        #expect(expired.captureFPS == nil && expired.encodeFPS == nil)
    }

    @Test func ratesUseElapsedTimeAndSeparateVideoBytesFromEnqueuedFrames() {
        let start = ContinuousClock.now
        var metrics = DesktopMetrics(startedAt: start)
        metrics.recordEncodedVideo(bytes: 250_000)
        metrics.recordEnqueuedFrame()
        metrics.recordEncodedVideo(bytes: 500_000)

        let reading = metrics.sample(at: start + .milliseconds(500))
        #expect(reading.framesPerSecond == 2)
        #expect(reading.bitsPerSecond == 12_000_000)
        let idle = metrics.sample(at: start + .seconds(2))
        #expect(idle.framesPerSecond == 0)
        #expect(idle.bitsPerSecond == 0)
    }

    @Test func idleVideoKeepsGoodQualityWithHealthyHeartbeats() {
        let start = ContinuousClock.now
        var metrics = DesktopMetrics(startedAt: start)
        metrics.recordHeartbeat(roundTrip: .milliseconds(10), at: start + .seconds(1))
        metrics.recordHeartbeat(roundTrip: .milliseconds(12), at: start + .seconds(2))

        let idle = metrics.sample(at: start + .seconds(2))
        #expect(idle.framesPerSecond == 0)
        #expect(idle.bitsPerSecond == 0)
        #expect(idle.latency == .milliseconds(12))
        #expect(idle.jitter == .milliseconds(2))
        #expect(idle.quality == .good)
    }

    @Test func recentLatencyVariationCanDegradeQuality() {
        let start = ContinuousClock.now
        var metrics = DesktopMetrics(startedAt: start)
        metrics.recordHeartbeat(roundTrip: .milliseconds(15), at: start + .seconds(1))
        metrics.recordHeartbeat(roundTrip: .milliseconds(145), at: start + .seconds(2))
        metrics.recordHeartbeat(roundTrip: .milliseconds(35), at: start + .seconds(3))

        let unstable = metrics.sample(at: start + .seconds(3))
        #expect(unstable.latency == .milliseconds(35))
        #expect(unstable.jitter == .milliseconds(120))
        #expect(unstable.quality == .poor)

        metrics.recordHeartbeat(roundTrip: .milliseconds(85), at: start + .seconds(8))
        let recovered = metrics.sample(at: start + .seconds(8))
        #expect(recovered.jitter == nil)
        #expect(recovered.quality == .fair)
    }

    @Test func staleHeartbeatsClearLatencyEvenWhenVideoContinues() {
        let start = ContinuousClock.now
        var metrics = DesktopMetrics(startedAt: start)
        #expect(metrics.sample(at: start + .seconds(1)).quality == .measuring)
        metrics.recordHeartbeat(roundTrip: .milliseconds(10), at: start + .seconds(2))
        #expect(metrics.sample(at: start + .seconds(2)).quality == .good)

        metrics.recordEncodedVideo(bytes: 1_500)
        metrics.recordEnqueuedFrame()
        let stale = metrics.sample(at: start + .seconds(5))
        #expect(stale.quality == .noRecentReply)
        #expect(stale.latency == nil)
        #expect(stale.jitter == nil)
        #expect(stale.bitsPerSecond == 4_000)
    }

    @MainActor @Test func traceIncludesOnlyTheLastMinuteWithoutChangingLiveQuality() {
        let start = ContinuousClock.now
        var metrics = DesktopMetrics(startedAt: start, sessionID: "abcde1234567")
        for i in 1...20 {
            metrics.recordHeartbeat(roundTrip: .milliseconds(i), at: start + .seconds(i))
        }
        let active = metrics.sample(at: start + .seconds(20))
        #expect(active.p50 == .milliseconds(10) && active.p95 == .milliseconds(19))
        #expect(active.samples == 20)
        #expect(active.shareSummary.contains("abcde1234567"))
        let idle = metrics.sample(at: start + .seconds(61))
        #expect(idle.samples == 19 && idle.quality == .noRecentReply && idle.latency == nil)
        let expired = metrics.sample(at: start + .seconds(80))
        #expect(expired.samples == 0 && expired.p95 == nil && expired.p50 == nil)
        #expect(expired.sessionID == active.sessionID)
    }
}

extension DesktopMetricsTests {
    // #14 E11 只展示近期心跳明确报告的采集状态。旧主机和未知状态不显示推断。
    @MainActor @Test func captureNotesRequireRecentKnownState() throws {
        let start = ContinuousClock.now
        for state in [DesktopCaptureState.available, .suspended, .blank, .stopped] {
            var metrics = DesktopMetrics(startedAt: start)
            let json = #"{"t":"pong","captureState":"\#(state.rawValue)"}"#
            let update = try JSONDecoder().decode(DesktopUpdate.self, from: Data(json.utf8))
            metrics.recordHeartbeat(roundTrip: .milliseconds(10), at: start,
                                    captureState: update.captureState.flatMap(DesktopCaptureState.init(rawValue:)))
            let reading = metrics.sample(at: start + .seconds(1))
            #expect(reading.captureState == state)
            #expect(reading.captureNote != nil)
            #expect(reading.shareSummary.contains("captureState=\(state.rawValue)"))
            let expired = metrics.sample(at: start + .seconds(4))
            #expect(expired.captureNote == nil)
            #expect(!expired.shareSummary.contains("captureState="))
        }
        for json in [#"{"t":"pong"}"#, #"{"t":"pong","captureState":"unknown"}"#] {
            let update = try JSONDecoder().decode(DesktopUpdate.self, from: Data(json.utf8))
            var metrics = DesktopMetrics(startedAt: start)
            metrics.recordHeartbeat(roundTrip: .milliseconds(5), at: start, captureState: .blank)
            metrics.recordHeartbeat(roundTrip: .milliseconds(6), at: start + .seconds(1),
                                    captureState: update.captureState.flatMap(DesktopCaptureState.init(rawValue:)))
            let reading = metrics.sample(at: start + .seconds(2))
            #expect(reading.captureNote == nil)
        }
    }
}

extension DesktopMetricsTests {
    // #14 K03 每次重连单独汇总。上一条连接留下的指标和画面不能出现在首帧失败报告。
    @MainActor @Test func offlineReportDoesNotMixConnections() {
        let start = ContinuousClock.now
        var metrics = DesktopMetrics(startedAt: start, sessionID: "012345abcdef")
        metrics.recordHeartbeat(roundTrip: .milliseconds(5), at: start, captureState: .available)
        let snapshot = metrics.sample(at: start + .seconds(1))
        var first = DesktopReport.Connection(initialFrames: 0, at: start)
        first.handshake("012345abcdef", at: start)
        first.mark(.receiving, at: start)
        first.mark(.ready, at: start + .milliseconds(180))
        let size = CGSize(width: 920, height: 640)
        let picture = PictureTiming(reason: .initial)
        let report = first.report(snapshot: snapshot, size: size, frames: 31, attempts: 0, responses: 1,
                                  repairs: 0, generation: 2, picture: picture, end: .viewer(.user), at: start + .seconds(1))
        #expect(report.text.contains("012345abcdef"))
        #expect(report.text.contains("frames=31 retries=0 PONG=1 IDR=0"))
        #expect(report.text.contains("Picture generation=2"))
        #expect(report.text.contains("end=user"))
        var next = DesktopReport.Connection(initialFrames: 31, at: start)
        next.handshake("abcdef123456", at: start)
        next.mark(.receiving, at: start)
        let failed = next.report(snapshot: snapshot, size: size, frames: 31, attempts: 1, responses: 0,
                                 repairs: 0, generation: nil, picture: picture, end: .link(.captureDenied), at: start + .seconds(2))
        #expect(failed.text.contains("abcdef123456"))
        #expect(failed.text.contains("frames=0 retries=1"))
        #expect(failed.text.contains("end=captureDenied"))
        // #14 K02 首帧前失败，报告需区分等待桌面与已经显示画面。
        #expect(failed.text.contains("stage=receiving"))
        #expect(!failed.text.contains("012345abcdef"))
        #expect(!failed.text.contains("captureState="))
        #expect(!failed.text.contains("920 × 640"))
        #expect(!failed.text.contains("Picture generation="))
        let resumed = next.report(snapshot: .empty, size: size, frames: 36, attempts: 1, responses: 2,
                                  repairs: 1, generation: nil, picture: nil, end: nil, at: start + .seconds(3))
        #expect(resumed.text.contains("frames=5 retries=1 PONG=2 IDR=1"))
        #expect(!resumed.text.contains("end="))
    }
}

extension DesktopMetricsTests {
    // #14 K02、K03 认证前的超时、取消和占用也能离线核对，不能继承前次流的读数。
    @MainActor @Test func pairingReportsOnlyCurrentAttempt() {
        let start = ContinuousClock.now
        var old = DesktopMetrics.Snapshot.empty
        old.sessionID = "111122223333"
        old.samples = 30
        old.captureState = .blank
        var connection = DesktopReport.Connection(initialFrames: 50, at: start)
        func report(_ end: DesktopReport.End, _ ms: Int) -> String {
            connection.report(snapshot: old, size: CGSize(width: 840, height: 1200), frames: 51,
                              attempts: 2, responses: 90, repairs: 8, generation: 3,
                              picture: .init(reason: .initial), end: end, at: start + .milliseconds(ms)).text
        }
        let early = report(.network(.posix(.ECONNRESET)), 12)
        #expect(early.contains("+0ms stage=connecting"))
        #expect(early.contains("end=network posix="))
        #expect(!early.contains("stage=handshake"))
        connection.handshake("123456abcdef", at: start + .milliseconds(17))
        let busy = report(.link(.hostBusy), 28)
        #expect(busy.contains("123456abcdef") && busy.contains("end=hostBusy"))
        #expect(!busy.contains("stage=pairing"))
        connection.mark(.pairing, at: start + .milliseconds(33))
        connection.mark(.fieldShown, at: start + .milliseconds(100))
        connection.mark(.fieldShown, at: start + .milliseconds(110))
        let expired = report(.link(.pairingExpired), 120033)
        #expect(expired.contains("+33ms stage=pairing"))
        #expect(expired.contains("+100ms stage=fieldShown"))
        #expect(!expired.contains("+110ms") && !expired.contains("stage=verifying"))
        #expect(expired.contains("elapsedMs=120033") && expired.contains("end=pairingExpired"))
        connection.mark(.verifying, at: start + .milliseconds(230))
        connection.mark(.fieldShown, at: start + .milliseconds(235))
        let rejected = report(.link(.wrongCode), 317)
        #expect(rejected.contains("+230ms stage=verifying") && !rejected.contains("+235ms"))
        #expect(rejected.contains("end=wrongCode"))
        for text in [early, busy, expired, rejected, report(.viewer(.user), 250)] {
            #expect(text.contains("retries=2"))
            for stale in ["111122223333", "840", "frames=", "PONG=", "captureState=", "RTT", "Picture generation"] {
                #expect(!text.contains(stale))
            }
        }
    }
}
