import ScreenCaptureKit
import VideoToolbox
import os
import Foundation

/// 按窗口裁剪采集。输出按原生 2 倍取样，让手机看到的窗口与 Mac 上的像素一一对应。
enum CaptureCrop {
    /// `size` 是采集范围的点尺寸。长边不超过 3840、短边不超过 2160 像素，取偶数。
    static func pixels(for size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return .zero }
        let ratio = min(2, 3840 / max(size.width, size.height), 2160 / min(size.width, size.height))
        return CGSize(width: max(2, Int(size.width * ratio) & ~1), height: max(2, Int(size.height * ratio) & ~1))
    }

    /// 手机声明的归一化窗口范围换成显示器内的点坐标。
    static func rect(_ region: CGRect, in display: CGSize) -> CGRect {
        CGRect(x: region.minX * display.width, y: region.minY * display.height,
               width: region.width * display.width, height: region.height * display.height).integral
            .intersection(CGRect(origin: .zero, size: display))
    }

    /// 告诉手机该尺寸的画面覆盖显示器的哪一块。`crop` 为 nil 表示整块屏幕。
    static func source(_ crop: CGRect?, display: CGSize, pixels: CGSize) -> HostMessage.VideoSource {
        let covered = crop ?? CGRect(origin: .zero, size: display)
        let frame = CGRect(x: covered.minX / display.width, y: covered.minY / display.height,
                           width: covered.width / display.width, height: covered.height / display.height)
        return .init(frame: frame, pixels: pixels, display: display)
    }
}

struct VideoMode: Equatable {
    private(set) var width, height: Int
    let fps, kbps: Int
    let textPriority: Bool
    let desktopLossless: Bool?
    let bandFrames, bandCells: Bool
    /// 条带按显示器的刷新率采集，不受 fps 限制。其余方式或读不到刷新率时为空。
    let refresh: Int?

    /// 采集范围改变后按实际帧尺寸重建编码会话，帧率、码率与文字优先保持不变。
    func resized(width: Int, height: Int) -> Self {
        var copy = self
        copy.width = width
        copy.height = height
        return copy
    }

    init(source: CGSize, request: DesktopInput, refresh: Double = 0) {
        desktopLossless = request.v == 2 && request.match5K == true ? (request.lossless == true) : nil
        bandFrames = desktopLossless != nil && request.cableOnly == true && request.bandFrames == true
        bandCells = bandFrames && request.bandCells == true
        self.refresh = bandFrames && refresh >= 1 ? Int(refresh.rounded()) : nil
        if desktopLossless != nil {
            width = 5120
            height = 2880
            fps = 60
            kbps = 200_000
            textPriority = false
            return
        }
        let scale = min(2, max(1, request.scale ?? 1))
        // 自动档按整块物理显示器的长边取样，固定档按宽度。手机转屏不改变源方向。
        let longSide = max(source.width, source.height)
        let shortSide = min(source.width, source.height)
        let requested = scale == 2 ? max(request.w ?? 1440, request.h ?? 0) : request.w ?? 1440
        let target = CGFloat(min(3840, max(640, requested)) * scale)
        let ratio = min(2, target / (scale == 2 ? longSide : source.width), 3840 / longSide, 2160 / shortSide)
        width = max(2, Int(source.width * ratio) & ~1)
        height = max(2, Int(source.height * ratio) & ~1)
        textPriority = request.textPriority == true
        fps = min(textPriority ? 30 : 60, max(15, request.fps ?? 30))
        kbps = min(40000, max(1500, request.kbps ?? 12000))
    }
}

/// 弱网逐级降档。手机每次报告拥塞时附带实收视频码率，新目标取实收的 60% 与当前目标的 70% 中较小者，
/// 保证低于链路实际吞吐；健康持续后每次加倍，直至建流码率。低码率时同步降帧，保留单帧清晰度。
struct VideoLadder: Equatable {
    static let floor = 250
    /// 当前及回升路径上的各级目标，栈顶为当前目标。每次 full 弹出一级，空栈即建流码率。
    /// 级数随 videoSettings 回传，手机以此为降档深度，两端始终逐级对应。
    private(set) var levels: [Int] = []
    /// nil 表示未降档，按建流码率编码。
    var kbps: Int? { levels.last }

