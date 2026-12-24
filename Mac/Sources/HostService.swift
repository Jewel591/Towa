import AppKit
import Network
import dnssd
import os

@MainActor final class HostService {
    enum StartIssue: Equatable {
        case credentials, localNetwork, network

        init(_ error: NWError) {
            self = error == .dns(Int32(kDNSServiceErr_PolicyDenied)) ? .localNetwork : .network
        }
    }

    enum State: Equatable {
        case stopped, starting, ready, connecting, pairing(PairingPrompt), streaming
        case waiting(StartIssue), failed(StartIssue)

        static func idle(_ listener: NWListener.State?) -> Self {
            switch listener {
            case .ready: .ready
            case .waiting(let error): .waiting(StartIssue(error))
            case .failed(let error): .failed(StartIssue(error))
            case .cancelled, nil: .stopped
            default: .starting
            }
        }

        var needsNetworkPermission: Bool {
            self == .waiting(.localNetwork) || self == .failed(.localNetwork)
        }
    }

    private let store: CredentialStore
    private let input: RemoteInput
    private let now: () -> Date
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let cursorPosition: () -> CGPoint?
    private var cursorTask: Task<Void, Never>?
    private var cursor = CursorReport()
    private(set) var currentViewer: String?
    private var timeline = HostTimeline()
    private var began: ContinuousClock.Instant?
    var diagnostics: [String] {
        var lines = timeline.lines
        if let link { lines.append(entry(counters(link, timings: capture?.encoder.currentDurations, at: clock(), reading: resources()))) }
        else { lines.append(entry("idle " + resources().summary)) }
        lines.append(entry("idleSleepAssertion=\(activity.held)"))
        return lines
    }

    /// 保存面板打开期间连接仍会变化。预览和写入必须使用同一份快照。
    func exportDiagnostics(choose: (String) -> URL?, write: (URL, String) throws -> Void) rethrows {
        let report = diagnosticReport()
        guard let url = choose(report) else { return }
        try write(url, report)
    }

    /// 保存面板附着在窗口上时不阻塞主线程。快照在面板打开前取定，等待期间新增的记录不进入这次导出。
    func exportDiagnostics(choosing: (String) async -> URL?, write: (URL, String) throws -> Void) async rethrows {
        let report = diagnosticReport()
        guard let url = await choosing(report) else { return }
        try write(url, report)
    }

    private func diagnosticReport() -> String {
        let summary = ["Towa Mac · TCP · HEVC", "Capture: \(captureAllowed())", "Control: \(canControl)"]
        return (summary + diagnostics).joined(separator: "\n")
    }

    private func entry(_ message: String, at instant: ContinuousClock.Instant? = nil) -> String {
        let identifier = link?.sessionID ?? ""
        let elapsed = began.map { "+\(Int(((instant ?? clock()) - $0) / .milliseconds(1)))ms" } ?? "-"
        return "\(now().ISO8601Format()) \(identifier.isEmpty ? "-" : identifier) \(elapsed) \(message)"
    }

    private func record(_ stage: String, as kind: HostTimeline.Kind = .event, at instant: ContinuousClock.Instant? = nil) {
        let line = entry(stage, at: instant)
        log.info("\(line, privacy: .public)")
        timeline.append(line, as: kind)
    }

    func recordPairingWindow(_ window: PairingWindow, for id: String) {
        guard case .pairing(let prompt) = state, prompt.id == id, link?.sessionID == id else { return }
        record(window.summary, as: .milestone)
    }

