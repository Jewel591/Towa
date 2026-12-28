import Foundation

/// 声音与麦克风：向手机转发 Mac 声音、接收手机麦克风、手机语音输入（听写与按住说话）。
@MainActor final class AudioHandler {
    private unowned let session: any HostSessionState
    private let input: RemoteInput
    private let device: () -> MicrophoneDevice?
    let phoneVoice: PhoneVoiceSource?
    private let outputDevice: () -> SoundRoute.Output?
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let record: (String) -> Void
    private let changed: () -> Void

    /// 手机当前开启声音的请求编号。开启时记下输出设备，关闭时写入期间的设备变化。
    private(set) var soundRequest: Int? {
        didSet {
            if oldValue == nil && soundRequest != nil {
                soundRoute = SoundRoute(outputDevice())
            } else if oldValue != nil && soundRequest == nil, var route = soundRoute {
                _ = route.observe(outputDevice())
                record(route.summary)
                soundRoute = nil
            }
        }
    }
    private var soundRoute: SoundRoute?
    private var mic: MicrophoneBridge?
    private var micMonitor: Task<Void, Never>?
    private var speech: PhoneVoice?

    var microphoneInstalled: Bool { device() != nil }
    var microphoneInUse: Bool { mic != nil }
    /// 按住说话正按着输入法的语音键。焦点变化时须先松开。
    var holdsVoiceKey: Bool { speech?.held != nil }

    init(session: any HostSessionState, input: RemoteInput, device: @escaping () -> MicrophoneDevice?,
         phoneVoice: PhoneVoiceSource?, outputDevice: @escaping () -> SoundRoute.Output?,
         clock: @escaping @Sendable () -> ContinuousClock.Instant,
         record: @escaping (String) -> Void, changed: @escaping () -> Void) {
        self.session = session
        self.input = input
        self.device = device
        self.phoneVoice = phoneVoice
        self.outputDevice = outputDevice
        self.clock = clock
        self.record = record
        self.changed = changed
    }

    /// 声音、麦克风与听写请求。allowsMic 已包含控制权，displayReady 为显示器已确认且未在切换。
    func handle(_ message: ViewerMessage, _ turn: ViewerTurn, allowsSound: Bool, allowsMic: Bool, displayReady: Bool) {
        switch message {
        case .microphone(let requestID, let active, let modeName):
            guard let id = requestID else { return }
            if active == true {
                let mode = modeName.flatMap(PhoneVoice.Mode.init(rawValue:))
                guard session.canControl, displayReady, modeName == nil || mode != nil else {
                    turn.peer.control(.microphone(requestID: id, state: "failed"))
                    return
                }
                startMic(id: id, peer: turn.peer, mode: mode, allowed: allowsMic)
            }
            else if mic?.request == id { endMic() }
        case .dictate(let requestID):
            guard turn.interactive, let mic, requestID == mic.request, speech == nil, let phoneVoice else { return }
            speech = PhoneVoice(.dictate, source: phoneVoice, now: clock())
        case .sound(let requestID, let state, let codec):
            let screen = turn.screen
            guard let id = requestID, allowsSound, turn.currentGeneration, screen.soundAvailable else { return }
            let enable = state == true
            guard enable || soundRequest == id else { return }
            soundRequest = enable ? id : nil
            // 新版手机以 kind "opus" 请求压缩声音。旧版手机不带该字段，继续收 PCM。
            let opus = enable && codec == SoundOpusPacket.request
            screen.setSound(soundRequest, opus: opus) { [weak self, weak peer = turn.peer, weak screen] success in
                guard let self, let peer, let screen, self.session.link === peer, self.session.capture === screen else { return }
                if !success { self.soundRequest = nil }
                let kind = success ? (enable ? "on" : "off") : "failed"
                self.record("sound " + kind + (enable && success ? (opus ? " opus" : " pcm") : ""))
                peer.control(.sound(requestID: id, state: kind))
            }
        default:
            break
        }
    }

    /// 手机麦克风数据。解码失败即结束本次麦克风。
    func receive(_ packet: MicPacket, allowed: Bool) {
        guard allowed, let mic else { return }
        do { try mic.receive(packet) } catch { endMic(failed: true) }
    }

    /// 关闭正在转发的声音。返回原本是否开启。
    @discardableResult func stopSound(on capture: (any HostCapture)?) -> Bool {
        guard soundRequest != nil else { return false }
        soundRequest = nil
        capture?.setSound(nil, opus: false) { _ in }
        return true
    }

    /// 采集流已停止或连接结束，只清除请求，不再通知旧采集流。
    func forgetSound() { soundRequest = nil }

    func recordMicrophone() {
        if let mic { record(mic.diagnostics()) }
    }

    func observeOutput() {
        if soundRoute?.observe(outputDevice()) == true, let route = soundRoute { record(route.summary) }
    }

    func endMic(failed: Bool = false) {
        micMonitor?.cancel()
        micMonitor = nil
        guard let mic else { return }
        self.mic = nil
        if let key = speech?.held { input.voiceKey(key, down: false) }
        speech = nil
        session.workspace?.endVoiceDictation()
        record(mic.diagnostics())
        if !mic.stop() { record("mic restore failed") }
        session.link?.control(.microphone(requestID: mic.request, state: failed ? "failed" : "off"))
        changed()
    }

    private func startMic(id: Int, peer: HostLink, mode: PhoneVoice.Mode?, allowed: Bool) {
        guard mic == nil, allowed, let device = device(),
              let bridge = try? MicrophoneBridge(device: device, request: id) else {
            peer.control(.microphone(requestID: id, state: "failed"))
            return
        }
        mic = bridge
        if let mode {
            guard let phoneVoice else { endMic(failed: true); return }
            speech = PhoneVoice(mode, source: phoneVoice, now: clock())
        }
        changed()
        micMonitor = Task { [weak self, weak peer, weak bridge] in
            while !Task.isCancelled {
                guard let self, let peer, let bridge, self.session.link === peer, self.mic === bridge else { return }
                do {
                    if let speech = self.speech {
                        guard self.session.workspace?.permitsFocusedWindow() == true && !self.session.displaySwitching else {
                            self.endMic(failed: true)
                            return
                        }
                        switch speech.step(now: self.clock(), decoded: bridge.decoded, device: bridge.deviceID,
                                           isDefault: bridge.selected, consuming: bridge.consuming) {
                        case .wait: break
                        case .dictate: self.session.workspace?.beginVoiceDictation(id: id)
                        case .hold(let key): self.input.voiceKey(key, down: true)
                        case .stop:
                            self.record("voice input unavailable or ended")
                            self.endMic(failed: true)
                            return
                        }
                    }
                    if let wanted = try bridge.demand(voice: self.speech != nil) {
                        self.record(wanted ? "mic consumer ready" : "mic waiting")
                        peer.control(.microphone(requestID: id, state: wanted ? "on" : "waiting"))
                    }
                } catch { self.endMic(failed: true); return }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }
    }
}