    /// received 为手机最近一秒实收码率，age 为手机估计的视频积压，output 为本机最近实际编码码率。
    /// constrained 表示手机按系统受限路径（低数据模式）请求节流，始终降一级。
    /// 返回编码设置是否改变；已在下限时不加级。
    mutating func lower(from mode: VideoMode, received: Int?, age: Int? = nil, output: Int? = nil,
                        constrained: Bool = false) -> Bool {
        let current = kbps ?? mode.kbps
        var next = current * 7 / 10
        // 手机一秒没收到视频、本机两秒内也没有产出时，桌面静止，没有在途视频可排空。
        // 往返变长此时降档只会让下一次滚动从低画质开始。本机在产出而手机收不到时仍按拥塞降。
        if !constrained, received == nil, (output ?? 0) == 0 { return false }
        if let received {
            // 实收不低于实际编码码率的九成且没有积压时，链路并未受限，只是往返变长（无线抖动、上行延迟）。
            // 降码率排不掉单纯的时延，只会降低画质，保持当前目标；手机按回传级数同步。
            // 实测：不限速抖动按实收六成降到 950 kbps、30 帧；E04 上行延迟段一路降到 250 kbps，解除后 25 秒内未回到 12000。
            if !constrained, let output, output > 0, received * 10 >= output * 9, (age ?? 0) < 250 { return false }
            next = min(next, received * 6 / 10)
            // 积压 age 毫秒时，要在约两秒内排空，需 (实收 − 目标) × 2000 ≥ age × 实收。
            // 1 Mbps 实测降档前已积压 4 至 6 秒，只降到实收的六成要再排空约十秒。
            if let age, age > 0 { next = min(next, received * max(0, 2000 - age) / 2000) }
        }
        next = max(Self.floor, min(current, next))
        guard next < current else { return false }
        // 一次大幅降档时插入翻倍的回升级，上限取本机实际编码码率与当前目标中较小者。
        // 回升逐级试探链路，不从数百 kbps 一步回到建流码率再次拥塞（2 Mbps 实测回升后 5 秒再拥塞，回显 p95 约 3 秒）。
        // 两秒内没有产出（0）时没有可参考的内容码率，按当前目标。
        let ceiling = min(current, output.flatMap { $0 > 0 ? $0 : nil } ?? current)
        var steps: [Int] = []
        var level = next * 2
        while level < ceiling {
            steps.append(level)
            level *= 2
        }
        levels += steps.reversed() + [next]
        return true
    }

    /// 撤销最近一级，级数归零时回到建流码率。返回编码设置是否改变。
    mutating func raise(to mode: VideoMode) -> Bool {
        levels.popLast() != nil
    }

    func fps(_ mode: VideoMode) -> Int {
        guard let kbps, kbps < 1000 else { return mode.fps }
        return min(mode.fps, kbps >= 500 ? 30 : 15)
    }
}

/// Six closely spaced captures indicate motion. A terminal refinement is one-shot.
struct StillRefinement {
    private var samples = 0
    private var last: Duration?
    private var armed = false
    static let delay: Duration = .milliseconds(350)

    mutating func observe(at time: Duration) -> Bool {
        if let last, time - last > .milliseconds(150) { samples = 0 }
        last = time
        samples = min(6, samples + 1)
        guard samples == 6, !armed else { return false }
        armed = true
        return true
    }

    mutating func fire(at time: Duration) -> Duration? {
        guard armed, let last else { return nil }
        let remaining = Self.delay - (time - last)
        if remaining > .zero { return remaining }
        armed = false
        samples = 0
        return .zero
    }
}

final class HEVCEncoder: @unchecked Sendable {
    /// 采集范围改变时在编码队列上替换，读取一律经过锁。
    private var session: VTCompressionSession?
    var drained: Bool { lock.withLock { inFlight == 0 && deferred == nil } }
    private var codec: VTCompressionSession? { lock.withLock { session } }
    private var current: VideoMode
    /// 当前编码尺寸。按窗口裁剪时与建流尺寸不同。
    var size: (width: Int, height: Int) { lock.withLock { (current.width, current.height) } }
    private let makeSession: (VideoMode, Profile) -> VTCompressionSession?
    enum Profile: String {
        case tiles = "BGRA tiles"
        case immediate = "hardware no delay"
        case parallel = "hardware two in flight"
        case lowLatency = "low latency"
        case system = "system default"

