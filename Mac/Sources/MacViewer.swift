import AppKit
import Network
import Observation
import SwiftUI

/// 解码、读取和密钥状态留在同一个连接 actor。呈现层不接触协议计数器。
extension DesktopSession {
    func watchDesktop(fiveK: Bool, strict: Bool, acknowledge: @escaping @MainActor @Sendable (Int, Bool) -> Void,
                      control: @escaping @MainActor @Sendable (DesktopUpdate) throws -> Void,
                      play: @escaping @MainActor @Sendable (DesktopSound) -> Void,
                      draw: @escaping @MainActor @Sendable (DesktopPixels) -> Void) async throws {
        var decoder = MacDecoder()
        var tiles = DesktopTiles.Reader()
        var bands = DesktopBands.Reader()
        while !Task.isCancelled {
            let data = try await receiveDesktop()
            switch data.first {
            case 0x10:
                let update = try JSONDecoder().decode(DesktopUpdate.self, from: data.dropFirst())
                let message = HostMessage(update)
                if let error = message.terminalError { throw error }
                if update.t == "displayChanged" || update.t == "viewerResumed" { decoder = MacDecoder(); tiles = DesktopTiles.Reader(); bands = DesktopBands.Reader() }
                try await control(update)
            case DesktopBands.type:
                guard fiveK else { throw LinkError.malformed }
                if let buffer = try bands.consume(data) {
                    await acknowledge(bands.last, true)
                    await draw(DesktopPixels(buffer: buffer, exact: true))
                }
            case DesktopTiles.type:
                guard fiveK else { throw LinkError.malformed }
                if let buffer = try tiles.consume(data) {
                    if strict { await acknowledge(tiles.last, false) }
                    await draw(DesktopPixels(buffer: buffer, exact: true))
                }
            case 1, 2:
                guard !strict else { throw LinkError.missingVideo }
                tiles = DesktopTiles.Reader()
                if let buffer = try decoder.consume(data) {
                    let pixels = DesktopPixels(buffer: buffer)
                    guard !fiveK || pixels.size == CGSize(width: 5120, height: 2880) else { throw LinkError.missingVideo }
                    await draw(pixels)
                }
            case SoundOpusPacket.type, DesktopSound.type:
                if let block = try decodeSound(data) { await play(block) }
            default: continue
            }
        }
    }
}

@MainActor @Observable final class MacViewerModel {
    enum Phase: Equatable { case browsing, connecting, pairing, waiting, watching, reconnecting }
    var phase = Phase.browsing
    var items = [MacDestination]()
    /// 成功连接过的地址，以及可供选择的已配对 Mac。
    var saved = [MacDestination]()
    var pairings = [MacPairing]()
    /// 当前会话的路径与屏幕。选择 Mac 时按发现结果确定，重连期间保持不变。
    var wired = false
    var fiveK = false
    /// 会话实际使用的线路。读到前为空。
    var link: DesktopLink?
    /// 对方所共享的屏幕，以及画面每秒最多更新的次数。收到前为空。
    var display: DesktopDisplay?
    var rate: Int?
    /// 对方所共享屏幕的壁纸。重连期间保留。
    var wallpaper: CGImage?
    var sound = false
    var issue: String?
    /// 无法查找其他 Mac，通常是没有本地网络权限。
    var searchFailed = false
    var name = ""
    /// 正在连接的 Mac 的机型文字。
    var machine = ""
    var code = ""
    var incoming = false
    /// 雷雳连接失败的 Mac，可由用户改走局域网。
    var cableFailure: String?
    /// 身份与已有配对不符的 Mac，由用户确认后重新配对。
    var changedIdentity: String?
    var busy: Bool { phase != .browsing }
    /// 正在使用的 Mac。
    var active: MacDestination?
    /// 列表始终包含正在使用的 Mac，即使它已不再广播或尚未保存地址。
    var macs: [MacDestination] {
        var macs = items + saved
        if let active, !macs.contains(where: { $0.id == active.id }) { macs.append(active) }
        return macs.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id > $1.id : order == .orderedAscending
        }
    }
    /// 列表中每台 Mac 自己的状态。`browsing` 表示没有连接它。
    func phase(of item: MacDestination) -> Phase { item.id == active?.id ? phase : .browsing }
    /// 正在使用的 Mac 显示实际线路，其余显示将会使用的线路。
    func wired(_ item: MacDestination) -> Bool { item.id == active?.id ? wired : item.wired }
    var current: MacDestination? { items.first { $0.id == active?.id } }
    /// 断线后现在可以重连的目标。按地址连接的直接重连同一地址，不改连发现到的同名 Mac；其余等重新发现。
    var resumption: MacDestination? {
        guard phase == .reconnecting, !incoming, let active else { return nil }
        if active.direct != nil { return active }
        guard let current, MacDesktop.mayReconnect(wired: wired, cable: current.wired) else { return nil }
        return wired ? current : current.overNetwork
    }

    // 画面上的工具栏与提示
    var controls = false
    var hint = false
    var viewOnly = false
    var fullScreen = false
    var soundAvailable = false
}

