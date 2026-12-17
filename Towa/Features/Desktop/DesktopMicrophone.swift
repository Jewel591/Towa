import AVFoundation
import Foundation
import Observation
import Synchronization

@MainActor struct MicrophoneSource {
    let permission: () async -> Bool
    let start: () throws -> (Double, AsyncStream<Data>)
    let stop: () -> Void

    static func configure(_ session: AVAudioSession) throws {
        try session.setCategory(.playAndRecord, mode: .voiceChat,
                                options: [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP])
    }

    static func live() -> Self {
        let capture = MicCapture()
        return Self(permission: { await AVAudioApplication.requestRecordPermission() },
                    start: capture.start, stop: capture.stop)
    }
}

@MainActor private final class MicCapture {
    private var engine: AVAudioEngine?
    private var continuation: AsyncStream<Data>.Continuation?
    private var observer: Task<Void, Never>?

    func start() throws -> (Double, AsyncStream<Data>) {
        let session = AVAudioSession.sharedInstance()
        try MicrophoneSource.configure(session)
        try session.setPreferredSampleRate(48_000)
        try session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        // 语音处理会重新协商输入格式，连接采集节点前先开启。
        try input.setVoiceProcessingEnabled(true)
        input.isVoiceProcessingAGCEnabled = true
        let format = input.outputFormat(forBus: 0)
        #if DEBUG
        LinkTrace.shared.record("mic processing \(input.isVoiceProcessingEnabled) agc \(input.isVoiceProcessingAGCEnabled) route \(session.currentRoute.inputs.first?.portType.rawValue ?? "-")")
        #endif
        guard format.channelCount > 0, format.sampleRate > 0, format.commonFormat == .pcmFormatFloat32,
              !format.isInterleaved else { throw MicEncoder.Failure.format }
        let (stream, sink) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(8))
        continuation = sink
        let received = InputActivity()
        let node = Self.sinkNode(sink, received: received)
        engine.attach(node)
        engine.connect(input, to: node, format: format)
        try engine.start()
        observer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if !engine.isRunning || !received.active.exchange(false, ordering: .relaxed) {
                    #if DEBUG
                    LinkTrace.shared.record("mic input stopped")
                    #endif
                    sink.finish()
                    return
                }
            }
        }
        return (format.sampleRate, stream)
    }

    nonisolated private final class InputActivity: Sendable {
        let active = Atomic<Bool>(false)
    }

    nonisolated private static func sinkNode(_ sink: AsyncStream<Data>.Continuation,
                                             received: InputActivity) -> AVAudioSinkNode {
        AVAudioSinkNode { _, frames, buffers in
            let first = buffers.pointee.mBuffers
            if let data = first.mData, frames > 0 {
                received.active.store(true, ordering: .relaxed)
                sink.yield(Data(bytes: data, count: min(Int(first.mDataByteSize), Int(frames) * 4)))
            }
            return noErr
        }
    }

    func stop() {
        observer?.cancel()
        observer = nil
        continuation?.finish()
        continuation = nil
        engine?.stop()
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

nonisolated enum MicPurpose: String, Sendable { case forward, dictate, weType }

nonisolated protocol MicrophoneLink: Sendable {
    func beginMic(id: Int, purpose: MicPurpose) async throws -> AsyncStream<Bool>
    func sendMic(_ packet: MicPacket) async throws
    func endMic(id: Int) async
}

@MainActor @Observable final class DesktopMicrophone {
    enum State { case off, starting, waiting, on }
    private(set) var state = State.off
    private(set) var purpose = MicPurpose.forward
    var startedForDictation: Bool { purpose == .dictate }
    let meter = MicMeter()
    var failed = false
    var remoteFailed = false
    private let source: MicrophoneSource
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var capture: Task<Void, Never>?
    @ObservationIgnored private var request: Int?

    init(source: MicrophoneSource) { self.source = source }

    func start(client: any MicrophoneLink, purpose: MicPurpose = .forward) {
        guard state == .off, task == nil else { return }
        failed = false
        remoteFailed = false
        self.purpose = purpose
        state = .starting
        let id = DesktopInput.monotonicMicros
        request = id
        task = Task {
            defer {
                stopCapture()
                state = .off
                request = nil
                self.purpose = .forward
                task = nil
            }
            guard await source.permission() else { failed = !Task.isCancelled; return }
            guard !Task.isCancelled else { return }
            do {
                let demand = try await client.beginMic(id: id, purpose: purpose)
                for await listening in demand {
                    if Task.isCancelled { break }
                    if !listening {
                        stopCapture()
                        state = .waiting
                    } else if capture == nil {
                        do { try startCapture(client: client) }
                        catch { failed = true; break }
                    }
                }
                if !Task.isCancelled && !failed { remoteFailed = true }
                stopCapture()
                await client.endMic(id: id)
            } catch {
                if !Task.isCancelled { remoteFailed = true }
            }
        }
    }

    func requestDictation(send: ([DesktopInput]) -> Void) {
        guard let request, purpose == .forward, state == .on || state == .waiting else { return }
        purpose = .dictate
        send([DesktopInput(t: "dictate", t0: request)])
    }

    func stop() {
        task?.cancel()
        stopCapture()
        state = .off
    }

    private func stopCapture() {
        capture?.cancel()
        capture = nil
        if state == .on { source.stop(); state = .waiting }
        meter.level = 0
    }

    private func startCapture(client: any MicrophoneLink) throws {
        state = .on
        let (rate, stream) = try source.start()
        capture = Task {
            do { try await Self.forward(rate: rate, stream: stream, client: client, meter: meter) }
            catch { /* A failed audio stream terminates only the microphone request. */ }
            if !Task.isCancelled { failed = true; stop() }
        }
    }

    @concurrent private static func forward(rate: Double, stream: AsyncStream<Data>, client: any MicrophoneLink,
                                             meter: MicMeter) async throws {
        var level = MicLevel()
        let encoder = try MicEncoder(rate: rate)
        var sent = 0
        #if DEBUG
        LinkTrace.shared.record("mic start rate \(Int(rate))")
        defer { LinkTrace.shared.record("mic stop packets \(sent)") }
        #endif
        for await samples in stream {
            try Task.checkCancellation()
            if let peak = level.consume(samples, rate: rate) { await meter.update(peak) }
            let packets = try encoder.encode(samples)
            let now = UInt64(Date().timeIntervalSince1970 * 1_000_000)
            for (index, data) in packets.enumerated() {
                try Task.checkCancellation()
                let stamp = now - UInt64(packets.count - index - 1) * 10_000
                try await client.sendMic(MicPacket(opus: data, micros: stamp))
                sent += 1
                #if DEBUG
                if sent == 1 || sent.isMultiple(of: 500) { LinkTrace.shared.record("mic packets \(sent)") }
                #endif
            }
        }
    }
}

nonisolated struct MicLevel {
    private var peak: Float = 0
    private var count = 0

    // 合并约 100 ms 的峰值。只把电平送给 UI，不保留音频。
    mutating func consume(_ samples: Data, rate: Double) -> Float? {
        samples.withUnsafeBytes { bytes in
            for value in bytes.bindMemory(to: Float.self) { peak = max(peak, abs(value)) }
        }
        count += samples.count / MemoryLayout<Float>.size
        guard Double(count) >= rate / 10 else { return nil }
        defer { count = 0; peak = 0 }
        return peak
    }

    static func normalized(_ peak: Float) -> Double {
        min(1, max(0, (20 * log10(max(0.0001, Double(peak))) + 60) / 60))
    }
}

@MainActor @Observable final class MicMeter {
    var level: Double = 0

    #if DEBUG
    @ObservationIgnored private var count = 0
    @ObservationIgnored private var maximum: Float = 0
    #endif

    func update(_ peak: Float) {
        level = MicLevel.normalized(peak)
        #if DEBUG
        maximum = max(maximum, peak)
        count += 1
        if count == 20 {
            LinkTrace.shared.record("mic peak dBFS \(Int(20 * log10(max(0.0001, maximum))))")
            count = 0
            maximum = 0
        }
        #endif
    }
}