        var specification: CFDictionary? {
            switch self {
            case .immediate, .parallel:
                return [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
            case .lowLatency:
                return [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
                        kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
            case .tiles, .system:
                return nil
            }
        }
    }
    let profile: Profile
    let mode: VideoMode
    // Bound retained capture surfaces to the frame in flight and the newest waiting frame.
    private struct Source: @unchecked Sendable {
        let image: CVPixelBuffer
        let time: CMTime
        let queued: Int
    }
    private let delivery = DispatchQueue(label: "Towa.encoder", qos: .userInteractive)
    private var inFlight = 0
    /// 5K 单张编码约 20 毫秒，两张交错才能达到 60 帧。其余会话一次一张，延迟最低。
    private let depth: Int
    private var pending: Source?
    private var superseded = 0
    private var delayed = 0
    // 降帧只推迟不丢弃：间隔未到的帧暂存，到点仍是最新帧就补编，避免滚动停下后停在旧画面。
    private var ladder = VideoLadder()
    private var legacyReduced = false
    private var interval = 0
    private var nextFrame = 0
    private var deferred: Source?
    /// 最近一次通过节流门（进入编码或待编码）的源帧时刻。
    private var admitted = 0
    private var throttled = 0
    var throttledFrames: Int { lock.withLock { throttled } }
    /// 最近两秒编码产出（主机时刻、字节数），用于估计内容实际需要的码率。
    private var produced: [(Int, Int)] = []
    /// 按当前时刻取最近两秒的产出；样本只在新帧编码完成时清理，桌面静止后旧样本不能再算作产出。
    /// 两秒内没有产出返回 0，样本跨度不足半秒返回 nil。
    var outputKbps: Int? {
        let now = micros()
        return lock.withLock {
            let recent = produced.filter { now - $0.0 <= 2_000_000 }
            guard let first = recent.first, let last = recent.last else { return 0 }
            guard last.0 - first.0 >= 500_000 else { return nil }
            return recent.dropFirst().reduce(0) { $0 + $1.1 } * 8_000 / (last.0 - first.0)
        }
    }
    private var durations = VideoDurations()
    private var workload = VideoWorkload()
    private let micros: @Sendable () -> Int
    private var stopped = false
    private let lock = NSLock()
    private var forced = true
    typealias Output = @Sendable ([Data], @escaping @Sendable () -> Void) -> Void
    private let output: Output
    private let fail: @Sendable () -> Void

    init(mode: VideoMode, micros: @escaping @Sendable () -> Int = { DesktopInput.monotonicMicros },
         prepare: @escaping (VideoMode, Profile) -> VTCompressionSession? = HEVCEncoder.prepareSession,
         output: @escaping Output, fail: @escaping @Sendable () -> Void) throws {
        self.output = output
        self.fail = fail
        self.mode = mode
        self.current = mode
        self.makeSession = prepare
        self.micros = micros
        depth = mode.bandFrames ? 2 : 1
        if mode.desktopLossless == true { profile = .tiles; return }
        // #14 E02 小画面 60 帧实测实时码控在预热后降到约 42 帧。大画面使用相同策略会
        // 增加数据量并降低代码清晰度，故仅在验证过的像素预算内优先尝试零缓存硬件编码。
        let compact = mode.fps == 60 && mode.width * mode.height <= 1280 * 800
        // 低延迟码控使 5K 编码降到每秒约 37 张。雷雳带宽充足，不需要它。
        let profiles: [Profile] = mode.bandFrames ? [.parallel, .lowLatency, .system]
            : compact ? [.immediate, .lowLatency, .system] : [.lowLatency, .system]
        for candidate in profiles {
            if let prepared = prepare(mode, candidate) {
                profile = candidate
                session = prepared
                return
            }
        }
        throw LinkError.missingVideo
    }

    static func prepareSession(_ mode: VideoMode, _ profile: Profile) -> VTCompressionSession? {
        var codec: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(mode.width), height: Int32(mode.height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: profile.specification, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &codec)
        guard status == noErr, let codec else { return nil }
        var settings: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: profile != .immediate,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            // 滚动时定期全帧会堵住同一条 TCP 流的输入回执。保留兜底间隔，恢复和切屏仍主动补帧。
            kVTCompressionPropertyKey_MaxKeyFrameInterval: mode.fps * 10,
            kVTCompressionPropertyKey_ExpectedFrameRate: mode.fps,
            kVTCompressionPropertyKey_AverageBitRate: mode.kbps * 1000
        ]
        // 采集端控制节拍。每次等待当前帧完成后才提交下一帧，编码器不得等待未来帧。
        if profile == .immediate {
            settings[kVTCompressionPropertyKey_MaxFrameDelayCount] = 0
            settings[kVTCompressionPropertyKey_DataRateLimits] = byteLimit(mode, reduced: false)
        }
        guard VTSessionSetProperties(codec, propertyDictionary: settings as CFDictionary) == noErr,
              VTCompressionSessionPrepareToEncodeFrames(codec) == noErr else {
            VTCompressionSessionInvalidate(codec)
            return nil
        }
        return codec
    }

    deinit { if let session { VTCompressionSessionInvalidate(session) } }

    /// 帧尺寸与会话不符时按新尺寸重建会话并恢复当前档位。上一帧已在 `complete` 之后，不会有帧在途。
    private func adopt(width: Int, height: Int) -> Bool {
        let next = lock.withLock { current.resized(width: width, height: height) }
        guard let created = makeSession(next, profile) else { return false }
        let old = lock.withLock { () -> VTCompressionSession? in
            defer {
                session = created
                current = next
                forced = true
            }
            return session
        }
        guard let old else { return false }
        VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(old)
        let restored = lock.withLock { (legacyReduced, ladder) }
        if restored.0 { _ = reduce(true) } else { _ = apply(restored.1) }
        return true
    }