/// 只在需要时加入画面，隐藏后移除，不让覆盖层长期参与 5K 画面的合成。
private struct DesktopOverlay: View {
    let model: MacViewerModel
    var fullScreen: () -> Void
    var sound: () -> Void
    var disconnect: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if model.controls {
                HStack(spacing: 4) {
                    if model.fullScreen {
                        Button(action: fullScreen) { Label("Exit Full Screen", systemImage: "arrow.down.right.and.arrow.up.left") }
                    }
                    if model.soundAvailable {
                        Button(action: sound) {
                            if model.sound { Label("Turn Sound Off", systemImage: "speaker.wave.2") }
                            else { Label("Turn Sound On", systemImage: "speaker.slash") }
                        }
                    }
                    Button(action: disconnect) { Label("Disconnect", systemImage: "xmark") }
                }
                .buttonStyle(.accessoryBar).labelStyle(.titleAndIcon)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
            }
            if model.controls && model.hint {
                note("Hold the pointer at the top center to show these controls.")
            }
            if model.viewOnly {
                note("View only. Allow remote control in Towa on the other Mac.")
            }
        }
        .padding(.top, 8).padding(.horizontal, 12)
        .fixedSize()
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.callout)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .glassEffect(.regular, in: .capsule)
    }
}

/// 仅有提示时点按穿过提示，仍由画面处理。
private final class OverlayHost: NSHostingView<DesktopOverlay> {
    var passes = false
    var moved: () -> Void = {}
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); moved() }
    override func setFrameOrigin(_ newOrigin: NSPoint) { super.setFrameOrigin(newOrigin); moved() }
    override func hitTest(_ point: NSPoint) -> NSView? { passes ? nil : super.hitTest(point) }
}

/// Apple 设备图。图片不随源码公开，社区版没有时显示对应的系统符号。
struct MacThumbnail: View {
    let shape: MacShape

    var body: some View {
        Group {
            // 认不出机型时用 iMac 代表一台 Mac。
            if let picture = (shape.thumbnail ?? MacShape.imac.thumbnail).flatMap({ NSImage(named: $0) }) {
                Image(nsImage: picture).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: shape.symbol).resizable().scaledToFit().fontWeight(.light).foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }
}

/// 观看窗口在收到画面前的连接、配对与重连状态。可用的 Mac 列在主窗口。
private struct DesktopProgress: View {
    @Bindable var model: MacViewerModel
    var useNetwork: (MacDestination) -> Void
    var pair: () -> Void
    var cancel: () -> Void
    @FocusState private var entering: Bool

