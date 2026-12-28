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
    private var advertisedAccess: String?
    /// 允许控制时声明的能力，顺序与旧版相同。
    private static let controlCapabilities: [HostCapability] = [
        .control, .textReceipt, .navigation, .navigationReceipt, .apps, .appShortcuts, .symbolKeys, .macShortcuts,
        .activationReceipt, .windows, .windowReceiptIDs, .livePreviews, .fitWindow, .followWindow, .windowScale,
        .selection, .caret, .textSubmit,
    ]
    private let outputDevice: () -> SoundRoute.Output?
    private let device: () -> MicrophoneDevice?
    var allowsMic = false { didSet { updateAccess() } }
    var microphoneInstalled: Bool { audio.microphoneInstalled }
    var microphoneInUse: Bool { audio.microphoneInUse }
    private let phoneVoice: PhoneVoiceSource?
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
    private(set) var capture: (any HostCapture)?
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
    private let caretTarget: (String?) -> CaretTarget?

    private let navigationScan: @Sendable () -> Controls
    private let navigationMemory: NavigationMemory
    private let textFocus: @Sendable () -> TextFocus?
    private let selection: () -> String?
    private let focused: () -> WindowFit.Window?
    private let geometry: (CGRect) -> WindowFitGeometry?
    private let library: ApplicationLibrary?
    private(set) var workspace: Workspace?
    var displaySwitching: Bool { route.switching }

    // 领域处理器各自保存本领域的状态。连接、暂停、显示器代次与控制权由本类判断后传入。
    private lazy var video = VideoHandler { [weak self] in self?.record($0, as: $1) }
    private lazy var audio = AudioHandler(session: self, input: input, device: device, phoneVoice: phoneVoice,
                                          outputDevice: outputDevice, clock: clock,
                                          record: { [weak self] in self?.record($0) },
                                          changed: { [weak self] in self?.changed() })
    private lazy var inputs = InputHandler(session: self, input: input, selection: selection, caretTarget: caretTarget,
                                           cursorPosition: cursorPosition, clock: clock,
                                           record: { [weak self] in self?.record($0) })
    private var monitor: Task<Void, Never>?
    private let activity: HostActivity
    private(set) var state = State.stopped {
        didSet {
            activity.update(state)
            changed()
        }
    }
    var changed: () -> Void = {}
    var viewerAdmission: () -> Bool = { true }
    var isViewing: () -> Bool = { false }
    /// 本机能否在连接时提供 5K 屏。写入广播，观看端据此请求。
    var offersDesktop = false
    var desktopID: () -> UInt32? = { nil }
    var prepareDesktop: () async -> UInt32? = { nil }
    var releaseDesktop: () -> Void = {}
    /// 收回上一会话留下的 5K 屏，返回是否收回过。
    var reclaimDesktop: () async -> Bool = { false }
    /// 一块屏幕的壁纸小图，读不到时为空。
    var wallpaper: (UInt32) async -> Data? = { _ in nil }
    private var wallpaperRead: Task<Void, Never>?
    var cableInterfaces: @Sendable () async -> Set<String> = { [] }
    private var pinnedScreen: UInt32?
    private var displayActivity: NSObjectProtocol?

    /// 新建的 5K 屏要稍后才铺上壁纸，读不到时隔一秒再试。
    private func sendWallpaper(to peer: HostLink) {
        guard let id = route.catalog?.selected else { return }
        wallpaperRead?.cancel()
        wallpaperRead = Task { [weak self, weak peer] in
            for _ in 0..<5 {
                let picture = await self?.wallpaper(id)
                guard !Task.isCancelled, let self, let peer, self.link === peer, self.route.catalog?.selected == id else { return }
                if let picture {
                    peer.control(record: DesktopUpdate(t: MacDesktop.wallpaper, img: picture))
                    self.record("wallpaper sent bytes=\(picture.count)")
                    return
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func visibleDesktop(_ visible: Bool) {
        if let displayActivity {
            ProcessInfo.processInfo.endActivity(displayActivity)
            self.displayActivity = nil
        }
        if visible {
            displayActivity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled],
                reason: "Visible Mac desktop")
        }
    }
    var captureRevoked: () -> Void = {}
    var port: UInt16? { listener?.port?.rawValue }
    var sharing: Bool { listener != nil }
    var busy: Bool { link != nil }
    var refusesConnections = false
    private let requestedName: String
    private let model: String
    private var publication: HostPublication?
    var name: String { publication?.registered ?? requestedName }
    var advertised: Bool { publication?.registered != nil }

    init(store: CredentialStore, activity: HostActivity, input: RemoteInput, name: String, model: String = "Mac", now: @escaping () -> Date, captureAllowed: @escaping () -> Bool, trusted: @escaping () -> Bool, pin: @escaping () -> String,
         device: @escaping () -> MicrophoneDevice?, selection: @escaping () -> String?,
         navigationScan: @escaping @Sendable () -> Controls = { Controls(window: nil, reason: .unsupportedApp) }, navigationMemory: NavigationMemory = NavigationMemory(),
         textFocus: @escaping @Sendable () -> TextFocus? = { nil },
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
        self.navigationMemory = navigationMemory
        self.textFocus = textFocus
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

    private var advertisement: NWListener.Service {
        var record = ["model": model, "protocol": String(DesktopVersions.supported.maximum)]
        if offersDesktop { record[MacDesktop.highResolution] = "1" }
        return NWListener.Service(name: requestedName, type: "_towa._tcp", domain: "local.", txtRecord: NWTXTRecord(record))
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
            server.service = advertisement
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

    private func updateAccess() {
        let allowed = canControl
        if !allowed { restorePendingLayout() }
        guard let link, link.authorized, workspace != nil else { return }
        if !viewerPause.paused || !allowed || !allowsUsage {
            usageFeed?.update(enabled: allowed && allowsUsage && streamHello?.usageSubtitle == true,
                              at: clock(), now: now()) { [weak self, weak link] usage in
                guard let self, let link, self.link === link, link.authorized else { return }
                var text: String?
                if let usage, self.canControl, self.allowsUsage, let data = try? JSONEncoder().encode(usage) {
                    text = String(decoding: data, as: UTF8.self)
                }
                link.control(.codexUsage(text))
            }
        }
        let sound = allowsSound && capture?.soundAvailable == true
        var capabilities: [HostCapability] = allowed ? Self.controlCapabilities : [.viewOnly]
        capabilities.append(.viewerPause)
        if allowed, workspace?.moves.hasMoves == true { capabilities.append(.restoreWindows) }
        if sound { capabilities.append(.sound) }
        let micAllowed = allowed && allowsMic && microphoneInstalled
        if allowed && library != nil { capabilities.append(.appLibrary) }
        if allowed, let phoneVoice = audio.phoneVoice {
            capabilities.append(.phoneVoice)
            if phoneVoice.selected() != nil {
                capabilities.append(.weType)
                if phoneVoice.settings() == .otherMicrophone { capabilities.append(.weTypeMicrophone) }
            }
            if micAllowed && phoneVoice.dictationUID() == MicrophoneDevice.uid { capabilities.append(.phoneDictation) }
        }
        if micAllowed { capabilities.append(.micDemand) }
        else { audio.endMic() }
        let access = HostCapability.list(capabilities) + (streamHello?.macDesktop == true ? ",\(MacDesktop.available),\(MacDesktop.wallpaper)" : "")
            + (streamHello?.macDesktop == true && streamHello?.cableOnly == true ? ",\(MacDesktop.visibility)" : "")
        guard advertisedAccess != access else { return }
        advertisedAccess = access
        if !sound, audio.stopSound(on: capture) {
            record("sound disabled")
        }
        if !allowed {
            inputs.stopCursor()
            fit?.restore()
            workspace?.moves.restore()
            inputs.release()
            workspace?.suspendNavigation()
            workspace?.stop()
        }
        link.control(.capabilities(access))
        changed()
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
        guard !atMac, let peer = link, peer.lifetime.canResumeLayout, video.pictureShown, !route.switching,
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
        visibleDesktop(false)
        pinnedScreen = nil
        releaseDesktop()
        viewerPause = ViewerPause()
        usageFeed?.update(enabled: false, at: clock(), now: now()) { _ in }
        inputs.stopCursor()
        replacement?.close()
        replacement = nil
        audio.endMic()
        changeTask?.cancel()
        changeTask = nil
        video.resetBitrate()
        monitor?.cancel()
        monitor = nil
        audio.forgetSound()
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
        inputs.release()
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
        if let pinnedScreen, route.switching || desktopID() != pinnedScreen { return false }
        return !viewerPause.paused && route.permitsOutput(generation, allowOthers: allowsOtherDisplays, granted: pinnedScreen, primary: primaryDisplay)
    }

    func displaysChanged(requested: UInt32? = nil) {
        restorePendingLayout()
        guard state == .streaming, let peer = link, let hello = streamHello else { return }
        if let requested { requestedDisplay = requested }
        route.beginChange()
        workspace?.stop()
        inputs.release()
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
                // 5K 屏不可用就结束会话。只断开连接会被观看端当成网络中断，重连后又会新建一块屏幕。
                if pinnedScreen != nil { refuse("display", to: peer) } else { peer.close(reason: .displayChangeFailed) }
            }
        }
    }

    /// 告知观看端要求的屏幕或线路不可用，并结束连接。
    private func refuse(_ kind: String, to peer: HostLink) {
        peer.control(record: DesktopUpdate(t: "desktopUnavailable", kind: kind))
        peer.close(reason: .sharingStopped)
    }

    private func configure(_ content: HostScreens, requested: UInt32?, hello: DesktopInput, peer: HostLink,
                           resuming: WindowLayoutGrace.Layout? = nil) async throws {
        let negotiated = hello.kind == "physicalDisplays"
        let available = content.available(allowOthers: negotiated && allowsOtherDisplays, granted: pinnedScreen)
        if let pinnedScreen {
            guard desktopID() == pinnedScreen, MacDesktop.canShare(pinnedScreen, in: available) else {
                throw LinkError.missingVideo
            }
        }
        let rebuild = try route.choose(available, requested: pinnedScreen ?? requested)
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
            permitted: pinnedScreen.map { [$0] } ?? Set(available.map(\.id)))
        workspace?.catalog = catalog
        let generation = catalog.generation
        func announceDisplay() throws {
            guard negotiated else { return }
            let visible = pinnedScreen == nil ? catalog : DisplayCatalog(items: [current], selected: current.id, generation: generation)
            let message = String(decoding: try JSONEncoder().encode(visible), as: UTF8.self)
            peer.control(rebuild ? .displayChanged(message) : .displayList(message))
        }
        guard rebuild else {
            try announceDisplay()
            // 重选期间被拦截的已编码帧可能是后续帧的参考，复用原采集流时补独立帧。
            if !allowsOtherDisplays || pinnedScreen != nil { capture?.repair() }
            updateAccess()
            return
        }
        workspace?.suspendNavigation()
        guard negotiated || capture == nil else { throw LinkError.missingVideo }
        video.awaitPicture()
        inputs.stopCursor()
        if capture != nil { recordStream() }
        sampling?.lastFrame = nil
        capture?.stop()
        audio.forgetSound()
        let displayID = current.id
        let bounds = current.bounds
        let audio = SystemSound { [weak self, weak peer] id, packets, done in
            Task { @MainActor in
                guard let self, let peer, self.link === peer, self.canPublish(generation), self.allowsSound, self.audio.soundRequest == id else {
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
            if let packet = packets.first, packet.first != DesktopTiles.type || packet[1] & 2 != 0 { self.frames += 1 }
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
        let encoder = try await content.prepare(VideoMode(source: bounds.size, request: hello, refresh: CGDisplayCopyDisplayMode(displayID)?.refreshRate ?? 0), callbacks)
        // 共享可能已在准备期间停止或换人。失效时不创建采集流，也不向新会话发布旧配置。
        guard link === peer, route.catalog?.generation == generation, checkCaptureAccess() else { return }
        let screen = try content.open(current, encoder, audio, callbacks)
        try announceDisplay()
        capture = screen
        record("video \(screen.encoder.profile.rawValue)")
        if viewerPause.paused { screen.setViewerPaused(true) }
        video.restoreBitrate(on: screen)
        peer.control(.videoSettings(screen.encoder.settings))
        let crops = hello.windowCrop == true
        // 新的采集流从整块屏幕开始。先声明整屏范围，手机就不会把同尺寸的新画面
        // 套用到上一块屏幕或上一次连接留下的窗口裁剪上。
        if crops { peer.control(.videoSource(CaptureCrop.source(nil, display: bounds.size, pixels: screen.pixels(for: nil)))) }
        let publish: (CGRect?, Bool) -> Void = { [weak peer, weak screen] region, enabled in
            guard let peer else { return }
            peer.control(WindowFit.message(region, enabled: enabled))
            // 适配窗口时只采集该窗口。先告诉手机新画面覆盖的范围，再切换采集。
            guard crops, let screen else { return }
            let crop = enabled ? region.map { CaptureCrop.rect($0, in: bounds.size) } : nil
            guard crop != screen.crop else { return }
            peer.control(.videoSource(CaptureCrop.source(crop, display: bounds.size, pixels: screen.pixels(for: crop))))
            screen.setCrop(crop)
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
        guard !refusesConnections else {
            connection.cancel()
            return
        }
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
        switch peer.pollUplink(at: now, paused: viewerPause.paused && streamHello?.macDesktop != true) {
        case .release:
            // 投递长文时有序接收循环尚未读取后续心跳。依旧松键，但不能据此截断已收到的正文。
            // 撤权、暂停、切屏和真正的超时断开仍会取消未投递的批次。
            let held = inputs.release(cancelDraft: false)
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
        video.awaitPicture()
        inputs.begin()
        began = clock()
        sampling = nil
        record("connection accepted " + resources().summary, as: .milestone)
        state = .connecting
        defer { if link === peer { disconnect(reason: .transportClosed) } }
        do {
            if !peer.authorized {
                let admission: ((Data) -> Bool)? = isViewing() ? { [weak self] _ in self?.viewerAdmission() == true } : nil
                try await peer.authenticate(store: store, code: pin, now: now, mayResume: admission, progress: { [weak self] step in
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
                        self.audio.recordMicrophone()
                    }
                    guard self.checkSession() else { return }
                    self.updateAccess()
                    self.audio.observeOutput()
                    if self.canControl && !self.viewerPause.paused {
                        self.workspace?.refreshApps()
                        self.workspace?.refreshTextFocus()
                        self.fit?.refresh()
                        if self.video.pictureShown { self.workspace?.refreshNavigation() }
                    }
                }
            }
            let hello = try await peer.receive()
            guard hello.t == "hello", hello.v == peer.version, link === peer else { throw LinkError.rejected }
            guard checkCaptureAccess() else { return }
            guard let key = peer.viewer else { throw LinkError.rejected }
            var credentials = try peer.readCredentials(store)
            try credentials.connected(key, model: hello.msg, identifier: hello.deviceModel, at: now())
            // 此处只更新机型和最近访问时间，授权已持久化且刚刚重新核对。
            do { try store.save(credentials) }
            catch { record("viewer metadata write failed", as: .milestone) }
            currentViewer = credentials.label(for: key)
            peer.lifetime.stage = .display
            record("display requested")
            if hello.cableOnly == true {
                let interfaces = await cableInterfaces()
                guard link === peer, CablePath.matches(peer.socket.connection.currentPath, interfaces: interfaces) else {
                    refuse("cable", to: peer)
                    return
                }
                peer.socket.connection.pathUpdateHandler = { [weak peer] path in
                    if !CablePath.matches(path, interfaces: interfaces) {
                        Task { @MainActor in peer?.close() }
                    }
                }
            }
            var desktop: UInt32?, reclaimed = false
            if peer.version == 2, hello.macDesktop == true, hello.match5K == true, hello.kind == "physicalDisplays" {
                desktop = await prepareDesktop()
                guard link === peer else {
                    // 准备期间已断开，且没有新的连接接手。
                    if link == nil { releaseDesktop() }
                    return
                }
            } else {
                // #53 5K 屏在断开后保留 30 秒。等到本次会话中途才收回，会突然切屏并打断操作。
                reclaimed = await reclaimDesktop()
                guard link === peer else { return }
                if reclaimed { record("desktop display reclaimed", as: .milestone) }
            }
            var content = try await screens()
            // 新建的 5K 屏，或收回后恢复的主屏，可能稍后才出现在可采集列表中。
            for _ in 0..<20 {
                guard link === peer, desktop != nil || reclaimed,
                      !content.items.contains(where: { desktop == nil ? $0.main : $0.id == desktop }) else { break }
                try await Task.sleep(for: .milliseconds(100))
                content = try await screens()
            }
            guard link === peer else { return }
            if peer.version == 2 {
                guard let id = desktop, desktopID() == id, MacDesktop.canShare(id, in: content.available(allowOthers: allowsOtherDisplays, granted: id)) else {
                    refuse("display", to: peer)
                    return
                }
                pinnedScreen = id
                peer.control(record: DesktopUpdate(t: "desktopOffer", kind: hello.lossless == true ? "lossless" : "auto",
                                                  code: Int(id), w: 5120, h: 2880, fps: 60))
                var reply = try await peer.receive()
                // 准备显示器期间，观看端已开始发送心跳。
                while reply.t == "ping" { reply = try await peer.receive() }
                guard link === peer, reply.t == "desktopAccept", reply.code == Int(id), desktopID() == id else { return }
            } else if hello.match5K == true || hello.lossless == true { throw LinkError.rejected }
            if hello.macDesktop == true { visibleDesktop(true) }
            streamHello = hello
            let saved = claimLayout(owner: key, hello: hello, content: content)
            fit = saved?.fit
            let tools = Workspace(link: peer, library: library, scan: navigationScan, textFocus: textFocus,
                                  glyphs: { [weak self] frames in
                await self?.capture?.navigationGlyphs(frames) ?? [:]
            }, memory: navigationMemory,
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
            peer.control(.screens(arrangement: "beside", mirrored: true))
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
                    audio.receive(packet, allowed: allowsMic && canControl)
                    continue
                case .control(var command):
                    if hello.macDesktop != true {
                        command.virtualKey = nil
                        command.scrollPhase = nil
                        command.momentumPhase = nil
                    }
                    event = command
                }
                guard let screen = capture else { continue }
                // 自动回车未完成时先等它，再处理切换、暂停与断开。
                if event.t == "frameAck", pinnedScreen != nil, let id = event.code,
                   event.generation == route.catalog?.generation {
                    if event.kind == "bands" { screen.acknowledgeBands(id) }
                    else { screen.acknowledge(id) }
                    continue
                }
                if event.t == "releaseInput", hello.macDesktop == true {
                    inputs.release()
                    continue
                }
                if event.t == MacDesktop.wallpaper, hello.macDesktop == true {
                    sendWallpaper(to: peer)
                    continue
                }
                // 雷雳观看端切到别的桌面。视频继续发送，其余与暂停时一样收起。
                if event.t == MacDesktop.visibility, hello.macDesktop == true, hello.cableOnly == true, let visible = event.down {
                    visibleDesktop(visible)
                    if !visible {
                        inputs.release()
                        audio.stopSound(on: screen)
                    }
                    record(visible ? "viewer visible" : "viewer hidden", as: .milestone)
                    continue
                }
                let message = await inputs.admit(event)
                guard link === peer else { return }
                if case .viewerActive(let pauseID, let state) = message, let id = pauseID, let active = state {
                    if active {
                        guard viewerPause.resume(id: id, at: clock()) else {
                            peer.lifetime.finish(.viewerBackground)
                            return
                        }
                        updateAccess()
                        peer.control(.viewerResumed(pauseID: id))
                        if hello.macDesktop == true { visibleDesktop(true) }
                        screen.setViewerPaused(false)
                        screen.repair()
                        if canControl {
                            fit?.refresh()
                            tools.refreshApps(requested: true)
                            tools.refreshNavigation(force: true)
                        }
                        record("viewer resumed", as: .milestone)
                    } else if viewerPause.begin(id: id, at: clock(), sustained: hello.macDesktop == true) {
                        if hello.macDesktop == true { route.awaitPicture(); video.awaitPicture() }
                        visibleDesktop(false)
                        inputs.release()
                        inputs.stopCursor()
                        audio.endMic()
                        tools.stop()
                        audio.stopSound(on: screen)
                        screen.setViewerPaused(true)
                        record("viewer paused", as: .milestone)
                    }
                    continue
                }
                let leaving = if case .bye = message { true } else { false }
                if viewerPause.paused && !leaving {
                    if event.t == "ping", hello.macDesktop == true, let sent = event.t0 { peer.control(.pong(screen.encoder.pong(sent))) }
                    continue
                }
                if pinnedScreen != nil && !["ping", "pictureReady", "keyframe", "pointer", "scroll", "key", "sound", "bye"].contains(event.t) { continue }
                if event.isReturnPress, let required = event.afterText, required != postedTextID {
                    record("return skipped textID=\(required)", as: .milestone)
                    continue
                }
                if message.takesFocus { inputs.focusChanged() }
                let beginsCaret = if case .caret(let request) = message { request.kind == "begin" } else { false }
                if audio.holdsVoiceKey, message.takesFocus || beginsCaret {
                    audio.endMic()
                }
                let identified = hello.kind == "physicalDisplays"
                let currentGeneration = !identified || route.accepts(event.generation)
                let interactive = canControl && (identified ? currentGeneration : !route.switching)
                let turn = ViewerTurn(peer: peer, screen: screen, workspace: tools, event: event, identified: identified,
                                      currentGeneration: currentGeneration, interactive: interactive) { [weak self, weak peer] in
                    guard let self, let peer else { return false }
                    return self.link === peer && peer.authorized && !self.viewerPause.paused && self.canControl &&
                        (identified ? self.route.accepts(event.generation) : !self.route.switching)
                }
                switch message {
                // 显示器路由与连接本身由本类处理。
                case .selectDisplay(let requested):
                    guard identified, allowsOtherDisplays, route.accepts(event.generation),
                          let code = requested, let id = UInt32(exactly: code),
                          route.catalog?.items.contains(where: { $0.id == id }) == true else { continue }
                    displaysChanged(requested: id)
                case .ping(let sentAt): if let t = sentAt { peer.control(.pong(screen.encoder.pong(t))) }
                case .pictureReady(let picture):
                    // 首帧就绪推进显示器代次，此后才开放导航并恢复重连前选中的窗口。
                    guard !identified || event.generation == route.catalog?.generation else { continue }
                    route.confirm(event.generation)
                    guard !identified || route.ready, video.pictureReady(picture, generation: event.generation) else { continue }
                    if canControl { tools.refreshNavigation(force: true) }
                    if resumeSelection, canControl, fit?.hasSelection == true {
                        peer.control(.windowRegion(.init(state: "resumeSelected")))
                    }
                    resumeSelection = false
                case .bye: return
                case .pictureProgress, .keyframe, .bitrate:
                    video.handle(message, turn, currentGeneration: route.catalog?.generation)
                case .microphone, .dictate, .sound:
                    audio.handle(message, turn, allowsSound: allowsSound, allowsMic: canControl && allowsMic,
                                 displayReady: route.ready && !route.switching)
                case .apps, .appWindows, .fitWindow, .restoreWindows, .navigation, .media:
                    if await tools.receive(message, turn, allowsOtherDisplays: allowsOtherDisplays) { updateAccess() }
                case .text, .caret, .selection, .cursorSync, .macShortcut, .appShortcut, .pointer, .key, .scroll:
                    guard await inputs.handle(message, turn, postedText: &postedTextID) else { return }
                case .hello, .viewerActive, .canvas, .magnify, .rotate, .screens, .windows, .unknown:
                    // 本版本主机不处理：hello 只在握手时读取，暂停与恢复已在上方处理，缺字段时忽略。
                    // 画布、缩放、旋转、屏幕与窗口消息仅供旧版主机。未知类型留给更新的主机。
                    continue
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

extension HostService: HostSessionState {}