    func requestKeyframe() { lock.withLock { forced = true } }

    var settings: HostMessage.VideoSettings {
        let ladder = currentLadder
        let size = size
        var result = HostMessage.VideoSettings(fps: mode.refresh ?? ladder.fps(mode), width: Double(size.width), height: Double(size.height),
                                               depth: ladder.levels.count)
        var value: CFTypeRef?
        guard let codec else { return result }
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            VTSessionCopyProperty(codec, key: kVTCompressionPropertyKey_AverageBitRate, allocator: nil,
                                  valueOut: UnsafeMutableRawPointer(pointer))
        }
        if status == noErr, let rate = value as? NSNumber {
            result.kbps = rate.intValue / 1000
        }
        return result
    }

    // 必须从建流时启用限制，首次降档时再启用在实测硬件上会成功返回却不限制输出。
    // 正常时给文字关键帧留 50% 余量。弱网时按降档后的目标限制每秒字节数。
    private static func byteLimit(_ mode: VideoMode, reduced: Bool) -> [Int] {
        [mode.kbps * (reduced ? 500 : 1500) / 8, 1]
    }

    /// 旧版手机的单级降档，只发送 low 和 full，不带实收码率。
    func reduce(_ enabled: Bool) -> Bool {
        guard let codec else { return false }
        let bitrate = mode.kbps * (enabled ? 500 : 1000)
        if profile == .immediate {
            let settings: [CFString: Any] = [
                kVTCompressionPropertyKey_AverageBitRate: bitrate,
                kVTCompressionPropertyKey_DataRateLimits: Self.byteLimit(mode, reduced: enabled)
            ]
            guard VTSessionSetProperties(codec, propertyDictionary: settings as CFDictionary) == noErr else { return false }
        } else {
            guard VTSessionSetProperty(codec, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as NSNumber) == noErr else { return false }
        }
        setFrameRate(mode.fps)
        lock.withLock {
            legacyReduced = enabled
            ladder = VideoLadder()
            interval = 0
        }
        return true
    }

    /// 降档期间不做静止补帧，节省带宽。
    var limited: Bool { lock.withLock { legacyReduced || ladder.kbps != nil } }
    var currentLadder: VideoLadder { lock.withLock { ladder } }

    /// 新版手机附带实收码率的降档或回升。返回是否改变了编码设置。
    func step(down: Bool, received: Int?, age: Int? = nil, constrained: Bool = false) -> Bool {
        var next = currentLadder
        let output = outputKbps
        guard down ? next.lower(from: mode, received: received, age: age, output: output, constrained: constrained)
                   : next.raise(to: mode) else { return false }
        return apply(next)
    }

    func apply(_ next: VideoLadder) -> Bool {
        guard let codec else { return false }
        let kbps = next.kbps ?? mode.kbps
        var settings: [CFString: Any] = [kVTCompressionPropertyKey_AverageBitRate: kbps * 1000]
        // 建流时已启用限制，这里只改数值。降档时按目标码率严格限制每秒字节数。
        if profile == .immediate {
            settings[kVTCompressionPropertyKey_DataRateLimits] = next.kbps == nil ? Self.byteLimit(mode, reduced: false) : [kbps * 1000 / 8, 1]
        }
        guard VTSessionSetProperties(codec, propertyDictionary: settings as CFDictionary) == noErr else { return false }
        let fps = next.fps(mode)
        setFrameRate(fps)
        lock.withLock {
            ladder = next
            legacyReduced = false
            interval = fps < mode.fps ? 1_000_000 / fps : 0
        }
        return true
    }

    // 帧率提示失败不影响码率设置。实际帧率由 interval 控制。
    private func setFrameRate(_ fps: Int) {
        guard let codec else { return }
        _ = VTSessionSetProperty(codec, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as NSNumber)
    }

    func encode(_ image: CVPixelBuffer, time: CMTime) {
        submit(Source(image: image, time: time, queued: micros()), gate: true)
    }

    private func submit(_ source: Source, gate: Bool) {
        let start = lock.withLock {
            guard !stopped else { return false }
            // 只接收比已入队帧更新的源帧。退出降帧时仍有延迟帧待释放，更新的源帧可能先入队；
            // 旧帧随后释放会覆盖更新的待编码帧，或以更早的呈现时间送入编码器而失败。
            guard source.queued > admitted else { return false }
            if interval > 0 {
                if gate && source.queued < nextFrame {
                    throttled += 1
                    if deferred == nil {
                        delivery.asyncAfter(deadline: .now() + .microseconds(nextFrame - source.queued)) { [weak self] in
                            self?.releaseDeferred()
                        }
                    }
                    deferred = source
                    return false
                }
                // 留 2 ms 容差，60 帧采集按 30 或 15 帧均匀取样。
                deferred = nil
                nextFrame = max(source.queued, micros()) + interval - 2_000
            }
            admitted = source.queued
            if inFlight == depth {
                delayed += 1
                if pending != nil {
                    superseded += 1
                    workload.supersede()
                }
                pending = source
                return false
            }
            inFlight += 1
            return true
        }
        guard start else { return }
        // 多张在途时，完成回调与采集可能同时送入。统一经编码队列，保持先后次序。
        if depth > 1 { delivery.async { [self] in compress(source) } } else { compress(source) }
    }