    var body: some View {
        VStack(spacing: 16) {
            MacThumbnail(shape: MacShape.resolve(model.machine, host: model.name)).frame(width: 128, height: 88)
            Text(verbatim: model.name).font(.title2.weight(.medium))
            switch model.phase {
            case .browsing: EmptyView()
            case .pairing:
                Text("Enter the six-digit code shown on the other Mac.").foregroundStyle(.secondary)
                TextField("Pairing code", text: $model.code)
                    .textFieldStyle(.roundedBorder).font(.title.monospacedDigit()).multilineTextAlignment(.center)
                    .frame(width: 176).focused($entering).onAppear { entering = true }
                    .onChange(of: model.code) { _, value in model.code = String(value.filter { $0.isASCII && $0.isNumber }.prefix(6)) }
                HStack {
                    Button("Cancel", action: cancel)
                    Button("Connect", action: pair).keyboardShortcut(.defaultAction).disabled(model.code.count != 6)
                }
            default:
                ProgressView().controlSize(.small)
                Text(model.phase == .reconnecting ? String(localized: "Reconnecting…") : String(localized: "Connecting…"))
                if model.phase == .reconnecting, model.wired, let item = model.current, !item.wired {
                    Text("The Thunderbolt connection was interrupted.").foregroundStyle(.secondary)
                    HStack {
                        Button("Cancel", action: cancel)
                        Button("Use Local Network") { useNetwork(item) }
                    }
                } else {
                    Button("Cancel", action: cancel)
                }
            }
        }
        .padding(28).frame(minWidth: 420, maxWidth: 560, minHeight: 380)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor final class DesktopWindowController: NSObject, NSWindowDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 460),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    let model = MacViewerModel()
    private let speaker: DesktopSpeaker
    private let discovery: MacDiscovery
    private let own: @MainActor @Sendable () -> String?
    private let openSocket: (MacDestination) -> DesktopSocket
    private let addresses: DirectBook
    private let pairings: @Sendable () async throws -> [MacPairing]
    private var addressRead: Task<Void, Never>?
    private let surface: DesktopSurface
    private let stage = NSView()
    private var overlay: OverlayHost?
    private var dwell: Task<Void, Never>?
    private var introduction: Task<Void, Never>?
    private var notice: Task<Void, Never>?
    private var introduced = Set<Bool>()
    private let preferences: UserDefaults
    private var session: DesktopSession?
    private var receive: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var reconnect: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var pending = [DesktopInput]()
    private var generation: Int?
    private var ready = false
    private var admitting = false
    private var allowed = false
    /// 已收到主机声明的能力，此后才能判断是否仅查看。
    private var described = false
    private var soundID = 0
    private var presence = DesktopPresence()
    private var extended = false
    /// 主机接受可见性消息，切走后视频可以继续。
    private var continuous = false
    private var background: NSObjectProtocol?
    private var lastSeen = ContinuousClock.now
    private var desktopSize = CGSize.zero
    private var hostRate: Int?
    private var offersWallpaper = false
    private var exact = false
    private var verified: Data?
    private var targetID: UInt32?
    private var titleKey: String?
    private var peerKey: Data?
    private var destination: MacDestination?
    private var reconnects = ReconnectRule()
    private var returning = false
    private var browsing = false
    private var closesAfterFullScreen = false
    var changed: () -> Void = {}
    /// 会话结束后回到主窗口的列表。
    var returned: () -> Void = {}
    var busy: Bool { model.busy }
    var watching: Bool { model.phase == .watching }
    /// 窗口已露出。滑动切换桌面途中就会成立，早于所在桌面成为当前桌面。
    private var exposed: Bool { window.isVisible && window.occlusionState.contains(.visible) && !window.isMiniaturized }
    var presented: Bool { exposed && window.isOnActiveSpace }

    init(discovery: MacDiscovery, surface: DesktopSurface, speaker: DesktopSpeaker, preferences: UserDefaults,
         own: @escaping @MainActor @Sendable () -> String?, socket: @escaping (MacDestination) -> DesktopSocket,
         addresses: DirectBook, pairings: @escaping @Sendable () async throws -> [MacPairing]) {
        self.addresses = addresses
        self.pairings = pairings
        self.discovery = discovery
        self.surface = surface
        self.speaker = speaker
        self.preferences = preferences
        self.own = own
        self.openSocket = socket
        super.init()
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.minSize = NSSize(width: 440, height: 460)
        window.acceptsMouseMovedEvents = true
        window.center()
        surface.transmit = { [weak self] event in self?.send(event) }
        surface.hover = { [weak self] point in self?.hover(point) }
        surface.blocked = { [weak self] in self?.explainViewOnly() }
        surface.autoresizingMask = [.width, .height]
        stage.addSubview(surface)
        loadAddresses()
    }

    /// 配对记录存在钥匙串里，在后台读取。读取失败时保留现有列表。
    private func loadAddresses() {
        addressRead?.cancel()
        addressRead = Task { [weak self, pairings] in
            guard let paired = try? await pairings(), let self, !Task.isCancelled else { return }
            model.pairings = paired
            model.saved = addresses.targets(paired: paired).map { MacDestination($0) }
        }
    }

    /// 连接用户输入的地址。`account` 是所选的已配对 Mac，为空时配对新 Mac。
    func start(_ address: DirectAddress, account: String?, on screen: NSScreen?) {
        let target = DirectTarget.resolve(address, account: account, saved: model.saved.compactMap(\.direct),
                                          pairings: model.pairings, unique: { String(UUID().uuidString.prefix(6)) })
        start(MacDestination(target), on: screen)
    }

