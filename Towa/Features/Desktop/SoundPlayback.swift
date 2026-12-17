import AVFoundation
import Combine
import Observation
import SwiftUI

@MainActor struct SoundRenderer {
    let start: () throws -> Void
    let play: (DesktopSound) -> Void
    let stop: () -> Void
    var engineID: () -> ObjectIdentifier? = { nil }
    var running: () -> Bool = { true }
    var externalOutput: () -> Bool = { false }

    static func live() -> Self {
        let output = SoundOutput()
        return Self(start: output.start, play: output.play, stop: output.stop,
                    engineID: { output.engine.map(ObjectIdentifier.init) },
                    running: { output.engine?.isRunning == true },
                    externalOutput: {
                        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
                            $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver
                        }
                    })
    }
}

@MainActor final class SoundOutput {
    private(set) var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var queue: SoundQueue?
    private let format = AVAudioFormat(standardFormatWithSampleRate: Double(DesktopSound.rate), channels: 1)!

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        self.engine = engine
        self.player = player
        try engine.start()
        player.play()
    }

    func play(_ sound: DesktopSound) {
        guard let player, engine?.isRunning == true,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sound.count)),
              let channel = pcm.floatChannelData?[0] else { return }
        if queue == nil { queue = SoundQueue(id: sound.id) }
        guard queue?.enqueue(sound) == true else { return }
        pcm.frameLength = pcm.frameCapacity
        sound.decode(into: channel)
        // Count only buffers awaiting rendering. Bluetooth device latency is outside this queue.
        player.scheduleBuffer(pcm, completionCallbackType: .dataRendered) { [weak self, id = sound.id, count = sound.count] _ in
            Task { @MainActor in self?.queue?.played(count, id: id) }
        }
    }

    func stop() {
        queue = nil
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

@MainActor @Observable final class SoundPlayback {
    enum Pause: Hashable { case input, display, interruption, output }
    private let renderer: SoundRenderer
    private(set) var request: Int?
    private(set) var playing = false
    private(set) var enabled = false
    private var pauses = Set<Pause>()
    var waitingForInput: Bool { pauses.contains(.input) }
    private var external = false
    private(set) var outputRevision = 0
    var failed = false

    init(renderer: SoundRenderer) { self.renderer = renderer }

    func begin(id: Int) -> DesktopInput {
        enabled = true
        request = id
        failed = false
        // 声明可解码 Opus。旧主机忽略 kind，继续发送 PCM。
        return DesktopInput(t: "sound", kind: SoundOpusPacket.request, down: true, t0: id)
    }

    func accept(_ reply: DesktopUpdate) -> DesktopInput? {
        guard reply.t == "sound", let request, reply.t0 == request, !playing else { return nil }
        do {
            guard reply.kind == "on" else { throw LinkError.rejected }
            try renderer.start()
            playing = true
            // 音频会话停用期间可能收不到耳机拔出通知。重新启用后、首包播放前再检查一次。
            let current = renderer.externalOutput()
            if external && !current { return end() }
            external = current
            return nil
        } catch {
            if reply.kind == "on" { renderer.stop() }
            failed = true
            return end()
        }
    }

    func receive(_ packet: DesktopSound) {
        guard playing, request == packet.id else { return }
        renderer.play(packet)
    }

    /// 每次恢复都重新握手，旧请求的尾包不会混入新音频设备。
    func pause(_ reason: Pause) -> DesktopInput? {
        guard enabled else { return nil }
        pauses.insert(reason)
        return closeRequest()
    }

    func resume(_ reason: Pause, id: Int) -> DesktopInput? {
        guard enabled, pauses.remove(reason) != nil, pauses.isEmpty, request == nil else { return nil }
        return begin(id: id)
    }

    func handle(_ event: SoundEvent, id: Int) -> DesktopInput? {
        guard enabled else { return nil }
        switch event {
        case .removed, .reset: return end()
        case .attached:
            if playing { external = renderer.externalOutput() }
            return nil
        case .interrupted: return pause(.interruption)
        case .ended(let permitted):
            guard pauses.contains(.interruption) else { return nil }
            return permitted ? resume(.interruption, id: id) : end()
        case .configuration(let engine):
            guard playing, renderer.engineID() == engine, !renderer.running() else { return nil }
            outputRevision += 1
            return pause(.output)
        }
    }

    @discardableResult func end() -> DesktopInput? {
        enabled = false
        external = false
        pauses.removeAll()
        return closeRequest()
    }

    private func closeRequest() -> DesktopInput? {
        guard let request else { return nil }
        self.request = nil
        if playing { renderer.stop() }
        playing = false
        return DesktopInput(t: "sound", down: false, t0: request)
    }
}

nonisolated enum SoundEvent: Sendable, Equatable {
    case interrupted, ended(Bool), removed, attached, reset, configuration(ObjectIdentifier)

    // 系统音频线程只解析事件。后续播放器状态变化全部在主队列处理。
    static func events(_ center: NotificationCenter) -> AnyPublisher<SoundEvent, Never> {
        let names = [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
                     AVAudioSession.mediaServicesWereResetNotification, .AVAudioEngineConfigurationChange]
        return Publishers.MergeMany(names.map { center.publisher(for: $0) })
            .compactMap { note -> SoundEvent? in
                switch note.name {
                case AVAudioSession.routeChangeNotification:
                    guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else { return nil }
                    switch AVAudioSession.RouteChangeReason(rawValue: raw) {
                    case .oldDeviceUnavailable: return .removed
                    case .newDeviceAvailable, .override: return .attached
                    default: return nil
                    }
                case AVAudioSession.interruptionNotification:
                    guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                          let type = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
                    if type == .began { return .interrupted }
                    let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    return .ended(AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
                case .AVAudioEngineConfigurationChange:
                    guard let engine = note.object as? AVAudioEngine else { return nil }
                    return .configuration(ObjectIdentifier(engine))
                default: return .reset
                }
            }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }
}

struct SoundLifecycle: ViewModifier {
    @Bindable var playback: SoundPlayback
    let send: (DesktopInput) -> Void

    func body(content: Content) -> some View {
        content
            .task(id: playback.request) {
                guard let id = playback.request else { return }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                if playback.request == id && !playback.playing {
                    playback.failed = true
                    if let command = playback.end() { send(command) }
                }
            }
            .onReceive(SoundEvent.events(.default)) { event in
                if let command = playback.handle(event, id: DesktopInput.monotonicMicros) { send(command) }
            }
            .task(id: playback.outputRevision) {
                guard playback.outputRevision > 0 else { return }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                if let command = playback.resume(.output, id: DesktopInput.monotonicMicros) { send(command) }
            }
            .alert("Mac audio is unavailable.", isPresented: $playback.failed) {
                Button("OK", role: .cancel) {}
            }
    }
}