    private func releaseDeferred() {
        guard let source = lock.withLock({ () -> Source? in
            defer { deferred = nil }
            return deferred
        }) else { return }
        submit(source, gate: false)
    }

    func stop() {
        lock.withLock {
            stopped = true
            pending = nil
            deferred = nil
        }
    }

    func recordCapture() {
        lock.withLock {
            if workload.captureState != .available { forced = true }
            workload.captured()
        }
    }

    func interruptCapture(_ state: DesktopCaptureState) {
        lock.withLock {
            pending = nil
            workload.interrupted(state)
        }
    }
    func resetRates() { lock.withLock { workload.resetRates() } }

    var pressure: (delayed: Int, superseded: Int, captured: Int, encoded: Int, state: DesktopCaptureState?) {
        lock.withLock { (delayed, superseded, workload.capturedFrames, workload.encodedFrames, workload.captureState) }
    }

    func pong(_ id: Int) -> HostMessage.Pong {
        lock.withLock { workload.pong(id, at: micros()) }
    }

    func recordBands(bytes: Int, duration: Duration) {
        lock.withLock {
            durations.bands.add(Int(duration / .microseconds(1)))
            durations.bandBytes += bytes
            durations.bandPeak = max(durations.bandPeak, bytes)
        }
    }

    var currentDurations: VideoDurations { lock.withLock { durations } }

    /// 由发布方报告 delivery 的分段。三段之和约等于 delivery，口径不变。
    func recordStages(dispatch: Duration, seal: Duration, drain: Duration) {
        func micros(_ value: Duration) -> Int { max(0, Int(value / .microseconds(1))) }
        lock.withLock {
            durations.dispatch.add(micros(dispatch))
            durations.seal.add(micros(seal))
            durations.drain.add(micros(drain))
        }
    }

    func takeDurations() -> VideoDurations {
        lock.withLock {
            defer { durations = VideoDurations() }
            return durations
        }
    }

    private func complete() {
        let next = lock.withLock {
            defer { pending = nil }
            if pending == nil { inFlight -= 1 }
            return pending
        }
        // Run outside the VideoToolbox callback, including synchronous transport completions.
        if let next { delivery.async { [weak self] in self?.compress(next) } }
    }

    private func compress(_ source: Source) {
        let width = CVPixelBufferGetWidth(source.image), height = CVPixelBufferGetHeight(source.image)
        if size != (width, height), !adopt(width: width, height: height) {
            fail()
            return
        }
        guard let key = lock.withLock({ () -> Bool? in
            guard !stopped else { return nil }
            defer { forced = false }
            return forced
        }) else { return }
        let properties = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let queued = source.queued
        let began = lock.withLock {
            let start = micros()
            durations.waiting.add(start - queued)
            workload.begin(at: start)
            return start
        }
        guard let codec else { fail(); return }
        let status = VTCompressionSessionEncodeFrame(codec, imageBuffer: source.image, presentationTimeStamp: source.time,
            duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            let encoded = self.micros()
            guard status == noErr, let sample,
                  let packets = try? Self.packets(sample, queued: queued, encoded: encoded) else {
                self.fail()
                return
            }
            self.lock.withLock {
                self.durations.encoding.add(encoded - began)
                self.workload.encoded(at: encoded)
                self.produced.append((encoded, packets.reduce(0) { $0 + $1.count }))
                self.produced.removeAll { encoded - $0.0 > 2_000_000 }
            }
            self.output(packets) { [weak self] in
                guard let self else { return }
                let delivered = self.micros()
                self.lock.withLock {
                    self.durations.delivery.add(delivered - encoded)
                    self.workload.written(at: delivered)
                }
                self.complete()
            }
        }
        if status != noErr { fail() }
    }