    /// 只忘记地址，配对保留。
    func forget(_ item: MacDestination) {
        guard let target = item.direct, model.phase(of: item) == .browsing else { return }
        addresses.forget(address: target.id)
        model.saved.removeAll { $0.id == item.id }
        loadAddresses()
    }

    /// 把正在使用的观看窗口拿到前面。
    func open() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func incoming(_ active: Bool) { model.incoming = active }
    func yieldHiddenViewer() -> Bool {
        guard !presented, watching || model.phase == .reconnecting else { return false }
        end(returns: false)
        return true
    }

    private func showProgress() {
        window.contentView = NSHostingView(rootView: DesktopProgress(model: model,
            useNetwork: { [weak self] item in
                guard let self else { return }
                // 重连沿用原来的屏幕。
                connect(item.overNetwork, fiveK: model.fiveK)
            }, pair: { [weak self] in self?.pair() }, cancel: { [weak self] in self?.end() }))
    }

    /// 从主窗口的列表开始连接，窗口开在主窗口所在的屏幕。
    func start(_ item: MacDestination, on screen: NSScreen?, repairing: Bool = false) {
        guard !busy, !model.incoming else { return }
        model.issue = nil
        model.cableFailure = nil
        model.changedIdentity = nil
        closesAfterFullScreen = false
        connect(item, fiveK: item.fiveK, repairing: repairing)
        window.title = item.name
        if !window.styleMask.contains(.fullScreen) {
            window.setContentSize(NSSize(width: 460, height: 460))
            if let area = screen?.visibleFrame {
                window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2))
            } else { window.center() }
        }
        showProgress()
        open()
    }

    /// 主窗口显示列表时查找其他 Mac，连接期间也继续，离开后停止。重连需要查找对方，不受此影响。
    func setBrowsing(_ enabled: Bool) {
        guard enabled != browsing else { return }
        browsing = enabled
        model.items = []
        model.searchFailed = false
        if enabled { scan() } else if model.phase != .reconnecting { discovery.stop() }
    }

    /// 重读线路与协商速率。Wi-Fi 的速率会随信号变化，主窗口重新可见时再读一次。
    func refreshLink() {
        guard watching, let session,
              let interface = session.socket.connection.currentPath?.availableInterfaces.first?.name else { return }
        Task { [weak self] in
            let link = await DesktopLink.current(on: interface)
            guard let self, self.session === session else { return }
            // 按地址连接一律视为普通网络，经过雷雳网桥时也不标为雷雳。
            model.link = session.direct != nil && link?.kind == .thunderbolt ? DesktopLink(kind: .other) : link
        }
    }

    /// 对方的壁纸随时可能更换，与本机壁纸在同样的时机重读。旧版主机不提供。
    func requestWallpaper() {
        guard watching, offersWallpaper else { return }
        send(DesktopInput(t: MacDesktop.wallpaper))
    }

    func refresh() {
        guard !busy else { return }
        model.issue = nil
        model.cableFailure = nil
        model.changedIdentity = nil
        browsing = false
        setBrowsing(true)
    }

    private func scan() {
        discovery.start(own: own) { [weak self] items, failed in
            guard let self else { return }
            model.items = items
            model.searchFailed = failed
            if let item = model.resumption { connect(item, fiveK: model.fiveK) }
        }
    }

    /// `closing` 表示窗口正由用户关闭。`returns` 为否时不把主窗口拿到前面。
    func end(_ issue: String? = nil, closing: Bool = false, returns: Bool = true, cableFailed: Bool = false,
             identityChanged: Bool = false) {
        let failure = cableFailed && model.wired ? model.active?.id : nil
        let changedIdentity = identityChanged ? model.active?.id : nil
        reset()
        verified = nil
        peerKey = nil
        destination = nil
        reconnects.reset()
        titleKey = nil
        returning = false
        model.phase = .browsing
        model.name = ""
        model.issue = issue
        model.active = nil
        model.wallpaper = nil
        model.link = nil
        model.display = nil
        model.rate = nil
        model.cableFailure = failure
        model.changedIdentity = changedIdentity
        if !browsing { discovery.stop() }
        // 本次可能新增了配对。
        loadAddresses()
        if !closing {
            // 全屏窗口先退出全屏再关闭，避免留下空白的桌面空间。
            if window.styleMask.contains(.fullScreen) {
                closesAfterFullScreen = true
                window.toggleFullScreen(nil)
            } else { window.close() }
        }
        changed()
        if !closing && returns { returned() }
    }

    @discardableResult
    private func reset() -> Task<Void, Never>? {
        let old = session
        session = nil
        receive?.cancel()
        heartbeat?.cancel()
        reconnect?.cancel()
        writer?.cancel()
        writer = nil
        pending.removeAll()
        targetID = nil
        generation = nil
        model.code = ""
        ready = false
        admitting = false
        presence = DesktopPresence()
        extended = false
        continuous = false
        offersWallpaper = false
        keepAwake(false)
        allowed = false
        described = false
        model.soundAvailable = false
        hideOverlay()
        surface.clear()
        surface.visible = true
        surface.nativeKeys = false
        speaker.stop()
        return old.map { session in Task { await session.finish(.user) } }
    }

    private func connect(_ item: MacDestination, fiveK: Bool, repairing: Bool = false) {
        guard !model.incoming, session == nil else { return }
        if !browsing { discovery.stop() }
        destination = item
        model.active = item
        model.link = nil
        model.display = nil
        model.rate = nil
        hostRate = nil
        model.wired = item.wired
        model.fiveK = fiveK
        model.name = item.name
        model.machine = item.model
        // 按地址重连时每次尝试都直接拨号，界面一直显示正在重新连接。
        model.phase = returning && item.direct != nil ? .reconnecting : .connecting
        model.issue = nil
        let socket = openSocket(item)
        let session = DesktopSession(host: item.name, socket: socket, versions: fiveK ? MacDesktop.extended : .original,
                                     direct: item.direct, repairing: repairing)
        self.session = session
        changed()
        if let interface = item.interface {
            socket.connection.pathUpdateHandler = { [weak socket] path in
                if path.status == .satisfied && !CablePath.matches(path, interfaces: [interface.name]) { socket?.close() }
            }
        }
        receive = Task { [weak self] in
            guard let self else { return }
            do {
                let timeout = Task {
                    try await Task.sleep(for: .seconds(10))
                    socket.close()
                }
                defer { timeout.cancel() }
                let paired = try await session.connect()
                timeout.cancel()
                guard self.session === session else { return }
                if !paired {
                    if verified != nil { throw LinkError.accessRevoked }
                    model.phase = .pairing
                    try await session.finishPairing()
                }
                guard self.session === session, let key = await session.verifiedKey else { return }
                if let verified, verified != key { throw LinkError.identityChanged }
                if let target = item.direct {
                    // 之后的重连与保存的地址都只认这次核对过的身份。
                    guard let pinned = target.verified(with: key) else { throw LinkError.identityChanged }
                    let known = MacDestination(pinned)
                    destination = known
                    model.active = known
                }
                let renames = await session.verifiedRenames
                guard self.session === session else { return }
                if !renames.isEmpty {
                    addresses.rename(renames)
                    loadAddresses()
                }
                if let interface = item.interface, !CablePath.matches(socket.connection.currentPath, interfaces: [interface.name]) {
                    throw LinkError.closed
                }
                peerKey = key
                titleKey = "desktop.fullscreen." + key.base64EncodedString()
                model.phase = .waiting
                try await session.beginDesktop(MacDesktop.hello(wired: item.wired, fiveK: fiveK))
                startHeartbeat(session)
                try await session.watchDesktop(fiveK: fiveK, strict: false, acknowledge: { [weak self] id, bands in
                    guard let self, self.session === session else { return }
                    self.send(DesktopInput(t: "frameAck", kind: bands ? "bands" : nil, code: id))
                }, control: { [weak self] update in
                    guard let self, self.session === session else { return }
                    try self.handle(update)
                }, play: { [weak self] block in
                    guard let self, self.session === session, self.presence.active, block.id == self.soundID else { return }
                    try? self.speaker.play(block)
                }, draw: { [weak self] pixels in
                    guard let self, self.session === session, self.presence.streaming else { return }
                    self.show(pixels, key: key)
                })
            } catch {
                guard self.session === session else { return }
                fail(error)
            }
        }
    }

    private func pair() {
        guard model.phase == .pairing, let session else { return }
        model.phase = .connecting
        let code = model.code
        model.code = ""
        Task {
            do { try await session.submitPairingCode(code) }
            catch { if self.session === session { fail(error) } }
        }
    }

    /// 对方无法提供 5K 屏时改看主屏。等旧连接通知主机后再连接，避免被当成仍在使用。
    private func useMainDisplay() {
        guard let item = destination else { return }
        verified = peerKey
        reconnects.expectBusy()
        let closing = reset()
        model.phase = .connecting
        showProgress()
        reconnect = Task { [weak self] in
            await closing?.value
            guard let self, !Task.isCancelled, model.phase == .connecting else { return }
            connect(item, fiveK: false)
        }
    }

    private func fail(_ error: Error) {
        let link = error as? LinkError
        if verified != nil && reconnects.allows(error) {
            reset()
            returning = true
            model.phase = .reconnecting
            showProgress()
            reconnect = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    guard let self, model.phase == .reconnecting else { return }
                    guard model.active?.direct != nil else { scan(); continue }
                    if let item = model.resumption { connect(item, fiveK: false) }
                }
            }
            return
        }
        switch link {
        case .wrongCode, .pairingExpired, .rejected: end(String(localized: "Pairing failed. Check the code and try again."))
        case .identityChanged where model.active?.direct != nil:
            end(String(localized: "This address doesn’t match the paired Mac. Check the address and your selection."))
        case .identityChanged:
            end(String(localized: "This Mac’s identity has changed. This happens after reinstalling Towa or replacing the Mac. Pair again to keep using it."),
                identityChanged: true)
        case .hostBusy: end(String(localized: "Disconnect the current viewer first."))
        case .updateMac, .updateViewer: end(String(localized: "Update Towa on both Macs."))
        case .endedAtMac, .sharingStopped, .accessRevoked: end(String(localized: "Sharing ended on the other Mac."))
        case .missingVideo, .captureDenied: end(String(localized: "The requested display is unavailable."))
        default: end(String(localized: "Couldn’t connect to this Mac."), cableFailed: true)
        }
    }

    private func startHeartbeat(_ session: DesktopSession) {
        lastSeen = .now
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.session === session else { return }
                if ContinuousClock.now - lastSeen > .seconds(10) { session.socket.close(); return }
                send(.heartbeat())
            }
        }
    }

    private func handle(_ update: DesktopUpdate) throws {
        lastSeen = .now
        if update.t == "desktopUnavailable" {
            if update.kind == "cable" {
                end(String(localized: "Check the Thunderbolt connection."), cableFailed: true)
                throw LinkError.closed
            }
            // 5K 屏由 Towa 自动选用。首次连接时对方无法提供就改看主屏，已看到的 5K 屏消失则结束。
            guard model.fiveK, verified == nil else { throw LinkError.missingVideo }
            useMainDisplay()
            throw LinkError.closed
        }
        if update.t == "desktopOffer" {
            guard model.fiveK, let code = update.code, let id = UInt32(exactly: code),
                  update.w == 5120, update.h == 2880, update.kind == "auto" else { throw LinkError.missingVideo }
            targetID = id
            send(DesktopInput(t: "desktopAccept", code: code))
            return
        }
        if update.t == MacDesktop.wallpaper {
            if let picture = update.img.flatMap(Wallpaper.decode) { model.wallpaper = picture }
            return
        }
        switch HostMessage(update) {
        case .capabilities(let raw):
            let caps = HostCapability.parse(raw)
            extended = caps.contains(MacDesktop.available)
            continuous = model.wired && caps.contains(MacDesktop.visibility)
            if offersWallpaper != caps.contains(MacDesktop.wallpaper) { offersWallpaper.toggle(); requestWallpaper() }
            surface.nativeKeys = extended
            allowed = caps.contains(.control)
            described = true
            let audio = caps.contains(.sound)
            if model.soundAvailable != audio { model.soundAvailable = audio; requestSound() }
            updateControl()
            if allowed { hideNotice() } else { explainViewOnly() }
        case .displayChanged(let json):
            guard let catalog = DisplayCatalog.decode(json), !model.fiveK || catalog.selected == targetID else { throw LinkError.missingVideo }
            generation = catalog.generation
            // 对方中途改为共享另一块屏幕，原来的壁纸不再适用。
            if let shown = model.display, shown.id != catalog.selected { model.wallpaper = nil }
            model.display = catalog.current
            ready = false
            admitting = false
            surface.clear()
            requestWallpaper()
        case .viewerResumed(let id):
            if presence.resumed(id) { ready = false; admitting = false; visibility() }
        case .videoSettings(let settings):
            hostRate = settings.fps
            updateRate()
        default: break
        }
    }

    private func show(_ pixels: DesktopPixels, key: Data) {
        guard let generation, let session, !model.fiveK || targetID != nil else { return }
        if !watching {
            model.phase = .watching
            refreshLink()
            surface.frame = stage.bounds
            window.contentView = stage
            if !returning && !window.styleMask.contains(.fullScreen) {
                window.setContentSize(NSSize(width: 1056, height: 640))
                window.center()
                if let titleKey, preferences.bool(forKey: titleKey) { window.toggleFullScreen(nil) }
            }
            window.makeFirstResponder(surface)
            surface.visible = exposed
            returning = false
            updateRate()
            requestWallpaper()
        }
        desktopSize = pixels.size
        if exact != pixels.exact { exact = pixels.exact; updateControl() }
        if ready || admitting { surface.show(pixels, presented: nil); return }
        admitting = true
        surface.show(pixels) { [weak self] in
            guard let self, self.session === session, generation == self.generation, self.presence.streaming else { return }
            // 首次看到桌面后才保存地址。
            if self.verified == nil, let target = self.destination?.direct {
                self.addresses.remember(target)
                self.loadAddresses()
            }
            self.verified = key
            self.reconnects.reset()
            self.admitting = false
            self.ready = true
            self.send(ViewerMessage.pictureReady(nil).record)
            self.updateControl()
            self.requestSound()
            self.visibility()
            self.introduce()
            self.explainViewOnly()
        }
    }

    /// 观看窗口可以移到刷新率不同的屏幕上。窗口暂时不在任何屏幕上时保留上一次的结果。
    private func updateRate() {
        guard let screen = window.screen else { return }
        let rate = MacDesktop.rate(host: hostRate, screen: screen.maximumFramesPerSecond)
        if model.rate != rate { model.rate = rate }
    }

    private func updateControl() {
        surface.interactive = ready && allowed && presence.active && window.isKeyWindow && presented
        guard watching else { return }
        let size = "\(Int(desktopSize.width)) × \(Int(desktopSize.height))"
        let path = model.wired ? String(localized: "Thunderbolt")
            : model.active?.direct == nil ? String(localized: "Local network") : model.active?.address
        let access = allowed ? "" : " · " + String(localized: "View Only")
        let codec = exact ? "BGRA" : "HEVC"
        window.title = [model.name, path, size, codec].compactMap { $0 }.joined(separator: " · ") + access
    }

    private func requestSound() {
        guard ready, model.soundAvailable, model.sound, presence.active else { return }
        soundID += 1
        send(ViewerMessage.sound(requestID: soundID, enable: true, codec: SoundOpusPacket.request).record)
    }

    func toggleSound() {
        model.sound.toggle()
        if model.sound { requestSound(); return }
        speaker.stop()
        guard ready else { return }
        send(ViewerMessage.sound(requestID: soundID, enable: false).record)
        // 途中的声音属于旧请求，不再播放。
        soundID += 1
    }

    // MARK: 画面上的工具栏与提示

    private var pointerLocation: CGPoint { surface.convert(window.mouseLocationOutsideOfEventStream, from: nil) }

    private func refreshOverlay() {
        guard model.controls || model.viewOnly else {
            overlay?.removeFromSuperview()
            overlay = nil
            surface.reserved = .zero
            return
        }
        if overlay == nil {
            let host = OverlayHost(rootView: DesktopOverlay(model: model,
                fullScreen: { [weak self] in self?.window.toggleFullScreen(nil) },
                sound: { [weak self] in self?.toggleSound() },
                disconnect: { [weak self] in self?.end() }))
            host.translatesAutoresizingMaskIntoConstraints = false
            stage.addSubview(host)
            NSLayoutConstraint.activate([host.topAnchor.constraint(equalTo: stage.topAnchor),
                                         host.centerXAnchor.constraint(equalTo: stage.centerXAnchor)])
            overlay = host
            host.moved = { [weak self] in self?.reserveControls() }
        }
        overlay?.passes = !model.controls
        reserveControls()
    }

    // 按钮、提示和窗口大小都会改变占用区域。
    private func reserveControls() {
        surface.reserved = model.controls ? overlay?.frame ?? .zero : .zero
    }

    private func hideOverlay() {
        dwell?.cancel()
        dwell = nil
        introduction?.cancel()
        introduction = nil
        notice?.cancel()
        notice = nil
        model.controls = false
        model.hint = false
        model.viewOnly = false
        refreshOverlay()
    }

    private func setControls(_ visible: Bool, hint: Bool = false) {
        model.controls = visible
        model.hint = visible && hint
        refreshOverlay()
    }

    private func hover(_ point: CGPoint) {
        guard watching else { return }
        if model.controls {
            if introduction == nil, !surface.reserved.insetBy(dx: -20, dy: -20).contains(point) { setControls(false) }
            return
        }
        guard MacDesktop.summonsControls(point, view: surface.bounds.size) else {
            dwell?.cancel()
            dwell = nil
            return
        }
        guard dwell == nil else { return }
        dwell = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self else { return }
            dwell = nil
            // 按住按键拖动时没有移动通知，按当前指针位置再确认一次。
            guard watching, NSEvent.pressedMouseButtons == 0,
                  MacDesktop.summonsControls(pointerLocation, view: surface.bounds.size) else { return }
            setControls(true)
        }
    }

    /// 每次启动后，窗口与全屏各介绍一次工具栏的位置。
    private func introduce() {
        guard watching, ready, introduced.insert(model.fullScreen).inserted else { return }
        introduction?.cancel()
        setControls(true, hint: true)
        introduction = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self else { return }
            introduction = nil
            model.hint = false
            if surface.reserved.contains(pointerLocation) { refreshOverlay() } else { setControls(false) }
        }
    }

    private func explainViewOnly() {
        guard watching, ready, described, !allowed, presence.active else { return }
        notice?.cancel()
        model.viewOnly = true
        refreshOverlay()
        notice = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.hideNotice()
        }
    }

    private func hideNotice() {
        notice?.cancel()
        notice = nil
        guard model.viewOnly else { return }
        model.viewOnly = false
        refreshOverlay()
    }

    private func send(_ input: DesktopInput) {
        guard let session else { return }
        var event = input
        event.generation = generation
        if event.t == "pointer", event.kind == "move", pending.last?.t == "pointer", pending.last?.kind == "move" {
            pending.removeLast()
        }
        pending.append(event)
        guard writer == nil else { return }
        writer = Task { [weak self] in
            guard let self else { return }
            defer { if self.session === session { writer = nil } }
            while self.session === session && !pending.isEmpty {
                let batch = pending
                pending.removeAll(keepingCapacity: true)
                do { try await session.send(batch) }
                catch { session.socket.close(); return }
            }
        }
    }

    func visibility() {
        guard watching else { return }
        let presented = presented
        surface.visible = exposed
        if !presented {
            surface.interactive = false
            speaker.stop()
        }
        switch presence.update(visible: presented, continuous: continuous, pausable: extended, now: DesktopInput.monotonicMicros) {
        case .leave:
            // 主机随即停止声音。途中的声音属于旧请求，不再播放。
            soundID += 1
            keepAwake(true)
            send(DesktopInput(t: MacDesktop.visibility, down: false))
        case .enter:
            keepAwake(false)
            send(DesktopInput(t: MacDesktop.visibility, down: true))
            requestSound()
        case .pause(let id):
            ready = false
            admitting = false
            surface.hold()
            send(ViewerPause.event(id: id, active: false))
        case .resume(let id): send(ViewerPause.event(id: id, active: true))
        case nil: break
        }
        updateControl()
    }

    /// 窗口不可见时系统会放慢后台应用。视频仍在接收，积压会让切回时的画面过时。
    private func keepAwake(_ enabled: Bool) {
        if enabled, background == nil {
            background = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                               reason: "Receiving the desktop of another Mac")
        } else if !enabled, let background {
            ProcessInfo.processInfo.endActivity(background)
            self.background = nil
        }
    }
    func windowDidChangeOcclusionState(_ notification: Notification) { visibility() }
    func windowDidChangeScreen(_ notification: Notification) { updateRate() }
    func windowDidBecomeKey(_ notification: Notification) { updateControl() }
    func windowDidResignKey(_ notification: Notification) { surface.interactive = false }
    func windowWillClose(_ notification: Notification) { if busy { end(closing: true) } }
    func windowDidEnterFullScreen(_ notification: Notification) {
        model.fullScreen = true
        if let titleKey { preferences.set(true, forKey: titleKey) }
        introduce()
        if model.controls { refreshOverlay() }
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        model.fullScreen = false
        if closesAfterFullScreen {
            closesAfterFullScreen = false
            window.close()
            return
        }
        if let titleKey { preferences.set(false, forKey: titleKey) }
        if introduction == nil { setControls(false) } else { refreshOverlay() }
    }
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        guard watching else { return proposedOptions }
        return [.fullScreen, .hideMenuBar, .hideDock]
    }
}

extension HostIdentity {
    /// 钥匙串可能等待用户解锁，不在主线程读取。
    @concurrent static func loadPairings() async throws -> [MacPairing] { try recordPairings() }
}