    private let captureAllowed: () -> Bool
    private let trusted: () -> Bool
    private var frames = 0
    private var bytes = 0
    private var sampling: StreamSampling?
    private let resources: () -> ProcessResources
    private var viewerPause = ViewerPause()
    private var pictureReady = false
    private var firstInput = false
    private var advertisedAccess: String?
    private let outputDevice: () -> SoundRoute.Output?
    private var soundRoute: SoundRoute?
    private var soundRequest: Int? {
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
    private var reducedBitrate = false
    /// 新版手机逐级降档后的目标。切屏重建编码器时沿用。
    private var videoLadder: VideoLadder?
    private let device: () -> MicrophoneDevice?
    private var mic: MicrophoneBridge?
    private var micMonitor: Task<Void, Never>?
    var allowsMic = false { didSet { updateAccess() } }
    var microphoneInstalled: Bool { device() != nil }
    var microphoneInUse: Bool { mic != nil }
    private let phoneVoice: PhoneVoiceSource?
    private var speech: PhoneVoice?
    private let usageFeed: UsageFeed?
    var allowsUsage = false { didSet { updateAccess() } }
    var allowsSound = false {
        didSet { updateAccess() }
    }
    var allowsControl = true {
        didSet { updateAccess() }
    }
    var canControl: Bool { allowsControl && trusted() }
    private let pin: () -> String
    private let log = Logger(subsystem: "org.towa.community.Mac", category: "Host")
    private var listener: NWListener?
    private(set) var link: HostLink?
    private var ending: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var replacement: HostLink?
    private let screens: @MainActor () async throws -> HostScreens
    private let primaryDisplay: @MainActor () -> UInt32?
    private var capture: (any HostCapture)?
    private var route = DisplayRoute()
    private var streamHello: DesktopInput?
    private var changeTask: Task<Void, Never>?
    private var revision = 0
    private var requestedDisplay: UInt32?
    var allowsOtherDisplays = false { didSet { displaysChanged() } }
    var secondaryName: String? {
        guard let screen = route.catalog?.current, !screen.main else { return nil }
        return screen.name
    }
    private var fit: WindowFit?
    private var pendingLayout: WindowLayoutGrace?
    private var layoutTimeout: Task<Void, Never>?
    private var resumeSelection = false
    private var caret = CaretBinding<CaretTarget>()
    private let caretTarget: (String?) -> CaretTarget?

    @discardableResult private func releaseInput(cancelDraft: Bool = true) -> (keys: Int, buttons: Int) {
        caret = CaretBinding()
        return input.release(cancelDraft: cancelDraft)
    }

    private let navigationScan: @Sendable () -> Controls
    private let selection: () -> String?
    private let focused: () -> WindowFit.Window?
    private let geometry: (CGRect) -> WindowFitGeometry?
    private let library: ApplicationLibrary?
    private var workspace: Workspace?
    private var monitor: Task<Void, Never>?
    private let activity: HostActivity
    private(set) var state = State.stopped {
        didSet {
            activity.update(state)
            changed()
        }
    }
    var changed: () -> Void = {}
    var captureRevoked: () -> Void = {}
    var port: UInt16? { listener?.port?.rawValue }
    var sharing: Bool { listener != nil }
    var busy: Bool { link != nil }
    private let requestedName: String
    private let model: String
    private var publication: HostPublication?
    var name: String { publication?.registered ?? requestedName }
    var advertised: Bool { publication?.registered != nil }

    init(store: CredentialStore, activity: HostActivity, input: RemoteInput, name: String, model: String = "Mac", now: @escaping () -> Date, captureAllowed: @escaping () -> Bool, trusted: @escaping () -> Bool, pin: @escaping () -> String,
         device: @escaping () -> MicrophoneDevice?, selection: @escaping () -> String?,
         navigationScan: @escaping @Sendable () -> Controls = { Controls(window: nil, reason: .unsupportedApp) },
         caretTarget: @escaping (String?) -> CaretTarget? = { _ in nil }, focused: @escaping () -> WindowFit.Window?, geometry: @escaping (CGRect) -> WindowFitGeometry?,
         resources: @escaping () -> ProcessResources, library: ApplicationLibrary? = nil, usage: CodexUsageSource? = nil, phoneVoice: PhoneVoiceSource? = nil, outputDevice: @escaping () -> SoundRoute.Output? = { nil },
         screens: @escaping @MainActor () async throws -> HostScreens = { throw LinkError.missingVideo },
         primaryDisplay: @escaping @MainActor () -> UInt32? = { nil },
         clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, cursorPosition: @escaping () -> CGPoint? = { nil }) {
        self.screens = screens
        self.primaryDisplay = primaryDisplay
        self.activity = activity
        self.phoneVoice = phoneVoice
        usageFeed = usage.map(UsageFeed.init)
        self.outputDevice = outputDevice
        self.library = library
        self.cursorPosition = cursorPosition
        self.resources = resources
        self.clock = clock
        self.device = device
        self.navigationScan = navigationScan
        self.selection = selection
        self.caretTarget = caretTarget
        self.focused = focused
        self.geometry = geometry
        self.store = store
        self.input = input
        self.requestedName = name
        self.model = model
        self.now = now
        self.captureAllowed = captureAllowed
        self.trusted = trusted
        self.pin = pin
    }

    /// 先封闭当前连接，再停止广播与采集。保留用户原有的自动共享偏好。
    @discardableResult
    func checkCaptureAccess() -> Bool {
        guard !captureAllowed() else { return true }
        if sharing || link != nil {
            if let link, link.authorized { link.close(reason: .captureDenied) }
            stop()
            captureRevoked()
        }
        return false
    }

    func start() {
        guard checkCaptureAccess() else { return }
        listen(preferred: true)
    }

    private func listen(preferred: Bool) {
        guard listener == nil else { return }
        state = .starting
        let attempt = HostPublication(started: clock())
        publication = attempt
        record(attempt.line(preferred ? "start preferred" : "start fallback", at: clock()), as: .milestone)
        do { _ = try store.load() }
        catch {
            record(attempt.line("startFailed credentials", at: clock()), as: .milestone)
            stop()
            state = .failed(.credentials)
            return
        }
        do {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let port = preferred ? NWEndpoint.Port(rawValue: DirectAddress.defaultPort)! : .any
            let server = try NWListener(using: NWParameters(tls: nil, tcp: tcp), on: port)
            listener = server
            server.service = NWListener.Service(name: requestedName, type: "_towa._tcp", domain: "local.",
                                                txtRecord: NWTXTRecord(["model": model, "protocol": String(DesktopVersions.supported.maximum)]))
            server.serviceRegistrationUpdateHandler = { [weak self, weak server] change in
                Task { @MainActor in
                    guard let self, let server, self.listener === server,
                          let line = self.publication?.observe(change, requested: self.requestedName, at: self.clock()) else { return }
                    self.record(line, as: .milestone)
                    self.changed()
                }
            }
            server.newConnectionHandler = { [weak self, weak server] connection in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { connection.cancel(); return }
                    await self.accept(connection)
                }
            }
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .failed(.posix(.EADDRINUSE)) where preferred:
                        self.record(attempt.line("preferred port busy", at: self.clock()), as: .milestone)
                        self.stop()
                        self.listen(preferred: false)
                    case .failed(let error):
                        self.record(attempt.line("failed \(error.networkDiagnostic)", at: self.clock()), as: .milestone)
                        self.stop()
                        self.state = .idle(state)
                    case .waiting(let error):
                        self.record(attempt.line("waiting \(error.networkDiagnostic)", at: self.clock()), as: .milestone)
                        if self.link == nil { self.state = .idle(state) }
                    case .ready:
                        self.record(attempt.line("ready", at: self.clock()), as: .milestone)
                        if self.link == nil { self.state = .idle(state) }
                    default: break
                    }
                }
            }
            server.start(queue: .main)
        } catch {
            let issue = error as? NWError
            record(attempt.line("startFailed \(issue?.networkDiagnostic ?? "network")", at: clock()), as: .milestone)
            stop()
            state = .failed(issue.map(StartIssue.init) ?? .network)
        }
    }

    private func endMic(failed: Bool = false) {
        micMonitor?.cancel()
        micMonitor = nil
        guard let mic else { return }
        self.mic = nil
        if let key = speech?.held { input.voiceKey(key, down: false) }
        speech = nil
        workspace?.endVoiceDictation()
        record(mic.diagnostics())
        if !mic.stop() { record("mic restore failed") }
        link?.control(["t": "mic", "t0": mic.request, "kind": failed ? "failed" : "off"])
        changed()
    }

    private func startMic(id: Int, peer: HostLink, mode: PhoneVoice.Mode?) {
        guard mic == nil, canControl, allowsMic, let device = device(),
              let bridge = try? MicrophoneBridge(device: device, request: id) else {
            peer.control(["t": "mic", "t0": id, "kind": "failed"])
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
                guard let self, let peer, let bridge, self.link === peer, self.mic === bridge else { return }
                do {
                    if let speech = self.speech {
                        guard self.workspace?.permitsFocusedWindow() == true && !self.route.switching else {
                            self.endMic(failed: true)
                            return
                        }
                        switch speech.step(now: self.clock(), decoded: bridge.decoded, device: bridge.deviceID,
                                           isDefault: bridge.selected, consuming: bridge.consuming) {
                        case .wait: break
                        case .dictate: self.workspace?.beginVoiceDictation(id: id)
                        case .hold(let key): self.input.voiceKey(key, down: true)
                        case .stop:
                            self.record("voice input unavailable or ended")
                            self.endMic(failed: true)
                            return
                        }
                    }
                    if let wanted = try bridge.demand(voice: self.speech != nil) {
                        self.record(wanted ? "mic consumer ready" : "mic waiting")
                        peer.control(["t": "mic", "t0": id, "kind": wanted ? "on" : "waiting"])
                    }
                } catch { self.endMic(failed: true); return }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }
    }

    private func updateAccess() {
        let allowed = canControl
        if !allowed { restorePendingLayout() }
        guard let link, link.authorized, workspace != nil else { return }
        if !viewerPause.paused || !allowed || !allowsUsage {
            usageFeed?.update(enabled: allowed && allowsUsage && streamHello?.usageSubtitle == true,
                              at: clock(), now: now()) { [weak self, weak link] usage in
                guard let self, let link, self.link === link, link.authorized else { return }
                var reply: [String: Any] = ["t": "codexUsage"]
                if let usage, self.canControl, self.allowsUsage, let data = try? JSONEncoder().encode(usage) {
                    reply["msg"] = String(decoding: data, as: UTF8.self)
                }
                link.control(reply)
            }
        }
        let sound = allowsSound && capture?.soundAvailable == true
        var access = allowed ? "control,textReceipt,navigation,navigationReceipt,apps,appShortcuts,symbolKeys,macShortcuts,activationReceipt,windows,windowReceiptIDs,livePreviews,fitWindow,followWindow,windowScale,selection,caret" : "viewOnly"
        access += ",viewerPause"
        if allowed, workspace?.moves.hasMoves == true { access += ",restoreWindows" }
        if sound { access += ",sound" }
        let micAllowed = allowed && allowsMic && microphoneInstalled
        if allowed && library != nil { access += ",appLibrary" }
        if allowed, let phoneVoice {
            access += ",phoneVoice"
            if phoneVoice.selected() != nil { access += ",weType" }
            if micAllowed && phoneVoice.dictationUID() == MicrophoneDevice.uid { access += ",phoneDictation" }
        }
        if micAllowed { access += ",micDemand" }
        else { endMic() }
        guard advertisedAccess != access else { return }
        advertisedAccess = access
        if !sound, soundRequest != nil {
            soundRequest = nil
            capture?.setSound(nil, opus: false) { _ in }
            record("sound disabled")
        }
        if !allowed {
            stopCursor()
            fit?.restore()
            workspace?.moves.restore()
            releaseInput()
            workspace?.suspendNavigation()
            workspace?.stop()
        }
        link.control(["t": "capabilities", "msg": access])
        changed()
    }

    private func stopCursor() {
        cursorTask?.cancel()
        cursorTask = nil
        cursor = CursorReport()
    }

    private func syncCursor(_ enabled: Bool, peer: HostLink, bounds: CGRect, sequence: Int) {
        stopCursor()
        guard enabled else { return }
        cursor.sequence = sequence
        cursorTask = Task { [weak self, weak peer] in
            while !Task.isCancelled {
                guard let self, let peer, self.link === peer else { return }
                if self.canControl, !self.route.switching, let point = self.cursorPosition(),
                   let update = self.cursor.change(at: point, bounds: bounds, now: self.clock()) {
                    peer.control(update)
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
    }

    private func counters(_ peer: HostLink, timings: VideoDurations?, at now: ContinuousClock.Instant, reading: ProcessResources) -> String {
        let counts = capture?.encoder.pressure
        return "frames \(frames) bytes \(bytes) delayed \(counts?.delayed ?? 0) superseded \(counts?.superseded ?? 0)" +
            " generation=\(route.catalog?.generation ?? 0) captured=\(counts?.captured ?? 0) encoded=\(counts?.encoded ?? 0)" +
            " captureState=\(counts?.state?.rawValue ?? "waiting")" +
            " submittedBytes \(peer.submittedBytes) receivedBytes \(peer.receivedBytes) " +
            peer.uplink.summary(at: now) + " " + (timings?.summary ?? "") + " " +
            (sampling?.summary(at: now) ?? "") + " " + (sampling?.resources(reading, at: now) ?? reading.summary)
    }

    private func recordStream(periodic: Bool = false) {
        guard let link else { return }
        let now = clock(), reading = resources()
        record(counters(link, timings: capture?.encoder.takeDurations(), at: now, reading: reading), as: .sample)
        if periodic { sampling?.advance(reading, at: now) }
    }

    private func restorePendingLayout() {
        guard let pendingLayout else { return }
        layoutTimeout?.cancel()
        layoutTimeout = nil
        self.pendingLayout = nil
        pendingLayout.restore()
        record("layout restored")
    }

    private func finishLayout(atMac: Bool) {
        if atMac { restorePendingLayout() }
        defer { fit = nil; resumeSelection = false }
        guard !atMac, let peer = link, peer.lifetime.canResumeLayout, pictureReady, !route.switching,
              let owner = peer.viewer, let id = streamHello?.layoutID, id.utf8.count == 12,
              let display = route.catalog?.current, let fit, let moves = workspace?.moves,
              canControl, fit.hasLayout || moves.hasMoves || !display.main else {
            fit?.restore()
            workspace?.moves.restore()
            return
        }
        let saved = WindowLayoutGrace(owner: owner, id: id, layout: .init(display: display, fit: fit, moves: moves), now: clock())
        pendingLayout = saved
        layoutTimeout = Task { [weak self, weak saved] in
            do { try await Task.sleep(for: ViewerPause.limit) } catch { return }
            guard let self, let saved, self.pendingLayout === saved else { return }
            self.restorePendingLayout()
        }
        record("layout held for reconnect", as: .milestone)
    }

    private func claimLayout(owner: Data, hello: DesktopInput, content: HostScreens) -> WindowLayoutGrace.Layout? {
        guard let pendingLayout else { return nil }
        guard canControl else { restorePendingLayout(); return nil }
        let available = content.available(allowOthers: allowsOtherDisplays && hello.kind == "physicalDisplays")
        let saved = pendingLayout.claim(owner: owner, id: hello.layoutID, displays: available, now: clock())
        layoutTimeout?.cancel()
        layoutTimeout = nil
        self.pendingLayout = nil
        record(saved == nil ? "layout restored before new session" : "layout resumed", as: .milestone)
        return saved
    }

    func disconnect() { disconnect(reason: .hostEnded) }

    private func disconnect(reason: LinkLifetime.Reason) {
        viewerPause = ViewerPause()
        usageFeed?.update(enabled: false, at: clock(), now: now()) { _ in }
        stopCursor()
        replacement?.close()
        replacement = nil
        endMic()
        changeTask?.cancel()
        changeTask = nil
        reducedBitrate = false
        videoLadder = nil
        monitor?.cancel()
        monitor = nil
        soundRequest = nil
        if let link {
            recordStream()
            link.lifetime.finish(reason)
            if let end = link.lifetime.end { record(end, as: .milestone) }
        }
        finishLayout(atMac: reason.endsAtMac)
        streamHello = nil
        requestedDisplay = nil
        route = DisplayRoute()
        began = nil
        currentViewer = nil
        if let link {
            link.close(reason: reason)
            if let delivery = link.finalWrite {
                let id = ObjectIdentifier(link)
                ending[id] = delivery
                Task { [weak self, link] in
                    await delivery.value
                    self?.ending[ObjectIdentifier(link)] = nil
                }
            }
        }
        advertisedAccess = nil
        link = nil
        releaseInput()
        workspace?.stop()
        workspace = nil
        capture?.stop()
        capture = nil
        state = .idle(listener?.state)
    }

    func stop() { stop(reason: .sharingStopped) }

    /// 退出时先同步收回全部控制权，仅等待已发起的结束通知。
    func prepareToQuit() -> Task<Void, Never>? {
        stop()
        guard !ending.isEmpty else { return nil }
        return Task { [pending = Array(ending.values)] in
            for delivery in pending { await delivery.value }
        }
    }

    private func stop(reason: LinkLifetime.Reason) {
        if let publication { record(publication.line("stopped", at: clock()), as: .milestone) }
        publication = nil
        listener?.cancel()
        listener = nil
        disconnect(reason: reason)
    }

    func devices() throws -> HostCredentials { try store.load() }

    func revoke(_ key: Data) throws {
        var credentials = try store.load()
        credentials.revoke(key)
        try store.save(credentials)
        if pendingLayout?.owner == key { restorePendingLayout() }
        if link?.viewer == key { disconnect(reason: .accessRevoked) }
        changed()
    }

    func revokeAll() throws {
        // 保存失败也停止共享，但不能告诉对端已撤销仍然有效的凭据。
        var reason = LinkLifetime.Reason.sharingStopped
        defer { stop(reason: reason) }
        var value = try store.load()
        value.viewers.removeAll()
        value.details = nil
        try store.save(value)
        reason = .accessRevoked
    }

    private func canPublish(_ generation: Int) -> Bool {
        !viewerPause.paused && route.permitsOutput(generation, allowOthers: allowsOtherDisplays, primary: primaryDisplay)
    }

    func displaysChanged(requested: UInt32? = nil) {
        restorePendingLayout()
        guard state == .streaming, let peer = link, let hello = streamHello else { return }
        if let requested { requestedDisplay = requested }
        route.beginChange()
        workspace?.stop()
        releaseInput()
        revision &+= 1
        guard changeTask == nil else { return }
        changeTask = Task { [weak self, weak peer] in
            guard let self, let peer else { return }
            defer { if link === peer { changeTask = nil } }
            do {
                while link === peer {
                    let ticket = revision
                    try await Task.sleep(for: .milliseconds(150))
                    guard ticket == revision else { continue }
                    let content = try await screens()
                    guard link === peer else { return }
                    guard ticket == revision else { continue }
                    let target = requestedDisplay
                    requestedDisplay = nil
                    try await configure(content, requested: target, hello: hello, peer: peer)
                    if ticket == revision { return }
                }
            } catch {
                guard link === peer else { return }
                guard checkCaptureAccess() else { return }
                record("display change failed")
                peer.close(reason: .displayChangeFailed)
            }
        }
    }

    private func configure(_ content: HostScreens, requested: UInt32?, hello: DesktopInput, peer: HostLink,
                           resuming: WindowLayoutGrace.Layout? = nil) async throws {
        let negotiated = hello.kind == "physicalDisplays"
        let available = content.available(allowOthers: negotiated && allowsOtherDisplays)
        let rebuild = try route.choose(available, requested: requested)
        guard let catalog = route.catalog, let current = catalog.current else { throw LinkError.missingVideo }
        if rebuild {
            if resuming == nil {
                fit?.restore()
                workspace?.moves.restore()
                resumeSelection = false
            }
        } else if !allowsOtherDisplays, let moves = workspace?.moves {
            fit?.restoreMoves(moves)
        }
        workspace?.windowAccess = SharedWindowAccess(
            inventory: DisplayCatalog(items: content.items, selected: catalog.selected, generation: catalog.generation),
            permitted: Set(available.map(\.id)))
        workspace?.catalog = catalog
        let generation = catalog.generation
        func announceDisplay() throws {
            guard negotiated else { return }
            let message = String(decoding: try JSONEncoder().encode(catalog), as: UTF8.self)
            peer.control(["t": rebuild ? "displayChanged" : "displayList", "msg": message])
        }
        guard rebuild else {
            try announceDisplay()
            // 重选期间被拦截的已编码帧可能是后续帧的参考，复用原采集流时补独立帧。
            if !allowsOtherDisplays { capture?.repair() }
            updateAccess()
            return
        }
        workspace?.suspendNavigation()
        guard negotiated || capture == nil else { throw LinkError.missingVideo }
        pictureReady = false
        stopCursor()
        if capture != nil { recordStream() }
        sampling?.lastFrame = nil
        capture?.stop()
        soundRequest = nil
        let displayID = current.id
        let bounds = current.bounds
        let audio = SystemSound { [weak self, weak peer] id, packets, done in
            Task { @MainActor in
                guard let self, let peer, self.link === peer, self.canPublish(generation), self.allowsSound, self.soundRequest == id else {
                    done()
                    return
                }
                peer.publish(packets, completion: done)
            }
        }
        record("capture requested generation=\(generation)", as: .milestone)
        let callbacks = HostScreens.Callbacks(clock: clock, firstBuffer: { [weak self, weak peer] captured in
            guard let self, let peer, self.link === peer, self.route.catalog?.generation == generation else { return }
            self.record("first capture buffer generation=\(generation)", as: .milestone, at: captured)
        }, output: { [weak self, weak peer] encoded, packets, done in
            // dispatch 自 Callbacks 在编码队列取的 encoded 起算，止于进入主线程闭包，先于授权与代次检查取时，
            // 不含主屏校验。encoded 在 VideoToolbox 回调内封装视频包之后取得，比编码器记录的完成时刻略晚，
            // 两者之差（封装与复制）不计入任何分段。
            let started = self?.clock()
            guard let self, let started, let peer, self.link === peer, self.canPublish(generation) else { done(); return }
            if self.sampling?.lastFrame == nil {
                self.record("first encoded frame generation=\(generation)", as: .milestone, at: encoded)
            }
            self.sampling?.lastFrame = encoded
            self.frames += 1
            self.bytes += packets.reduce(0) { $0 + $1.count }
            let encoder = self.capture?.encoder
            peer.publish(packets, timing: { submitted, completed in
                encoder?.recordStages(dispatch: started - encoded, seal: submitted - started, drain: completed - submitted)
            }, completion: done)
        }, fail: { [weak self, weak peer] reason in
            guard let self, let peer, self.link === peer, self.route.catalog?.generation == generation else { return }
            guard self.checkCaptureAccess() else { return }
            if CGDisplayIsOnline(displayID) == 0 || CGDisplayBounds(displayID) != bounds {
                self.displaysChanged()
            } else { peer.close(reason: reason) }
        })
        let encoder = try await content.prepare(VideoMode(source: bounds.size, request: hello), callbacks)
        // 共享可能已在准备期间停止或换人。失效时不创建采集流，也不向新会话发布旧配置。
        guard link === peer, route.catalog?.generation == generation, checkCaptureAccess() else { return }
        let screen = try content.open(current, encoder, audio, callbacks)
        try announceDisplay()
        capture = screen
        record("HEVC \(screen.encoder.profile.rawValue)")
        if viewerPause.paused { screen.setViewerPaused(true) }
        if let videoLadder {
            if !screen.encoder.apply(videoLadder) { record("bitrate setting failed") }
        } else if reducedBitrate, !screen.setReduced(true) { record("bitrate setting failed") }
        peer.control(screen.encoder.settings)
        let publish: (CGRect?, Bool) -> Void = { [weak peer] region, enabled in
            peer?.control(WindowFit.message(region, enabled: enabled))
        }
        if let resuming {
            resuming.fit.rebind(publish)
            resumeSelection = resuming.fit.hasSelection
        } else {
            fit = WindowFit(focused: focused, geometry: { [geometry, bounds = screen.bounds] in geometry(bounds) }, publish: publish)
        }
        workspace?.windowFit = fit
        updateAccess()
        changed()
        try await screen.start()
        guard link === peer else { screen.stop(); return }
        record("display generation \(generation)")
    }

    static func canReplace(owner: Data?, candidate: Data, silence: Duration, paused: Bool) -> Bool {
        owner == candidate && (paused || silence > UplinkActivity.staleAfter)
    }

    func accept(_ connection: NWConnection) async {
        guard let previous = link else {
            await serve(HostLink(socket: DesktopSocket(incoming: connection), clock: clock))
            return
        }
        guard replacement == nil else {
            connection.cancel()
            return
        }

        // 只允许一路候选连接验证身份。活跃会话不可抢占，也不允许候选设备发起配对。
        let candidate = HostLink(socket: DesktopSocket(incoming: connection), clock: clock)
        replacement = candidate
        do {
            let mayResume: (Data) -> Bool = { [self] key in
                link === previous && replacement === candidate && previous.authorized
                    && Self.canReplace(owner: previous.viewer, candidate: key, silence: previous.uplink.silence(at: clock()), paused: viewerPause.paused)
            }
            try await candidate.authenticate(store: store, code: pin, now: now, mayResume: mayResume, show: { _ in })
            guard let key = candidate.viewer, mayResume(key) else { throw LinkError.rejected }
        } catch {
            if (error as? LinkError) == .hostBusy { record("paired viewer notified busy candidate=\(candidate.sessionID)") }
            if replacement === candidate { replacement = nil }
            candidate.close()
            return
        }
        replacement = nil
        previous.lifetime.finish(.replaced)
        record(viewerPause.paused ? "same viewer replaced paused connection" : "same viewer resumed silent connection")
        disconnect(reason: .transportClosed)
        await serve(candidate)
    }

    /// 后台暂停与意外静默采用不同期限。返回 false 表示当前会话已结束。
    func checkSession() -> Bool {
        guard let peer = link, peer.authorized, checkCaptureAccess() else { return false }
        let now = clock()
        if viewerPause.expired(at: now) {
            peer.lifetime.finish(.viewerBackground)
            disconnect(reason: .transportClosed)
            return false
        }
        switch peer.pollUplink(at: now, paused: viewerPause.paused) {
        case .release:
            // 投递长文时有序接收循环尚未读取后续心跳。依旧松键，但不能据此截断已收到的正文。
            // 撤权、暂停、切屏和真正的超时断开仍会取消未投递的批次。
            let held = releaseInput(cancelDraft: false)
            record("uplink release keys=\(held.keys) buttons=\(held.buttons) " + peer.uplink.summary(at: now), as: .milestone)
        case .timeout:
            peer.lifetime.finish(.uplinkTimeout)
            record("uplink timeout " + peer.uplink.summary(at: now), as: .milestone)
            disconnect(reason: .transportClosed)
            return false
        case .recovered(let gap):
            record("uplink resumed gapMs=\(Int(gap / .milliseconds(1))) " + peer.uplink.summary(at: now), as: .milestone)
        case .none: break
        }
        return true
    }

    private func serve(_ peer: HostLink) async {
        link = peer
        frames = 0
        bytes = 0
        pictureReady = false
        firstInput = false
        began = clock()
        sampling = nil
        record("connection accepted " + resources().summary, as: .milestone)
        state = .connecting
        defer { if link === peer { disconnect(reason: .transportClosed) } }
        do {
            if !peer.authorized {
                try await peer.authenticate(store: store, code: pin, now: now, progress: { [weak self] step in
                    guard let self, self.link === peer else { return }
                    self.record("pairing \(step.rawValue)", as: .milestone)
                }, show: { [weak self] code in
                    guard let self, self.link === peer else { return }
                    if let code {
                        self.record("pairing generated", as: .milestone)
                        self.state = .pairing(PairingPrompt(id: peer.sessionID, code: code))
                    } else {
                        self.state = .connecting
                    }
                })
            }
            guard link === peer else { return }
            peer.lifetime.stage = .hello
            record("authenticated protocol \(peer.version)", as: .milestone)
            sampling = StreamSampling(start: clock(), initial: resources())
            monitor = Task { [weak self, weak peer] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
                    guard let self, let peer, self.link === peer else { return }
                    if self.sampling?.due(at: self.clock()) == true {
                        self.recordStream(periodic: true)
                        if let mic = self.mic { self.record(mic.diagnostics()) }
                    }
                    guard self.checkSession() else { return }
                    self.updateAccess()
                    if self.soundRoute?.observe(self.outputDevice()) == true, let route = self.soundRoute {
                        self.record(route.summary)
                    }
                    if self.canControl && !self.viewerPause.paused {
                        self.workspace?.refreshApps()
                        self.fit?.refresh()
                        if self.pictureReady { self.workspace?.refreshNavigation() }
                    }
                }
            }
            let hello = try await peer.receive()
            guard hello.t == "hello", hello.v == peer.version, link === peer else { throw LinkError.rejected }
            guard checkCaptureAccess() else { return }
            guard let key = peer.viewer else { throw LinkError.rejected }
            var credentials = try peer.readCredentials(store)
            try credentials.connected(key, model: hello.msg, at: now())
            // 此处只更新机型和最近访问时间，授权已持久化且刚刚重新核对。
            do { try store.save(credentials) }
            catch { record("viewer metadata write failed", as: .milestone) }
            currentViewer = credentials.label(for: key)
            peer.lifetime.stage = .display
            record("display requested")
            let content = try await screens()
            guard link === peer else { return }
            streamHello = hello
            let saved = claimLayout(owner: key, hello: hello, content: content)
            fit = saved?.fit
            let tools = Workspace(link: peer, library: library, scan: navigationScan,
                                  glyphs: { [weak self] frames in
                await self?.capture?.navigationGlyphs(frames) ?? [:]
            },
                                  onScreen: PreviewBinding.onScreen, allowed: { [weak self, weak peer] in
                guard let self, let peer else { return false }
                return self.link === peer && self.canControl && !self.viewerPause.paused && !self.route.switching
            }, record: { [weak self] in self?.record($0) }, moves: saved?.moves ?? WindowMoves(geometry: geometry),
                                  refreshLayout: { [weak self] in
                guard let self, !self.route.switching else { return }
                self.fit?.refresh()
            }) { [weak self, weak peer] id in
                guard let self, let peer, self.link === peer, self.allowsOtherDisplays else { return }
                self.displaysChanged(requested: id)
            }
            workspace = tools
            peer.control(["t": "screens", "kind": "beside", "mirrored": true])
            peer.lifetime.stage = .capture
            try await configure(content, requested: saved?.display.id, hello: hello, peer: peer, resuming: saved)
            guard link === peer else { return }
            peer.lifetime.stage = .desktop
            state = .streaming
            record("capture started", as: .milestone)
            // 接收循环按序等待正文投递。只在本连接中保留最近一次正文的成功编号。
            var postedTextID: Int?
            while link === peer {
                let incoming = try await peer.nextRecord()
                guard link === peer else { return }
                let event: DesktopInput
                switch incoming {
                case .microphone(let packet):
                    guard allowsMic, canControl, let mic else { continue }
                    do { try mic.receive(packet) } catch { endMic(failed: true) }
                    continue
                case .control(let command): event = command
                }
                guard let screen = capture else { continue }
                if event.t == "viewerActive", let id = event.t0, let active = event.down {
                    if active {
                        guard viewerPause.resume(id: id, at: clock()) else {
                            peer.lifetime.finish(.viewerBackground)
                            return
                        }
                        updateAccess()
                        peer.control(["t": "viewerResumed", "t0": id])
                        screen.setViewerPaused(false)
                        screen.repair()
                        if canControl {
                            fit?.refresh()
                            tools.refreshApps(requested: true)
                            tools.refreshNavigation(force: true)
                        }
                        record("viewer resumed", as: .milestone)
                    } else if viewerPause.begin(id: id, at: clock()) {
                        releaseInput()
                        stopCursor()
                        endMic()
                        tools.stop()
                        if soundRequest != nil {
                            soundRequest = nil
                            screen.setSound(nil, opus: false) { _ in }
                        }
                        screen.setViewerPaused(true)
                        record("viewer paused", as: .milestone)
                    }
                    continue
                }
                if viewerPause.paused && event.t != "bye" { continue }
                if event.isReturnPress, let required = event.afterText, required != postedTextID {
                    record("return skipped textID=\(required)", as: .milestone)
                    continue
                }
                let otherInput = ["key", "appShortcut", "macShortcut", "text", "navigation", "activate", "pointer"].contains(event.t)
                if otherInput { caret = CaretBinding() }
                if speech?.held != nil, otherInput || event.t == "caret" && event.kind == "begin" {
                    endMic()
                }
                let identified = hello.kind == "physicalDisplays"
                let interactive = canControl && (identified ? route.accepts(event.generation) : !route.switching)
                switch event.t {
                case "selectDisplay":
                    guard identified, allowsOtherDisplays, route.accepts(event.generation),
                          let code = event.code, let id = UInt32(exactly: code),
                          route.catalog?.items.contains(where: { $0.id == id }) == true else { continue }
                    displaysChanged(requested: id)
                case "ping": if let t = event.t0 { peer.control(screen.encoder.pong(t)) }
                case "pictureProgress":
                    guard event.generation == route.catalog?.generation, let timing = event.picture,
                          timing.ready == nil else { continue }
                    record("viewer progress generation=\(event.generation ?? 0) \(timing.summary)")
                case "pictureReady":
                    guard !identified || event.generation == route.catalog?.generation else { continue }
                    route.confirm(event.generation)
                    guard !identified || route.ready else { continue }
                    if !pictureReady || event.picture?.reason == .resume {
                        let timing = event.picture.map { " " + $0.summary } ?? ""
                        record("viewer renderer ready generation=\(event.generation ?? 0)\(timing)", as: .milestone)
                    }
                    if !pictureReady {
                        pictureReady = true
                        if canControl { tools.refreshNavigation(force: true) }
                        if resumeSelection, canControl, fit?.hasSelection == true {
                            peer.control(["t": "windowRegion", "kind": "resumeSelected"])
                        }
                        resumeSelection = false
                    }
                case "mic":
                    guard let id = event.t0 else { continue }
                    if event.down == true {
                        let mode = event.kind.flatMap(PhoneVoice.Mode.init(rawValue:))
                        guard canControl, route.ready, !route.switching, event.kind == nil || mode != nil else {
                            peer.control(["t": "mic", "t0": id, "kind": "failed"])
                            continue
                        }
                        startMic(id: id, peer: peer, mode: mode)
                    }
                    else if mic?.request == id { endMic() }
                case "dictate":
                    guard interactive, let mic, event.t0 == mic.request, speech == nil, let phoneVoice else { continue }
                    speech = PhoneVoice(.dictate, source: phoneVoice, now: clock())
                case "sound":
                    guard let id = event.t0, allowsSound, !identified || route.accepts(event.generation), screen.soundAvailable else { continue }
                    let enable = event.down == true
                    guard enable || soundRequest == id else { continue }
                    soundRequest = enable ? id : nil
                    // 新版手机以 kind "opus" 请求压缩声音。旧版手机不带该字段，继续收 PCM。
                    let opus = enable && event.kind == SoundOpusPacket.request
                    screen.setSound(soundRequest, opus: opus) { [weak self, weak peer, weak screen] success in
                        guard let self, let peer, let screen, self.link === peer, self.capture === screen else { return }
                        if !success { self.soundRequest = nil }
                        let kind = success ? (enable ? "on" : "off") : "failed"
                        self.record("sound " + kind + (enable && success ? (opus ? " opus" : " pcm") : ""))
                        peer.control(["t": "sound", "kind": kind, "t0": id])
                    }
                case "restoreWindows":
                    guard interactive, identified, tools.moves.hasMoves else { continue }
                    fit?.restoreMoves(tools.moves)
                    updateAccess()
                case "apps", "appWindows":
                    let moving = event.t == "appWindows" && event.kind == "moveHere"
                    // 显示器或权限变化时，仍需结束手机上已发出的操作，不刷新应用或窗口列表。
                    guard interactive, !moving || (identified && allowsOtherDisplays) else {
                        if let receipt = WorkspaceReceipt.message(for: event, success: false) { peer.control(receipt) }
                        continue
                    }
                    await tools.perform(event)
                    if moving { updateAccess() }
                case "fitWindow":
                    guard interactive else { continue }
                    fit?.handle(event)
                case "keyframe":
                    screen.repair()
                    record("keyframe requested")
                case "data":
                    let reduced = event.kind == "low"
                    if let received = event.kbps {
                        // 新版手机附带实收视频码率，每次一级，见 VideoLadder。0 表示手机尚无统计。
                        // msg=constrained 为手机按系统受限路径（低数据模式）请求节流，不按往返时延豁免。
                        let applied = screen.encoder.step(down: reduced, received: received > 0 ? received : nil,
                                                          age: event.age.flatMap { $0 >= 0 ? $0 : nil },
                                                          constrained: event.msg == "constrained")
                        let ladder = screen.encoder.currentLadder
                        // 级数不变化设置时也要保留，采集重建后按同一级数恢复。
                        videoLadder = ladder.levels.isEmpty ? nil : ladder
                        reducedBitrate = false
                        peer.control(screen.encoder.settings)
                        let target = ladder.kbps.map(String.init) ?? "full"
                        record("bitrate step \(reduced ? "down" : "up")\(event.msg == "constrained" ? " constrained" : "") received=\(received) age=\(event.age ?? -1) kbps=\(target) fps=\(ladder.fps(screen.encoder.mode)) depth=\(ladder.levels.count)\(applied ? "" : " unchanged")")
                        continue
                    }
                    let applied = screen.setReduced(reduced)
                    if applied {
                        reducedBitrate = reduced
                        videoLadder = nil
                    }
                    peer.control(screen.encoder.settings)
                    record(applied ? (event.kind == "low" ? "reduced bitrate" : "full bitrate") : "bitrate setting failed")
                case "bye": return
                case "caret":
                    guard let id = event.t0 else { continue }
                    let status = caret.handle(event, allowed: interactive && tools.permitsFocusedWindow(), focus: caretTarget) { [input] key in
                        input.handle(key, in: screen.bounds)
                    }
                    if let status { peer.control(["t": "caret", "kind": status, "t0": id]) }
                case "selection":
                    guard let id = event.t0 else { continue }
                    peer.control(SelectionReply.read(allowed: interactive && tools.permitsFocusedWindow(), using: selection).message(id: id))
                case "text":
                    guard let id = event.t0 else { continue }
                    var partial = ""
                    let posted = await input.insertDraft(event.msg ?? "", interrupted: { batches in
                        partial = " completedBatches=\(batches)"
                    }) {
                        self.link === peer && peer.authorized && !self.viewerPause.paused && self.canControl &&
                            (identified ? self.route.accepts(event.generation) : !self.route.switching) && tools.permitsFocusedWindow()
                    }
                    guard link === peer, peer.authorized else { return }
                    postedTextID = posted ? id : nil
                    record(posted ? "text posted" : "text rejected" + partial)
                    peer.control(["t": "textReceipt", "t0": id, "kind": posted ? "posted" : "rejected"])
                case "cursorSync":
                    guard interactive, let sequence = event.t0 else { continue }
                    syncCursor(event.down == true, peer: peer, bounds: screen.bounds, sequence: sequence)
                case "navigation" where !interactive:
                    if let request = event.t0 {
                        peer.control(["t": "navigation", "kind": NavigationResult.unavailable.rawValue, "t0": request])
                        record("navigation press=unavailable")
                    }
                case "macShortcut":
                    guard interactive && tools.permitsFocusedWindow() else { continue }
                    if !input.performMacShortcut(event, front: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) {
                        record("Mac shortcut rejected")
                        tools.refreshApps(requested: true)
                    }
                case "appShortcut":
                    guard interactive && tools.permitsFocusedWindow() else { continue }
                    let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                    if !input.performShortcut(event, front: front, bounds: screen.bounds) {
                        record("app shortcut rejected")
                        tools.refreshApps(requested: true)
                    }
                case "pointer", "key", "scroll":
                    // 放开已按住的键不依赖焦点，避免本机切屏后修饰键卡住。
                    if interactive && (event.t != "key" || event.down == false || tools.permitsFocusedWindow()) {
                        if !firstInput { firstInput = true; record("first control event") }
                        input.handle(event, in: screen.bounds)
                        if event.t == "pointer", let sequence = event.t0 {
                            cursor.posted(sequence, at: clock())
                        }
                    }
                default:
                    if interactive { await tools.perform(event) }
                }
            }
        } catch {
            guard link === peer else { return }
            switch peer.lifetime.stage {
            case .handshake, .pairing:
                peer.lifetime.finish(error is LinkError && (error as? LinkError) != .closed ? .authenticationFailed : .transportClosed)
            case .display, .capture:
                guard checkCaptureAccess() else { return }
                peer.lifetime.finish(.displayUnavailable)
            case .hello, .desktop:
                peer.lifetime.finish(.transportClosed)
            }
        }
    }
}

// Sleep and a user switch may overlap. Restore only after both have ended.
struct SharingSuspension {
    private var sleeping = false
    private var inactive = false
    private var previouslySharing = false
    var suspended: Bool { sleeping || inactive }

    mutating func suspend(sleep: Bool, sharing: Bool) {
        if !sleeping && !inactive { previouslySharing = sharing }
        if sleep { sleeping = true } else { inactive = true }
    }

    mutating func resume(sleep: Bool) -> Bool {
        if sleep { sleeping = false } else { inactive = false }
        guard !sleeping, !inactive else { return false }
        defer { previouslySharing = false }
        return previouslySharing
    }
}