    private static func packets(_ sample: CMSampleBuffer, queued: Int, encoded: Int) throws -> [Data] {
        guard let block = sample.dataBuffer, let format = sample.formatDescription else { throw LinkError.missingVideo }
        let key = sample.sampleAttachments.first?[.notSync] as? Bool != true
        var packets: [Data] = []
        if key {
            var header = Data([2, 3])
            for i in 0..<3 {
                var bytes: UnsafePointer<UInt8>?
                var length = 0
                let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i,
                    parameterSetPointerOut: &bytes, parameterSetSizeOut: &length,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard status == noErr, let bytes, let size = UInt16(exactly: length) else { throw LinkError.malformed }
                withUnsafeBytes(of: size.bigEndian) { header.append(contentsOf: $0) }
                header.append(bytes, count: length)
            }
            packets.append(header)
        }
        let count = CMBlockBufferGetDataLength(block)
        var packet = Data(count: count + 18)
        packet[0] = 1
        packet[1] = key ? 1 : 0
        withUnsafeBytes(of: UInt64(queued).bigEndian) { packet.replaceSubrange(2..<10, with: $0) }
        withUnsafeBytes(of: UInt64(encoded).bigEndian) { packet.replaceSubrange(10..<18, with: $0) }
        let status = packet.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: bytes.baseAddress!.advanced(by: 18))
        }
        guard status == noErr else { throw LinkError.malformed }
        packets.append(packet)
        return packets
    }
}

/// 空白或暂停事件可能没有像素缓冲。静止桌面可复用上一帧，整屏中断必须等到新的完整帧。
struct ScreenFrameCache<Image> {
    private(set) var latest: Image?

    mutating func receive(_ status: SCFrameStatus, image: Image?) -> DesktopCaptureState? {
        let state: DesktopCaptureState
        switch status {
        case .complete:
            guard let image else { return nil }
            latest = image
            return .available
        case .blank: state = .blank
        case .suspended: state = .suspended
        case .stopped: state = .stopped
        case .started, .idle: return nil
        @unknown default: return nil
        }
        latest = nil
        return state
    }
}

/// 只在导航变化时读取当前显示器 Y 平面上的按钮中心。输出不含背景色或完整画面。
enum NavigationGlyph {
    static func read(_ image: CVPixelBuffer, bounds: CGRect, buttons: [String: CGRect]) -> [String: Data] {
        guard !bounds.isEmpty, CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return [:] }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return [:] }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let width = CVPixelBufferGetWidthOfPlane(image, 0), height = CVPixelBufferGetHeightOfPlane(image, 0)
        let sx = CGFloat(width) / bounds.width, sy = CGFloat(height) / bounds.height
        return buttons.compactMapValues { frame in
            guard bounds.contains(frame) else { return nil }
            let side = min(80, Int(min(frame.width * sx, frame.height * sy) * 0.80))
            let x = Int(((frame.midX - bounds.minX) * sx).rounded()) - side / 2
            let y = Int(((frame.midY - bounds.minY) * sy).rounded()) - side / 2
            guard side >= 16, x >= 0, y >= 0, x + side <= width, y + side <= height else { return nil }
            var values = [UInt8]()
            values.reserveCapacity(side * side)
            for row in y..<(y + side) {
                let start = base.advanced(by: row * stride + x).assumingMemoryBound(to: UInt8.self)
                values.append(contentsOf: UnsafeBufferPointer(start: start, count: side))
            }
            return mask(values, side: side)
        }
    }

    static func mask(_ values: [UInt8], side: Int) -> Data? {
        guard (16...80).contains(side), values.count == side * side else { return nil }
        let edge = (Array(values.prefix(side)) + values.suffix(side)).sorted()
        let background = Int(edge[side])
        let contrast = values.map { abs(Int($0) - background) }
        guard let peak = contrast.max(), peak >= 32 else { return nil }
        let threshold = max(6, peak / 8)
        let ink = contrast.count { $0 > threshold }
        // 背景、残缺图案和大块遮挡都退回原按钮名称。
        guard ink > values.count / 60, ink < values.count / 2,
              edge.count(where: { abs(Int($0) - background) > threshold }) < side / 3 else { return nil }
        return Data(contrast.map { UInt8(max(0, $0 - threshold) * 255 / (peak - threshold)) })
    }
}

/// 由串行的采集回调提交，编码队列取走最新帧。每次中断都切断前后的合并范围。
struct CaptureBatch<Value: Sendable> {
    private var latest = OSAllocatedUnfairLock<Value?>(initialState: nil)

    mutating func submit(_ value: Value, complete: Bool) -> (@Sendable () -> Value?)? {
        guard complete else {
            latest = OSAllocatedUnfairLock(initialState: nil)
            return { value }
        }
        let schedule = latest.withLock { slot in
            defer { slot = value }
            return slot == nil
        }
        guard schedule else { return nil }
        return { [latest] in
            latest.withLock { slot in
                defer { slot = nil }
                return slot
            }
        }
    }
}

