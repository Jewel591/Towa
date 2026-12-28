import Foundation

/// 画面与码率：关键帧、手机渲染进度与就绪、按手机统计调整码率。
/// 显示器代次由 HostService 核对后再交给这里。
@MainActor final class VideoHandler {
    private let record: (String, HostTimeline.Kind) -> Void
    /// 手机已显示当前采集流的首帧。连接开始或采集流重建后重新等待。
    private(set) var pictureShown = false
    private var reducedBitrate = false
    /// 新版手机逐级降档后的目标。切屏重建编码器时沿用。
    private var videoLadder: VideoLadder?

    init(record: @escaping (String, HostTimeline.Kind) -> Void) {
        self.record = record
    }

    func awaitPicture() { pictureShown = false }

    /// 连接结束后，下一次连接按满码率开始。
    func resetBitrate() {
        reducedBitrate = false
        videoLadder = nil
    }

    /// 重建的编码器沿用本连接已调整的码率。
    func restoreBitrate(on screen: any HostCapture) {
        if let videoLadder {
            if !screen.encoder.apply(videoLadder) { record("bitrate setting failed", .event) }
        } else if reducedBitrate, !screen.setReduced(true) { record("bitrate setting failed", .event) }
    }

    /// 手机确认已显示画面。返回 true 表示当前采集流首次就绪。
    func pictureReady(_ picture: PictureTiming?, generation: Int?) -> Bool {
        if !pictureShown || picture?.reason == .resume {
            let timing = picture.map { " " + $0.summary } ?? ""
            record("viewer renderer ready generation=\(generation ?? 0)\(timing)", .milestone)
        }
        guard !pictureShown else { return false }
        pictureShown = true
        return true
    }

    /// 关键帧、渲染进度与码率请求。currentGeneration 为当前采集流的显示器代次。
    func handle(_ message: ViewerMessage, _ turn: ViewerTurn, currentGeneration: Int?) {
        let screen = turn.screen
        switch message {
        case .pictureProgress(let picture, let generation):
            guard generation == currentGeneration, let timing = picture, timing.ready == nil else { return }
            record("viewer progress generation=\(generation ?? 0) \(timing.summary)", .event)
        case .keyframe:
            screen.repair()
            record("keyframe requested", .event)
        case .bitrate(let request):
            let reduced = request.kind == "low"
            if let received = request.receivedKbps {
                // 新版手机附带实收视频码率，每次一级，见 VideoLadder。0 表示手机尚无统计。
                // constrained 为手机按系统受限路径（低数据模式）请求节流，不按往返时延豁免。
                let applied = screen.encoder.step(down: reduced, received: received > 0 ? received : nil,
                                                  age: request.backlogMS.flatMap { $0 >= 0 ? $0 : nil },
                                                  constrained: request.constrained)
                let ladder = screen.encoder.currentLadder
                // 级数不变化设置时也要保留，采集重建后按同一级数恢复。
                videoLadder = ladder.levels.isEmpty ? nil : ladder
                reducedBitrate = false
                turn.peer.control(.videoSettings(screen.encoder.settings))
                let target = ladder.kbps.map(String.init) ?? "full"
                record("bitrate step \(reduced ? "down" : "up")\(request.constrained ? " constrained" : "") received=\(received) age=\(request.backlogMS ?? -1) kbps=\(target) fps=\(ladder.fps(screen.encoder.mode)) depth=\(ladder.levels.count)\(applied ? "" : " unchanged")", .event)
                return
            }
            let applied = screen.setReduced(reduced)
            if applied {
                reducedBitrate = reduced
                videoLadder = nil
            }
            turn.peer.control(.videoSettings(screen.encoder.settings))
            record(applied ? (reduced ? "reduced bitrate" : "full bitrate") : "bitrate setting failed", .event)
        default:
            break
        }
    }
}