final class ScreenStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "Towa.screen", qos: .userInteractive)
    let encoder: HEVCEncoder
    let bounds: CGRect
    private let fail: @Sendable (LinkLifetime.Reason) -> Void
    private var stream: SCStream?
    private let config = SCStreamConfiguration()
    let sound: SystemSound
    private(set) var soundAvailable = false
    @MainActor private var audioChange: Task<Void, Never>?

    @MainActor func setSound(_ id: Int?, opus: Bool, reply: @escaping @MainActor (Bool) -> Void) {
        sound.enable(nil)
        audioChange?.cancel()
        audioChange = Task { [weak self, previous = audioChange] in
            await previous?.value
            guard !Task.isCancelled, let self, let stream else { return }
            config.capturesAudio = id != nil
            do {
                try await stream.updateConfiguration(config)
                guard !Task.isCancelled else { return }
                sound.enable(id, opus: opus)
                reply(true)
            } catch {
                if !Task.isCancelled { reply(false) }
            }
        }
    }
    // Accessed only on the serial capture queue. Keep one surface for a repair on a still desktop.
    private var frames = ScreenFrameCache<CVPixelBuffer>()
    /// 各输出尺寸对应的全局点坐标范围，供导航按钮取样换算。仅在采集队列访问。
    private var regions: [Int: CGRect] = [:]
    private let fullResolution: SCCaptureResolutionType
    private let fullSourceRect: CGRect
    /// 当前裁剪范围（显示器内的点坐标），nil 为整屏。仅在主线程访问。
    @MainActor private(set) var crop: CGRect?

    private static func key(_ width: Int, _ height: Int) -> Int { width << 16 | height }

    /// 返回裁剪后的输出像素。调用方先把范围告诉手机，再调用 `setCrop`。
    @MainActor func pixels(for crop: CGRect?) -> CGSize {
        guard let crop else { return CGSize(width: encoder.mode.width, height: encoder.mode.height) }
        return CaptureCrop.pixels(for: crop.size)
    }

    /// 只采集显示器内的 `crop` 范围并按原生倍率输出；nil 恢复整屏。编码器按新帧尺寸自行重建。
    @MainActor func setCrop(_ crop: CGRect?) {
        guard crop != self.crop, let stream else { return }
        self.crop = crop
        let pixels = pixels(for: crop)
        config.sourceRect = crop ?? fullSourceRect
        config.captureResolution = crop == nil ? fullResolution : .best
        config.width = Int(pixels.width)
        config.height = Int(pixels.height)
        let region = crop.map { $0.offsetBy(dx: bounds.minX, dy: bounds.minY) } ?? bounds
        queue.async { [weak self] in
            self?.regions[Self.key(Int(pixels.width), Int(pixels.height))] = region
        }
        let config = config
        // 失败时保持原范围继续推流；手机收到的帧尺寸不变，仍按原声明显示。
        Task { try? await stream.updateConfiguration(config) }
    }
    private var viewerPaused = false

    func navigationGlyphs(_ buttons: [String: CGRect]) async -> [String: Data] {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, !viewerPaused, let image = frames.latest else {
                    continuation.resume(returning: [:])
                    return
                }
                let region = regions[Self.key(CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))] ?? bounds
                continuation.resume(returning: NavigationGlyph.read(image, bounds: region, buttons: buttons))
            }
        }
    }

    func setViewerPaused(_ paused: Bool) {
        encoder.resetRates()
        queue.async { [weak self] in
            self?.viewerPaused = paused
            self?.resetDelivery()
        }
    }

    // 以下状态仅由采集队列访问。
    private let bands: BandDelivery?
    private let tiles: TileDelivery?
    private var revision = 0

    private func resetDelivery() {
        bands?.reset()
        cancelTiles()
    }

    private func cancelTiles() {
        revision += 1
        tiles?.reset()
    }

    private func refine(_ ticket: Int, after delay: Int) {
        queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            guard let self, revision == ticket, !viewerPaused, let image = frames.latest else { return }
            guard encoder.drained else { refine(ticket, after: 20); return }
            tiles?.submit(DesktopPixels(buffer: image))
        }
    }

    private func deliver(_ image: CVPixelBuffer, time: CMTime) {
        if let strict = encoder.mode.desktopLossless {
            guard CVPixelBufferGetWidth(image) == DesktopTiles.width, CVPixelBufferGetHeight(image) == DesktopTiles.height
                else { fail(.encodingFailed); return }
            if let bands { bands.submit(image, time: time); return }
            if strict { tiles?.submit(DesktopPixels(buffer: image)); return }
            cancelTiles()
            refine(revision, after: 250)
        }
        encoder.encode(image, time: time)
    }

    private var refinement = StillRefinement()
    private let textPriority: Bool
    private let origin = ContinuousClock.now

    func setReduced(_ enabled: Bool) -> Bool { encoder.reduce(enabled) }

    private func scheduleRefinement(after delay: Duration) {
        queue.asyncAfter(deadline: .now() + delay / .seconds(1)) { [weak self] in
            guard let self, let image = self.frames.latest,
                  let remaining = self.refinement.fire(at: ContinuousClock.now - self.origin) else { return }
            if remaining > .zero {
                self.scheduleRefinement(after: remaining)
            } else if !self.encoder.limited && !self.viewerPaused {
                self.encoder.encode(image, time: CMClockGetTime(CMClockGetHostTimeClock()))
            }
        }
    }
    private var firstBuffer: (@Sendable () -> Void)?

    func acknowledge(_ id: Int) { tiles?.acknowledge(id) }

    func acknowledgeBands(_ id: Int) {
        queue.async { [weak self] in
            guard let self, !viewerPaused else { return }
            bands?.acknowledge(id)
        }
    }

    func repair() {
        queue.async { [weak self] in
            guard let self else { return }
            self.resetDelivery()
            self.encoder.requestKeyframe()
            if !self.viewerPaused, let image = self.frames.latest {
                self.deliver(image, time: CMClockGetTime(CMClockGetHostTimeClock()))
            }
        }
    }

    init(display: SCDisplay, bounds: CGRect, encoder: HEVCEncoder, sound: SystemSound, output: @escaping HEVCEncoder.Output, firstBuffer: @escaping @Sendable () -> Void,
         fail: @escaping @Sendable (LinkLifetime.Reason) -> Void) throws {
        self.sound = sound
        self.firstBuffer = firstBuffer
        self.bounds = bounds
        self.encoder = encoder
        let mode = encoder.mode
        bands = mode.bandFrames ? BandDelivery(queue: queue, strict: mode.desktopLossless == true, splits: mode.bandCells, actions: .init(
            publish: { output($0) {} }, video: { encoder.encode($0, time: $1) }, drained: { encoder.drained },
            encoded: { encoder.recordBands(bytes: $0, duration: $1) }, fail: { fail(.encodingFailed) })) : nil
        tiles = mode.bandFrames ? nil : mode.desktopLossless.map { TileDelivery(strict: $0, output: output, fail: { fail(.encodingFailed) }) }
        textPriority = mode.textPriority
        self.fail = fail
        let defaults = SCStreamConfiguration()
        fullResolution = mode.textPriority ? .best : defaults.captureResolution
        fullSourceRect = defaults.sourceRect
        super.init()
        if mode.textPriority { config.captureResolution = .best }
        config.width = mode.width
        config.height = mode.height
        config.minimumFrameInterval = mode.bandFrames ? .zero : CMTime(value: 1, timescale: CMTimeScale(mode.fps))
        if mode.desktopLossless != nil {
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
            config.captureResolution = .best
        } else { config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
        config.queueDepth = 4
        config.showsCursor = true
        config.capturesAudio = false
        config.sampleRate = DesktopSound.rate
        config.channelCount = 1
        config.excludesCurrentProcessAudio = true
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let capture = SCStream(filter: filter, configuration: config, delegate: self)
        let samples = mode.bandFrames ? DispatchQueue(label: "Towa.samples", qos: .userInteractive) : queue
        try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: samples)
        do {
            try capture.addStreamOutput(sound, type: .audio, sampleHandlerQueue: DispatchQueue(label: "Towa.sound"))
            soundAvailable = true
        } catch { soundAvailable = false }
        stream = capture
    }

    func start() async throws { try await stream?.startCapture() }
    @MainActor func stop() {
        setViewerPaused(true)
        encoder.stop()
        sound.enable(nil)
        audioChange?.cancel()
        stream?.stopCapture { _ in }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { fail(.captureStopped) }
    // 采集表面在编码结束前只读。仅 screen 的串行 sampleHandlerQueue 修改 batch。
    private struct Capture: @unchecked Sendable {
        let status: SCFrameStatus
        let image: CVPixelBuffer?
        let time: CMTime
    }
    private var batch = CaptureBatch<Capture>()

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw),
              status != .idle, status != .started else { return }
        let sample = Capture(status: status, image: sampleBuffer.imageBuffer, time: sampleBuffer.presentationTimeStamp)
        guard bands != nil else { receive(sample); return }
        guard let take = batch.submit(sample, complete: status == .complete) else { return }
        queue.async { [weak self] in
            if let next = take() { self?.receive(next) }
        }
    }

    private func receive(_ sample: Capture) {
        guard let state = frames.receive(sample.status, image: sample.image) else { return }
        guard let image = frames.latest else {
            refinement = StillRefinement()
            resetDelivery()
            encoder.interruptCapture(state)
            return
        }
        encoder.recordCapture()
        firstBuffer?()
        firstBuffer = nil
        guard !viewerPaused else { return }
        deliver(image, time: sample.time)
        if textPriority, refinement.observe(at: ContinuousClock.now - origin) {
            scheduleRefinement(after: StillRefinement.delay)
        }
    }
}
