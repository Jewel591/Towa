import SwiftUI
import Network
import TipKit

enum DesktopVoiceSymbol {
    static let microphone = "microphone.fill"
}

struct DesktopView<SettingsContent: View>: View {
    let draftStorage: any DesktopDraftStorage
    let records: MacRecordsModel
    let launchConnection: DesktopLaunchConnection
    let catalog: MacCatalog
    @Bindable var microphone: DesktopMicrophone
    let voiceDraft: VoiceDraft
    let sound: SoundPlayback
    let navigation: DesktopNavigation
    @State private var navigationHistory = NavigationHistory()
    let processResources: @Sendable () -> ProcessResources
    let copySelection: (String) -> Void
    /// 首次引导尚未结束：不搜索设备，不自动连接，本地网络权限要等用户点了继续才询问。
    var blocked = false
    @State private var selection = DesktopSelection()
    @State private var caret: DesktopCaret?
    @State private var voiceSetup = false
    @Environment(\.openURL) private var openURL
    @State private var activity: UUID?
    @AppStorage("desktop.awake") private var keepAwake = true
    @State private var immersive = false
    @State private var saveTask: Task<Void, Never>?
    @State private var storageFailed = false
    /// 设置页是否正在显示。窄屏推入导航栈，宽屏以 sheet 呈现；由根视图持有，用来协调启动弹层。
    @Binding var showSettings: Bool
    @ViewBuilder let settings: () -> SettingsContent
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var showingKeyboard = false
    /// 只用于向 Mac 请求画面尺寸；布局按尺寸类别判断，不看设备类型。
    private var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    /// 高度紧凑（横放的手机）时，控制放在画面两侧。
    private var sideControls: Bool { verticalSizeClass == .compact }
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// 宽屏用分栏：设备列表在侧栏，选中的 Mac 在详情栏，不再弹 sheet。
    private var wide: Bool { sizeClass == .regular }
    @State private var hosts: [String] = []
    private var models: [String: String] {
        get { catalog.models }
        nonmutating set { catalog.models = newValue }
    }
    @State private var invitation: Invitation?
    @State private var offered = false
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private struct Invitation: Identifiable {
        let id: String
        let automatic: Bool
    }
    /// 宽屏侧栏选中的 Mac；详情栏展示它的连接面板。
    @State private var selectedHost: String?
    /// 正在看详情页的那台已配对 Mac。
    @State private var infoHost: String?
    @State private var showGuide = false
    /// 配对码输错后已自动重新发起，提示用户输入 Mac 上的新配对码。
    @State private var codeMismatch = false
    @State private var zoomed = false
    @State private var showAddress = false
    @State private var queuedAddress: DirectTarget?
    @State private var activeAddress: DirectTarget?
    private var savedAddresses: [DirectTarget] { records.direct.targets(paired: records.pairings) }
    @State private var browser: NWBrowser?
    @State private var session: DesktopSession?
    @State private var phase = Phase.browsing
    @State private var code = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var surface: DesktopSurface?
    @State private var appSwitcher: DesktopApps?
    private var apps: DesktopApps? {
        guard let appSwitcher, appSwitcher.isAvailable else { return nil }
        return appSwitcher
    }
    @AppStorage("desktop.pointerRate") private var pointerRate = MotionRate.normal
    @AppStorage("desktop.scrollRate") private var scrollRate = MotionRate.normal
    @AppStorage("desktop.naturalScroll") private var naturalScroll = true
    @AppStorage("desktop.trackpad") private var trackpad = false
    @State private var capabilities = Set<String>()
    @State private var displayCatalog: DisplayCatalog?
    @State private var changingDisplay = false
    @State private var displayMode = DisplayMode.unknown
    @State private var showMirrorHelp = false
    @State private var pendingReturn: ReturnSession?
    @State private var pausedViewerID: Int?
    @State private var backgroundCompletion = UIBackgroundTaskIdentifier.invalid
    @State private var showReconnect = false
    @State private var viewport = DesktopViewport()
    @State private var currentHost: String?
    @State private var codexUsage: CodexUsage?
    @State private var draftID: String?
    @State private var writer: Task<Void, Never>?
    @State private var recovery = ReconnectPolicy()
    @State private var retryJob: Task<Void, Never>?
    @State private var prompt = PromptDraft()
    @State private var draftWindow = DraftWindow()
    @State private var frames = 0
    @State private var inputs = 0
    @State private var job: Task<Void, Never>?
    @State private var deadline: Task<Void, Never>?

    @AppStorage("desktop.auto") private var auto = false
    @AppStorage("desktop.lastAddress") private var lastAddress = ""
    @AppStorage("desktop.last") private var last = ""
    @AppStorage("desktop.resume") private var resume = 120
    @AppStorage("desktop.width") private var width = 0
    @AppStorage("desktop.fps") private var fps = 30
    @AppStorage("desktop.textPriority") private var textPriority = false
    @State private var encoderTarget: DesktopUpdate?
    @AppStorage("desktop.kbps") private var kbps = 12000
    @AppStorage("desktop.hiddenHosts") private var hiddenData = Data()
    private var hidden: [String] { (try? JSONDecoder().decode([String].self, from: hiddenData)) ?? [] }
    private var visibleHosts: [String] { hosts.filter { !hidden.contains($0) } }

    private func setHidden(_ host: String, _ hide: Bool) {
        let names = hidden.filter { $0 != host } + (hide ? [host] : [])
        if let data = try? JSONEncoder().encode(names) { hiddenData = data }
        if hide, host == last { last = "" }
    }

    @State private var discovery = MacSearch()
    @State private var identityChanged = false
    @State private var failure: LocalizedStringKey = "Check the connection and try again."
    @State private var fitPrompt = false
    @State private var manualFit = false
    @AppStorage("desktop.followWindow") private var automaticFit: Bool?
    @AppStorage("desktop.windowContentScale") private var contentScale = WindowContentScale.standard
    @State private var fittedRegion: CGRect?
    private var fitMode: WindowFitMode? {
        guard phase == .ready, !changingDisplay else { return nil }
        return WindowFitMode.resolve(phone: phone, automatic: automaticFit, width: width,
                                     manual: manualFit, capabilities: capabilities)
    }
    private var fitting: Bool { fitMode != nil }
    @State private var fitUnavailable = false
    @State private var exclusivePrompt = false
    @AppStorage("desktop.gestures") private var remoteGestures = false
    @State private var diagnostics = false
    @State private var reportConnection: DesktopReport.Connection?
    @State private var lastReport: DesktopReport?
    @State private var livePreview: DesktopReport?
    @State private var offlinePreview: DesktopReport?
    @State private var responses = 0
    @State private var repairs = 0
    @State private var snapshot = DesktopMetrics.Snapshot.empty
    @State private var requestedResolution: DesktopResolution?
    @State private var actualSize = CGSize.zero
    private var videoSize: String { "\(Int(actualSize.width)) × \(Int(actualSize.height))" }

    enum Phase { case browsing, connecting, pairing, receiving, failed, ready }

    /// 正在连接、配对、等首帧或连接失败：这些状态放在设备列表上方的 sheet 里。
    private var linking: Bool { phase != .browsing && !showingDesktop }
    /// sheet 展示的那台 Mac：连接流程中的那台，否则是邀请或「查看 Mac」选中的那台。
    private var panelHost: String? {
        MacDiscovery.panel(linking: linking, current: currentHost, invited: invitation?.id ?? (wide ? selectedHost : nil))
    }

    private func closePanel() {
        invitation = nil
        selectedHost = nil
        if linking { reset() }
    }

    private var control: Bool { capabilities.contains("control") }
    private var paired: [String] { records.pairings.map(\.host) }
    private var sections: MacDiscovery.Sections {
        MacDiscovery.sections(paired: paired, online: hosts, hidden: hidden, last: last)
    }
    /// 这台 Mac 现在能不能连：在此网络上，或者存有地址。
    private func reachable(_ host: String) -> Bool {
        visibleHosts.contains(host) || savedAddresses.contains { $0.account == host }
    }

    /// 点设备行：在线就连，离线但存有地址就按地址连，都没有则进详情页看原因。
    private func open(_ host: String) {
        if visibleHosts.contains(host) { start(host) }
        else if let target = savedAddresses.first(where: { $0.account == host }) { startDirect(target) }
        else if paired.contains(host) { infoHost = host }
    }

    private var showingDesktop: Bool { surface != nil && (phase == .ready || recovery.hasSession && phase != .failed) }
    private var awake: Bool {
        DesktopPresentation(streaming: phase == .ready, foreground: scenePhase == .active, keepAwake: keepAwake).holdsDisplay
    }

    private struct CanvasRequest: Equatable {
        let sessionID: ObjectIdentifier
        let resolution: DesktopResolution
        let phase: Phase
        let mode: DisplayMode
    }

    private struct FitRequest: Equatable {
        let mode: WindowFitMode
        let scale: WindowContentScale
        let size: DesktopResolution
        let generation: Int?
        let surfaceID: ObjectIdentifier
    }

    private var fitSize: FitRequest? {
        guard pausedViewerID == nil, let fitMode, let surface,
              let size = surface.windowLayout.current?.resolution(width: 0, phone: phone) else { return nil }
        return FitRequest(mode: fitMode, scale: capabilities.contains("windowScale") ? contentScale : .standard,
                          size: size, generation: displayCatalog?.generation, surfaceID: ObjectIdentifier(surface))
    }

    private func fitDesktop() {
        if fitting { surface?.send([DesktopInput(t: "fitWindow", down: false)]) }
        if fitMode == .follow { automaticFit = false }
        manualFit = false
        surface?.fitDesktop()
    }

    private var canvasRequest: CanvasRequest? {
        guard let session, phase == .receiving || phase == .ready,
              let resolution = surface?.windowLayout.current?.resolution(width: width, phone: phone) else { return nil }
        return CanvasRequest(sessionID: ObjectIdentifier(session), resolution: resolution, phase: phase, mode: displayMode)
    }

    private func updateCanvas(_ request: CanvasRequest?) async {
        guard let request, let client = session, let display = surface,
              request.sessionID == ObjectIdentifier(client) else { return }
        if request.phase == .receiving {
            // 首次握手和重连共用窗口的基准尺寸。
            guard requestedResolution == nil else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard !Task.isCancelled, request == canvasRequest, session === client,
                  requestedResolution == nil else { return }
            requestedResolution = request.resolution
            let options = StreamOptions(resolution: request.resolution, fps: fps, kbps: kbps,
                                        device: UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone", textPriority: textPriority,
                                        layoutID: recovery.layoutID)
            // 连接任务由根视图持有，画布重新布局不能取消视频流。
            job = Task {
                do { try await stream(client, display: display, options: options) }
                catch { fail(client, error) }
            }
        } else if let previous = requestedResolution,
                  let event = request.resolution.resize(from: previous, mode: request.mode) {
            let delay = display.windowLayout.resizeDelay
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard !Task.isCancelled, request == canvasRequest, session === client,
                  requestedResolution == previous else { return }
            requestedResolution = request.resolution
            record("canvas \(request.resolution.width)x\(request.resolution.height)")
            display.send([event])
        }
    }

    private var navigationVisibility: NavigationVisibility {
        guard phase == .ready else { return .notReady }
        guard control else { return .viewOnly }
        guard sideControls else { return .regularHeight }
        if immersive { return .immersive }
        if changingDisplay { return .switchingDisplay }
        if showingKeyboard { return .keyboard }
        if apps?.preview != nil { return .preview }
        if apps?.expanded == true { return .shelf }
        if apps?.activating != nil { return .switchingApp }
        guard let snapshot = navigation.snapshot else { return .waiting }
        return snapshot.items.isEmpty ? .empty(snapshot.reason) : .visible
    }

    private var navigationItems: NavigationSnapshot? {
        navigationVisibility == .visible ? navigation.snapshot : nil
    }

    private func traceNavigation(_ state: NavigationVisibility) {
        if let line = navigationHistory.transition(to: state, at: .now) { record(line) }
    }

    private func workspace(_ display: DesktopSurface) -> some View {
        GeometryReader { proxy in
            let rail = DesktopWindowGeometry.railWidth(proxy.safeAreaInsets.leading, proxy.safeAreaInsets.trailing)
            let rails = sideControls && !immersive
            let underToolbar = !sideControls && !immersive
            let top = underToolbar ? proxy.safeAreaInsets.top : 0
            VStack(spacing: 0) {
                picture(display, topInset: top)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .clipped()
                    .overlay(alignment: .top) {
                        if rails, let items = navigationItems, !items.fitsLeft(height: proxy.size.height) {
                            DesktopNavigationBar(model: navigation, send: display.send, snapshot: items, vertical: false)
                                .padding(.top, 4)
                        }
                    }
                    .padding(.horizontal, rails ? rail : 0)
                    .overlay(alignment: .leading) {
                        if rails { sideBar(leading: true, display: display, height: proxy.size.height).frame(width: rail) }
                    }
                    .overlay(alignment: .trailing) {
                        if rails { sideBar(leading: false, display: display, height: proxy.size.height).frame(width: rail) }
                    }
                if !sideControls && !immersive {
                    keyboard(display)
                }
            }
            .background(sideControls ? Color.black : Color.clear)
            .ignoresSafeArea(.container, edges: rails ? .all : (underToolbar ? .top : []))
        }
        .overlay {
            NavigationStatus(model: navigation) { record("navigation press=timeout") }
        }
        .overlay(alignment: .bottom) {
            if let active = caret {
                DesktopCaretBar(session: active, send: { display.send([$0]) },
                                retry: beginCaret, close: endCaret)
                    .id(active.id)
                    .task(id: active.id) {
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                        caret?.receive(id: active.id, kind: "unavailable")
                    }
            }
        }
        .onChange(of: navigationVisibility, initial: true) { _, state in traceNavigation(state) }
        .sheet(isPresented: $showingKeyboard) {
            NavigationStack {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    keyboard(display)
                }
                .navigationTitle("Draft")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingKeyboard = false }
                    }
                }
            }
            .presentationDetents([.height(200), .large])
        }
        .onChange(of: sideControls) { _, _ in
            showingKeyboard = false
            apps?.close()
        }
        .onChange(of: immersive) { _, _ in apps?.close() }
        .onChange(of: showingKeyboard) { _, shown in if shown { apps?.close() } }
    }

    private func picture(_ display: DesktopSurface, topInset: CGFloat) -> some View {
        DesktopCanvas(surface: display, trackpad: trackpad, remoteGestures: remoteGestures && capabilities.contains("gestures"),
                      motion: PointerMotion(pointerRate: pointerRate, scrollRate: scrollRate, natural: naturalScroll))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, min(topInset, display.windowLayout.current?.insets.top ?? 0))
            .background(.black)
            .overlay(alignment: .top) {
                // 视频画布不参与系统滚动边缘效果。只在工具栏下渐隐材质，按钮仍由系统绘制。
                if topInset > 0 {
                    Rectangle()
                        .fill(.regularMaterial)
                        .frame(height: topInset + 12)
                        .mask(LinearGradient(stops: [
                            .init(color: .primary, location: 0.45),
                            .init(color: .primary.opacity(0.62), location: 0.72),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .allowsHitTesting(phase == .ready && !changingDisplay && apps?.acceptsTyping != false)
            .overlay {
                if changingDisplay {
                    ProgressView().padding().background(.regularMaterial, in: Circle())
                } else if phase != .ready && showReconnect {
                    HStack {
                        ProgressView("Reconnecting…")
                        Button("Cancel") { reset() }
                    }.padding().background(.regularMaterial, in: .rect(cornerRadius: 16))
                }
            }
            .overlay(alignment: .top) {
                if capabilities.contains("viewOnly") {
                    Label("View Only", systemImage: "eye")
                        .font(.caption).padding(8).background(.regularMaterial, in: Capsule())
                        .padding(.top, topInset)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if let apps {
                    if !immersive { DesktopAppOverlay(model: apps, landscape: sideControls).padding(.top, topInset) }
                    ActivationStatus(model: apps)
                }
            }
            .overlay(alignment: .top) {
                if microphone.state != .off {
                    HStack(spacing: 0) {
                        Button { microphone.stop() } label: {
                            HStack(spacing: 6) {
                                Image(systemName: microphone.state == .on ? DesktopVoiceSymbol.microphone : "mic.slash").foregroundStyle(microphone.state == .on ? Color.red : .secondary)
                                if microphone.state == .waiting { Text("Waiting for Mac audio input") }
                                else { MicLevelView(meter: microphone.meter) }
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel("Stop Microphone")
                        if microphone.purpose == .forward && microphone.state != .starting {
                            Button { toggleVoice(.dictate) } label: {
                                Image(systemName: "waveform").frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("Start Dictation on Mac")
                        }
                    }
                    .buttonStyle(.plain)
                    .background(.regularMaterial, in: .capsule)
                    .padding(8)
                    .padding(.top, topInset)
                }
            }
            .overlay(alignment: .topTrailing) {
                if immersive { ImmersiveExitButton { immersive = false } }
            }
    }

    @ViewBuilder private func keyboard(_ display: DesktopSurface) -> some View {
        if storageFailed {
            Label("This draft can’t be saved and will be lost when you disconnect.", systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(.secondary)
                .padding(.horizontal, 12)
        }
        DesktopKeyboard(send: { events in
            if phase == .ready { display.send(events) }
        }, prompt: $prompt, connected: phase == .ready && control && apps?.acceptsTyping != false, apps: sideControls ? nil : apps,
           shortcutApp: capabilities.contains("appShortcuts") ? apps?.frontmost : nil,
           supportsSymbols: capabilities.contains("symbolKeys"),
           supportsCaret: capabilities.contains("caret"), openCaret: beginCaret,
           voice: voiceDraft, canDictate: VoiceDraft.available(microphone: microphone.state),
           startVoice: { locale in
               guard !voiceDraft.busy, VoiceDraft.available(microphone: microphone.state) else { return }
               if let stop = sound.pause(.input) { display.send([stop]) }
               voiceDraft.begin(locale: locale, existing: prompt.text) { prompt.text = $0 }
           }) {
            guard !voiceDraft.busy, phase == .ready, apps?.acceptsTyping != false, capabilities.contains("textReceipt"), let event = prompt.enqueue() else { return }
            saveDraft()
            display.send([event])
        }
    }

    // 两侧中段留给灵动岛，左右旋转都能操作。快捷键与输入面板共用原有发送队列。
    private func sideBar(leading: Bool, display: DesktopSurface, height: CGFloat) -> some View {
        // 右侧最多三枚固定应用、两行滚动应用和四枚操作键，优先压缩外边距。
        let contentHeight: CGFloat = leading ? 7 * 44 + 4 : 9 * 44 + 12
        return VStack(spacing: 0) {
            if leading {
                disconnectButton
                railMenu
                if let apps {
                    AppStackButton(model: apps)
                } else if phase != .ready {
                    ProgressView().frame(width: 44, height: 44)
                }
                if let items = navigationItems, items.fitsLeft(height: height) {
                    DesktopNavigationBar(model: navigation, send: display.send, snapshot: items, vertical: true)
                }
                Spacer(minLength: 0)
                Button { display.send(DesktopInput.key(41)) } label: {
                    Text(verbatim: "Esc").sideControl()
                }
                .disabled(!control)
                if capabilities.contains("phoneVoice") { voiceInputButton.disabled(voiceDraft.busy) }
                Button { showingKeyboard = true } label: {
                    Label("Draft", systemImage: prompt.text.isEmpty ? "keyboard" : "keyboard.fill").labelStyle(.iconOnly).sideControl()
                }
            } else {
                if let apps {
                    CodingToolRail(model: apps)
                        .task(id: phase == .ready && !showingKeyboard) {
                            guard phase == .ready, !showingKeyboard, !capabilities.contains("appShortcuts") else { return }
                            while !Task.isCancelled {
                                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                                apps.refreshTools()
                            }
                        }
                } else {
                    Spacer(minLength: 0)
                }
            }
            if !leading {
                desktopKey(.commandReturn, display: display) {
                    HStack(spacing: 2) {
                        Image(systemName: "command")
                        Image(systemName: "return")
                    }
                    .font(.subheadline.weight(.semibold))
                }
                .accessibilityLabel(Text(verbatim: "Command + Enter"))
                .padding(.bottom, 4)
                desktopKey(.paste, display: display) {
                    Text(verbatim: DesktopShortcut.paste.title).font(.subheadline.weight(.semibold))
                }
                .accessibilityLabel("Paste on Mac")
                .padding(.bottom, 4)
                desktopKey(.delete, display: display) {
                    Image(systemName: "delete.left").font(.body.weight(.medium))
                }
                .accessibilityLabel("Delete")
                .id(apps?.frontmost?.id)
                .padding(.bottom, 4)
            }
            desktopKey(.init(code: leading ? 43 : 40, mods: 0), display: display) {
                Text(verbatim: leading ? "Tab" : "Enter")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.65)
            }
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
        .buttonStyle(.borderless)
        .controlSize(.large)
        .font(.body.weight(.medium))
        // 视频两侧是固定黑色画布，控制图标需在两种系统外观下保持可读。
        .tint(.white)
        .padding(.vertical, min(16, max(0, (height - contentHeight) / 2)))
        .environment(\.colorScheme, .dark)
        .disabled(phase != .ready)
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global).integral } action: { bounds in
            record("rail \(leading ? "left" : "right") \(bounds)")
        }
        #endif
    }

    private func toggleVoice(_ purpose: MicPurpose) {
        guard !voiceDraft.busy, phase == .ready, let session else { return }
        if microphone.state != .off && (microphone.purpose != .forward || microphone.state == .starting) {
            microphone.stop()
            return
        }
        guard capabilities.contains("micDemand"),
              purpose != .dictate || capabilities.contains("phoneDictation"),
              purpose != .weType || capabilities.contains("weType") else { voiceSetup = true; return }
        if microphone.state != .off {
            if purpose == .dictate, let surface { microphone.requestDictation(send: surface.send) }
            return
        }
        if let stop = sound.pause(.input) { surface?.send([stop]) }
        microphone.start(client: session, purpose: purpose)
    }

    private var voiceInputButton: some View {
        let stopping = microphone.state != .off && (microphone.purpose != .forward || microphone.state == .starting)
        let weType = capabilities.contains("weType") && microphone.state == .off
        return Button { toggleVoice(weType ? .weType : .dictate) } label: {
            Group {
                if microphone.state == .starting { ProgressView() }
                else if stopping { Image(systemName: "stop.circle.fill").foregroundStyle(.red) }
                else { Image(systemName: DesktopVoiceSymbol.microphone) }
            }
            .font(.title3)
            .sideControl()
        }
        .accessibilityLabel(stopping ? "Stop Microphone" : (weType ? "WeType Voice Input" : "Start Dictation on Mac"))
    }

    private func desktopKey(_ key: DesktopShortcut, display: DesktopSurface, @ViewBuilder label: @escaping () -> some View) -> some View {
        DesktopShortcutButton(key: key, send: display.send) {
            label()
                .frame(width: 48, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 12))
        .environment(\.colorScheme, .dark)
        .fixedSize()
        .disabled(!control || changingDisplay || scenePhase != .active || apps?.acceptsTyping == false)
    }

    private var disconnectButton: some View {
        Button { reset() } label: { Label("Disconnect", systemImage: "xmark").labelStyle(.iconOnly).sideControl(sideControls) }
    }

    private var trackpadButton: some View {
        Button { trackpad.toggle() } label: {
            Image(systemName: trackpad ? "hand.point.up.left.fill" : "hand.point.up.left").sideControl(sideControls)
        }
        .accessibilityLabel(trackpad ? "Use Direct Touch" : "Use Trackpad")
    }

    private var immersiveButton: some View {
        Button { immersive = true } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").sideControl(sideControls) }
            .accessibilityLabel("Hide Controls")
    }

    @ToolbarContentBuilder private var sessionToolbar: some ToolbarContent {
        if !sideControls && (phase == .ready || (phase == .receiving && !showingDesktop)) {
            ToolbarItem(placement: .topBarLeading) { disconnectButton }
            ToolbarItem(placement: .principal) {
                SessionTitle(host: currentHost ?? "", usage: control ? codexUsage : nil)
            }
            if wide {
                // 宽屏放得下：切换指针方式和隐藏控制各占一颗按钮，不进菜单。
                ToolbarItem(placement: .topBarTrailing) { trackpadButton }
                ToolbarItem(placement: .topBarTrailing) { immersiveButton }
            }
            ToolbarItem(placement: .topBarTrailing) { displayMenu }
            if hasSoundItems {
                ToolbarItem(placement: .topBarTrailing) { soundMenu }
            }
            ToolbarItem(placement: .topBarTrailing) { moreMenu }
        }
    }

    // MARK: 会话菜单
    // 三个菜单各管一件事：显示器管画面与 Mac 的显示器排布，声音与语音管音频和听写，更多放其余操作。
    // 横放的手机两侧只有一列按钮，三者合进一个菜单，前两个作为子菜单。

    private var displayMenu: some View {
        displayDialogs(Menu {
            displayItems
            if !wide {
                Section {
                    Button("Hide Controls", systemImage: "arrow.up.left.and.arrow.down.right") { immersive = true }
                }
            }
        } label: {
            Label("Display", systemImage: "display")
        })
        .popoverTip(ExtendedDisplayTip())
    }

    private var soundMenu: some View {
        Menu { soundItems } label: {
            Label("Sound & Voice", systemImage: sound.enabled ? "speaker.wave.2.fill" : "speaker.wave.2")
        }
    }

    private var moreMenu: some View {
        Menu {
            if !wide { pointerItems }
            moreItems
        } label: {
            Label("More", systemImage: "ellipsis")
        }
    }

    private var railMenu: some View {
        displayDialogs(Menu {
            Section {
                Button("Hide Controls", systemImage: "arrow.up.left.and.arrow.down.right") { immersive = true }
            }
            pointerItems
            Section {
                Menu("Display", systemImage: "display") { displayItems }
                if hasSoundItems {
                    Menu("Sound & Voice", systemImage: "speaker.wave.2") { soundItems }
                }
            }
            moreItems
        } label: {
            Label("More", systemImage: "ellipsis").labelStyle(.iconOnly).sideControl()
        })
        .popoverTip(ExtendedDisplayTip())
    }

    /// 两个确认框跟着触发它们的菜单走：宽屏上从菜单按钮弹出，而不是落在窗口正中。
    private func displayDialogs(_ menu: some View) -> some View {
        menu
            .confirmationDialog("Fit Current Mac Window?", isPresented: $fitPrompt, titleVisibility: .visible) {
                Button("Fit Window") { manualFit = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This moves and resizes the front window on your Mac. Fit Desktop restores it unless you move or resize it yourself.")
            }
            .confirmationDialog("Use Only This Display?", isPresented: $exclusivePrompt, titleVisibility: .visible) {
                Button("Use Only This Display", role: .destructive) { surface?.send([DesktopInput(t: "screens", kind: "only")]) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your Mac’s own display may go dark and windows may move. This can turn off mirroring.")
            }
    }

    @ViewBuilder private var displayItems: some View {
        if let catalog = displayCatalog, catalog.items.count > 1 {
            Picker("Mac Display", selection: Binding(get: { catalog.selected }, set: { id in
                guard id != catalog.selected else { return }
                surface?.send([DesktopInput(t: "selectDisplay", code: Int(id))])
            })) {
                ForEach(Array(catalog.items.enumerated()), id: \.element.id) { index, item in
                    Text(verbatim: "\(index + 1). \(item.name)").tag(item.id)
                }
            }
            .pickerStyle(.inline)
            .disabled(changingDisplay)
        }
        Section {
            if width == 0, capabilities.contains("followWindow") {
                Toggle("Automatically Fit Front Window", systemImage: "macwindow.on.rectangle", isOn: Binding(
                    get: { automaticFit ?? phone },
                    set: { enabled in
                        if enabled { manualFit = false; automaticFit = true }
                        else { fitDesktop(); automaticFit = false }
                    }))
                    .disabled(changingDisplay)
            }
            if fitting, capabilities.contains("windowScale") {
                Picker("Window Content Size", selection: $contentScale) {
                    Text("Larger Text").tag(WindowContentScale.largerText)
                    Text("Default").tag(WindowContentScale.standard)
                    Text("More Space").tag(WindowContentScale.moreSpace)
                }
            }
            // 画面没有放大、也没有贴合窗口时，「适应桌面」点了不会有变化。
            Button("Fit Desktop", systemImage: "arrow.up.left.and.down.right.magnifyingglass") { fitDesktop() }
                .disabled(!(fitting || zoomed))
            if capabilities.contains("fitWindow") && !fitting {
                Button("Fit Current Mac Window", systemImage: "macwindow") { fitPrompt = true }
            }
        }
        Section {
            if capabilities.contains("displays"), displayMode == .exclusive {
                Button("Use Alongside Mac Display", systemImage: "rectangle.on.rectangle") {
                    surface?.send([DesktopInput(t: "screens", kind: "beside")])
                }
            } else if capabilities.contains("displays") {
                Button("Use Only This Display", systemImage: "inset.filled.rectangle") { exclusivePrompt = true }
            }
            if capabilities.contains("restoreWindows") {
                Button("Restore Moved Windows", systemImage: "arrow.uturn.backward") {
                    apps?.close()
                    surface?.send([DesktopInput(t: "restoreWindows")])
                }
                .disabled(changingDisplay)
            }
            if displayMode.canBringWindows {
                Button("Bring Windows Here", systemImage: "macwindow.on.rectangle") { surface?.send([.bringWindows]) }
            }
            if displayMode == .extended {
                Button("How to Mirror Your Mac", systemImage: "questionmark.circle") { showMirrorHelp = true }
            }
        } header: {
            switch displayMode {
            case .unknown: EmptyView()
            case .extended: Text("Extended Display")
            case .mirrored: Text("Mirroring")
            case .exclusive: Text("Only This Display")
            }
        }
    }

    private var hasSoundItems: Bool {
        capabilities.contains("sound") || capabilities.contains("micDemand") || microphone.state != .off || control
    }

    @ViewBuilder private var soundItems: some View {
        if capabilities.contains("sound"), sound.enabled || (microphone.state == .off && !voiceDraft.busy && !changingDisplay) {
            Toggle("Play Mac Audio", systemImage: "speaker.wave.2", isOn: Binding(get: {
                sound.enabled
            }, set: { enabled in
                if enabled {
                    surface?.send([sound.begin(id: DesktopInput.monotonicMicros)])
                } else if let stop = sound.end() { surface?.send([stop]) }
            }))
        }
        Section {
            if capabilities.contains("micDemand") && !voiceDraft.busy && VoiceDraft.available(microphone: microphone.state) {
                Button("Use Microphone on Mac", systemImage: "mic") {
                    toggleVoice(.forward)
                }
            } else if microphone.state != .off {
                Button("Stop Microphone", systemImage: "mic.slash") { microphone.stop() }
            }
            if capabilities.contains("phoneVoice") && microphone.purpose == .forward {
                if capabilities.contains("weType") && microphone.state == .off {
                    Button("WeType Voice Input", systemImage: DesktopVoiceSymbol.microphone) { toggleVoice(.weType) }
                        .disabled(voiceDraft.busy)
                }
                Button("Start Dictation on Mac", systemImage: "waveform") { toggleVoice(.dictate) }
                    .disabled(voiceDraft.busy || microphone.state == .starting)
            }
        }
    }

    /// 窄屏没有独立的指针按钮，指针方式放在菜单里。
    @ViewBuilder private var pointerItems: some View {
        Picker("Pointer", selection: $trackpad) {
            Label("Direct Touch", systemImage: "hand.tap").tag(false)
            Label("Trackpad", systemImage: "hand.point.up.left").tag(true)
        }
        .pickerStyle(.inline)
    }

    private func macShortcut(_ action: MacShortcut) {
        guard control, phase == .ready, !changingDisplay, apps?.acceptsTyping != false,
              let request = action.request(front: apps?.frontmost?.bundle) else { return }
        if capabilities.contains("macShortcuts") {
            surface?.send([request])
        } else if let bundle = request.msg, capabilities.contains("appShortcuts") {
            surface?.send([DesktopShortcut(code: action.usage, mods: action.modifier).scopedEvent(bundle: bundle)])
        } else {
            surface?.send(DesktopInput.key(action.usage, mods: action.modifier))
        }
    }

    @ViewBuilder private var moreItems: some View {
        Section {
            if capabilities.contains("gestures") {
                Toggle("Pinch and Rotate in Mac Apps", systemImage: "arrow.trianglehead.2.clockwise.rotate.90", isOn: $remoteGestures)
            }
            if capabilities.contains("caret") {
                Button("Move Cursor", systemImage: "character.cursor.ibeam", action: beginCaret)
            }
            if capabilities.contains("selection") {
                Button("Get Selected Text from Mac", systemImage: "text.viewfinder") {
                    let request = selection.request(id: DesktopInput.monotonicMicros)
                    surface?.send([request])
                }
            }
            if control {
                Menu("Mac Shortcuts", systemImage: "command") {
                    Button("Switch Apps", systemImage: "rectangle.on.rectangle") { macShortcut(.switchApps) }
                    Button("Spotlight Search", systemImage: "magnifyingglass") { macShortcut(.spotlight) }
                    Button("Focus Dock", systemImage: "dock.rectangle") { macShortcut(.focusDock) }
                    Section {
                        Button("Next Window") { macShortcut(.nextWindow) }
                        Button("Minimize Window") { macShortcut(.minimizeWindow) }
                        Button("Close Window", role: .destructive) { macShortcut(.closeWindow) }
                    }
                    .disabled(apps?.frontmost == nil)
                }
                .disabled(apps?.acceptsTyping == false || changingDisplay || phase != .ready)
            }
        }
        Section {
            if control {
                Menu("Pointer & Scrolling", systemImage: "cursorarrow.motionlines") {
                    PointerOptions()
                }
            }
            // 会话中直接改画质，改完自动重新连接一次，新设置随即生效。
            Menu("Video Quality", systemImage: "slider.horizontal.3") {
                VideoQualityPickers(width: $width, fps: $fps, kbps: $kbps)
            }
            Button("Connection Details", systemImage: "chart.xyaxis.line") { diagnostics = true }
        }
    }

    /// 画质变了：保留画面与草稿，断开后立刻用新设置重连，算同一次会话。
    private func restartStream() {
        guard showingDesktop, phase == .ready, let host = currentHost else { return }
        viewport = (surface?.viewport ?? viewport).resumable
        prompt.retry()
        saveDraft()
        retryJob?.cancel()
        deadline?.cancel()
        let ending = retire(.videoSettings)
        stopInput(retainingPicture: true)
        recovery = ReconnectPolicy()
        recovery.connected(at: .now)
        phase = .connecting
        record("video settings changed")
        retryJob = Task {
            await ending?.value
            guard !Task.isCancelled, session == nil, currentHost == host, phase == .connecting else { return }
            start(host, via: activeAddress)
        }
    }

    private func beginCaret() {
        guard phase == .ready, control, !changingDisplay, apps?.acceptsTyping != false,
              capabilities.contains("caret"), let surface else { return }
        showingKeyboard = false
        apps?.close()
        let next = DesktopCaret(id: DesktopInput.monotonicMicros)
        caret = next
        surface.send([next.begin(bundle: apps?.frontmost?.bundle)])
    }

    private func endCaret() {
        if let caret { surface?.send([DesktopInput(t: "caret", kind: "end", t0: caret.id)]) }
        caret = nil
    }

    private var selectionPreview: some View {
        NavigationStack {
            Group {
                switch selection.result {
                case .text(let text):
                    ScrollView {
                        Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                    }
                case .oversized:
                    ContentUnavailableView {
                        Label("Selection Too Large", systemImage: "text.badge.xmark")
                    } description: {
                        Text("Select up to 64 KB of text on your Mac.")
                    }
                case .unavailable:
                    ContentUnavailableView {
                        Label("Can’t Read Selection", systemImage: "text.viewfinder")
                    } description: {
                        Text("Select text in a supported Mac app and try again.")
                    }
                case nil: ProgressView()
                }
            }
            .navigationTitle("Selected Text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    CloseButton { selection = DesktopSelection() }
                }
                if case .text(let text) = selection.result {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Copy") {
                            copySelection(text)
                            selection = DesktopSelection()
                        }
                    }
                }
            }
        }
        .task(id: selection.pending) {
            guard let id = selection.pending else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            selection.timeout(id)
        }
    }

    /// 设备列表连同它的标题与设置入口；窄屏放在导航栈里，宽屏放在分栏的侧栏里。
    private var macList: some View {
        deviceList
            .navigationTitle("Macs")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: openAddressForm) { Label("Connect by Address", systemImage: "plus") }
                        .disabled(linking)
                }
                if let lastReport {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            offered = true
                            offlinePreview = lastReport
                        } label: {
                            Label("Last Connection Report", systemImage: "doc.text.magnifyingglass")
                        }
                        .disabled(linking)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                }
            }
    }

    private func openAddressForm() {
        offered = true
        records.reload()
        guard !records.pairingsUnavailable else { return }
        showAddress = true
    }

    private func infoPage(_ host: String) -> some View {
        MacDetailView(host: host, records: records, model: models[host] ?? "", online: hosts.contains(host),
                      hidden: hidden.contains(host), busy: phase != .browsing,
                      connect: { start(host) }, connectAddress: startDirect, setHidden: { setHidden(host, $0) })
    }

    private func panel(_ host: String) -> some View {
        MacPanel(host: host, model: models[host] ?? "", animated: phase != .failed, lit: phase == .receiving) {
            panelFooter(host)
        }
    }

    /// 宽屏的详情栏：选中或正在连接的那台 Mac，没有时提示从列表里选。详情页从这里推入。
    private var detail: some View {
        NavigationStack {
            Group {
                if let host = panelHost {
                    panel(host)
                        .frame(maxWidth: 560)
                        .frame(maxWidth: .infinity)
                        .toolbar {
                            if linking {
                                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { reset() } }
                            } else if paired.contains(host) {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button { infoHost = host } label: { Label("Mac Details", systemImage: "info.circle") }
                                }
                            }
                        }
                } else {
                    ContentUnavailableView {
                        Label("Select a Mac", systemImage: "desktopcomputer")
                    } description: {
                        Text("Choose a Mac from the list to connect.")
                    }
                }
            }
            .navigationDestination(item: $infoHost) { infoPage($0) }
        }
    }

    /// 三种容器共用本视图的状态：会话画布占满窗口；宽屏是分栏；窄屏是导航栈。
    /// 切换容器只换外壳，连接与会话状态留在本视图，不随窗口宽度变化而重置。
    /// 等待首帧时在连接面板下挂载显示层，取得当前窗口的尺寸。
    private var stage: some View {
        ZStack {
            if let surface {
                NavigationStack {
                    workspace(surface)
                        .navigationTitle(Text(verbatim: currentHost ?? ""))
                        .navigationBarTitleDisplayMode(.inline)
                        // 根视图的沉浸画布没有上一级页面，退出按钮留在画面上。
                        .toolbar(immersive || sideControls ? .hidden : .visible, for: .navigationBar)
                        .toolbarBackground(.hidden, for: .navigationBar)
                        .toolbar { sessionToolbar }
                }
                .scaleEffect(showingDesktop || reduceMotion ? 1 : 0.42)
                .opacity(showingDesktop ? 1 : 0)
                .allowsHitTesting(showingDesktop && pausedViewerID == nil)
                .accessibilityHidden(!showingDesktop)
            }
            if !showingDesktop {
                if wide {
                    NavigationSplitView {
                        macList
                    } detail: {
                        detail
                    }
                } else {
                    NavigationStack {
                        macList
                            .navigationDestination(isPresented: $showSettings) { settings() }
                            .navigationDestination(item: $infoHost) { infoPage($0) }
                    }
                }
            }
        }
    }

    private func sheets(_ view: some View) -> some View {
        view
            .sheet(isPresented: $showAddress, onDismiss: {
                if let target = queuedAddress {
                    queuedAddress = nil
                    startDirect(target)
                }
            }) {
                DirectConnectionForm(pairings: records.pairings, saved: savedAddresses) { address, name in
                    if let name {
                        queuedAddress = savedAddresses.first { $0.address == address && $0.account == name }
                            ?? DirectTarget(address: address, account: name, trust: .paired)
                    } else {
                        let used = records.latest[address.label] != nil || records.pairings.contains { $0.host == address.label }
                        let account = used ? address.label + " · " + UUID().uuidString.prefix(6) : address.label
                        queuedAddress = DirectTarget(address: address, account: account, trust: .new)
                    }
                }
            }
            .sheet(isPresented: Binding(get: { wide && showSettings }, set: { showSettings = $0 })) {
                NavigationStack {
                    settings()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } }
                        }
                }
            }
            .sheet(isPresented: Binding(get: { !wide && panelHost != nil }, set: { if !$0 { closePanel() } })) {
                if let host = panelHost {
                    NavigationStack {
                        panel(host)
                            .ignoresSafeArea(.container, edges: .top)
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) { CloseButton(action: closePanel) }
                            }
                    }
                    // 输入配对码时键盘会占掉半张 sheet，直接用整页高度。
                    .presentationDetents(textSize.isAccessibilitySize || phase == .pairing ? [.large] : [.height(440), .large])
                    .presentationBackground(Color(uiColor: .systemBackground))
                }
            }
            .sheet(isPresented: $showGuide) {
                SetupGuide(firstRun: false) { showGuide = false }
            }
            .sheet(isPresented: Binding(get: { selection.pending != nil || selection.result != nil },
                                       set: { if !$0 { selection = DesktopSelection() } })) {
                selectionPreview
            }
            .sheet(item: $offlinePreview) { report in
                NavigationStack {
                    DesktopReportPreview(report: report)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { CloseButton { offlinePreview = nil } }
                        }
                }
            }
            .sheet(isPresented: $diagnostics, onDismiss: { livePreview = nil }) {
                NavigationStack {
                    Form {
                        Section {
                            DesktopMetricsRows(snapshot: snapshot)
                        } footer: {
                            Text("Frame rate counts frames queued for display. A still desktop may send no frames.")
                        }
                        Section {
                            LabeledContent("Resolution", value: videoSize)
                            if fitting, let region = fittedRegion, let bounds = displayCatalog?.current?.bounds {
                                let w = Int((bounds.width * region.width).rounded())
                                let h = Int((bounds.height * region.height).rounded())
                                LabeledContent("Mac Window Size") { Text(verbatim: "\(w) × \(h) pt") }
                            }
                            if let fps = encoderTarget?.fps {
                                LabeledContent("Frame Rate Limit") { Text("\(fps) fps") }
                            }
                            if let kbps = encoderTarget?.kbps {
                                LabeledContent("Target Bit Rate") {
                                    Text("\(Double(kbps) / 1000, format: .number.precision(.fractionLength(0...2))) Mbps")
                                }
                            }
                        } header: {
                            Text("Video")
                        } footer: {
                            if let note = snapshot.captureNote { Text(note) }
                        }
                        Section("Advanced") {
                            DesktopTraceRows(snapshot: snapshot)
                            LabeledContent("Frames Received", value: String(frames))
                            LabeledContent("Reconnect Attempts", value: String(recovery.attempts))
                            LabeledContent("Responses Received", value: String(responses))
                            LabeledContent("Picture Repairs", value: String(repairs))
                        }
                        Section {
                            Button { livePreview = report() } label: {
                                Label("Diagnostics Preview", systemImage: "doc.text.magnifyingglass")
                            }
                            .disabled(reportConnection == nil)
                        }
                    }
                    .navigationDestination(item: $livePreview) { DesktopReportPreview(report: $0) }
                    .navigationTitle("Connection Details")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) { CloseButton { diagnostics = false } }
                    }
                }.presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showMirrorHelp) {
                NavigationStack {
                    List {
                        Section {
                            Label("While connected, open System Settings > Displays on your Mac.", systemImage: "1.circle.fill")
                            Label("Select the Towa display.", systemImage: "2.circle.fill")
                            Label("Set Use as to mirror the built-in display.", systemImage: "3.circle.fill")
                        } footer: {
                            Text("This keeps your Mac’s display on.")
                        }
                    }
                    .navigationTitle("How to Mirror Your Mac")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) { CloseButton { showMirrorHelp = false } }
                    }
                }
                .presentationDetents([.medium])
            }
    }

    private func alerts(_ view: some View) -> some View {
        view
            .alert("Can’t Fit This Window", isPresented: $fitUnavailable) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("This Mac window can’t be resized.")
            }
            .alert("Mac Audio Input Unavailable", isPresented: Binding(get: {
                voiceSetup || microphone.remoteFailed
            }, set: { if !$0 { voiceSetup = false; microphone.remoteFailed = false } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Install and allow Towa Community Microphone in TowaMac. Select it for Mac Dictation. For WeType, enable push-to-talk and choose Automatic or Towa Community Microphone.")
            }
            .alert("Microphone Unavailable", isPresented: $microphone.failed) {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Check microphone access in Settings, then try again.")
            }
    }

    /// 外接键盘菜单栏里的「会话」命令；没有画面时整组置灰。
    private var sessionActions: DesktopSessionActions? {
        guard showingDesktop, phase == .ready else { return nil }
        return DesktopSessionActions(trackpad: $trackpad, immersive: $immersive, canFit: fitting || zoomed,
                                     disconnect: { reset() }, fit: fitDesktop, details: { diagnostics = true })
    }

    var body: some View {
        alerts(sheets(stage))
        .modifier(SoundLifecycle(playback: sound) { event in surface?.send([event]) })
        .onChange(of: sound.waitingForInput && microphone.state == .off && !voiceDraft.busy, initial: true) { _, ready in
            if ready, let command = sound.resume(.input, id: DesktopInput.monotonicMicros) {
                surface?.send([command])
            }
        }
        .task(id: showingDesktop && phase != .ready && pendingReturn == nil) {
            showReconnect = false
            guard showingDesktop, phase != .ready, pendingReturn == nil else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            showReconnect = true
        }
        .task(id: pendingReturn?.left) {
            guard let saved = pendingReturn, pausedViewerID != nil else { return }
            do { try await Task.sleep(until: saved.left + ViewerPause.limit, clock: .continuous) }
            catch { return }
            guard pendingReturn?.left == saved.left else { return }
            record("suspended limit")
            closeBackgroundStream()
        }
        .task(id: fitSize) { [fitSize] in
            guard let fitSize, let display = surface else { return }
            do { try await Task.sleep(for: display.windowLayout.resizeDelay) } catch { return }
            guard !Task.isCancelled, self.fitSize == fitSize, surface === display else { return }
            display.send([fitSize.mode.event(for: fitSize.size, scale: fitSize.scale)])
            record("fit \(fitSize.mode) \(fitSize.size.width)x\(fitSize.size.height)")
        }
        .task(id: canvasRequest) { [canvasRequest] in await updateCanvas(canvasRequest) }
        .statusBarHidden((immersive || sideControls) && showingDesktop)
        .focusedSceneValue(\.desktopSession, sessionActions)
        .onChange(of: awake, initial: true) { _, value in
            UIApplication.shared.isIdleTimerDisabled = value
            record("awake \(value)")
        }
        .onChange(of: prompt.record) { _, _ in
            saveTask?.cancel()
            guard currentHost != nil else { return }
            saveTask = Task {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                saveDraft()
            }
        }
        // 宽屏侧栏换了选中项：能连的直接连；连不上的只展示面板，并结束正在进行的那次连接。
        .onChange(of: selectedHost) { _, host in
            guard wide, let host else { return }
            infoHost = nil
            if currentHost == host, phase != .browsing { return }
            if reachable(host) { open(host) } else if phase != .browsing { reset() }
        }
        .onChange(of: [width, fps, kbps, textPriority ? 1 : 0]) { _, _ in restartStream() }
        .onChange(of: displayMode) { _, mode in ExtendedDisplayTip.extended = mode == .extended }
        .onChange(of: blocked) { _, value in
            if !value { browse() }
        }
        // 连接成功与失败各给一次触感，结果不只靠画面变化传达。
        .sensoryFeedback(trigger: phase) { old, new in
            if new == .ready, old == .receiving { return .success }
            if new == .failed { return .error }
            return nil
        }
        .sensoryFeedback(trigger: codeMismatch) { _, wrong in wrong ? .error : nil }
        .onChange(of: scenePhase) { _, value in
            if value == .inactive { saveDraft() }
            if value == .background { leaveForeground() }
            if value == .active {
                // 挂起期间 Bonjour 连接会失效，回到前台时把停在失败或等待状态的搜索重新开始。
                if records.pairingsUnavailable { records.reload() }
                if browser != nil, discovery.activate() { searchAgain() }
                resumeIfNeeded(); launchIfNeeded()
            }
        }
        .onAppear { browse() }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            browser?.cancel(); browser = nil; reset(.disappeared)
        }
    }

    private var deviceList: some View {
        DiscoveryGallery(sections: sections, hidden: hidden, last: last, problem: discovery.problem,
            pairingsUnavailable: records.pairingsUnavailable, reloadPairings: records.reload,
            searching: browser != nil, selection: wide ? $selectedHost : nil,
            model: { models[$0] ?? "" }, open: open, info: { infoHost = $0 }, preview: { name in
                offered = true
                invitation = Invitation(id: name, automatic: false)
            }, hide: { setHidden($0, true) },
            restore: { setHidden($0, false) },
            search: { discovery.restart(); searchAgain() },
            openSettings: { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) },
            openAddress: openAddressForm, openGuide: { showGuide = true })
            .task(id: visibleHosts) {
                if let invitation, !visibleHosts.contains(invitation.id) || (invitation.automatic && visibleHosts.count != 1) {
                    self.invitation = nil
                }
                guard let name = MacDiscovery.invitation(visibleHosts, last: last, presented: offered) else { return }
                do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
                guard phase == .browsing, scenePhase == .active, !showSettings, offlinePreview == nil, !blocked, visibleHosts == [name],
                      !offered, discovery.problem == nil, !records.pairingsUnavailable, !paired.contains(name) else { return }
                offered = true
                invitation = Invitation(id: name, automatic: true)
            }
    }

    /// 面板底部的操作区，随连接阶段变化；设备名、机型与渲染图在上方保持不动。
    @ViewBuilder private func panelFooter(_ host: String) -> some View {
        switch phase {
        case .browsing:
            if reachable(host) || !paired.contains(host) {
                Button {
                    if reachable(host) { open(host) } else { closePanel() }
                } label: {
                    Text("Connect").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            } else {
                Text("This Mac is offline. Open Towa on it and join the same network.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        case .connecting:
            if recovery.hasSession { ProgressView("Reconnecting…") }
            else { ProgressView("Connecting…") }
        case .pairing:
            PairingCodeField(code: $code, mismatch: codeMismatch, submit: submit)
                .onAppear {
                    reportConnection?.mark(.fieldShown, at: .now)
                    record("pairing fieldShown")
                }
        case .receiving:
            ProgressView("Receiving desktop…")
        case .failed:
            VStack(spacing: 14) {
                Text(failure).multilineTextAlignment(.center)
                if identityChanged {
                    Button { repair(host) } label: { Text("Pair Again").frame(maxWidth: .infinity) }
                        .buttonStyle(.glassProminent)
                } else {
                    Button { let target = activeAddress; reset(); start(host, via: target) } label: { Text("Try Again").frame(maxWidth: .infinity) }
                        .buttonStyle(.glassProminent)
                }
            }
        case .ready:
            EmptyView()
        }
    }

    private func record(_ message: String) {
        #if DEBUG
        LinkTrace.shared.record(message)
        #endif
    }

    private func launchIfNeeded() {
        // 设置页开着时不自动连接，免得把用户从设置里拉走。
        let route = savedAddresses.first { $0.account == last && $0.id == lastAddress }
        let candidates = route.map { [$0.account] } ?? visibleHosts
        guard phase == .browsing, scenePhase == .active, !showSettings, offlinePreview == nil, !showAddress, !blocked, browser != nil,
              let target = launchConnection.target(last: last, online: candidates, enabled: auto),
              !records.pairingsUnavailable, paired.contains(target) else { return }
        start(target, via: route)
    }

    /// 进入设备列表时开始搜索，失败状态从头算起。
    private func browse() {
        guard browser == nil, !blocked else { return }
        records.reload()
        discovery.restart()
        search()
        launchIfNeeded()
    }

    /// 丢掉当前浏览器重新搜索；失败状态由调用方决定是否清零。
    private func searchAgain() {
        browser?.cancel()
        browser = nil
        search()
    }

    private func search() {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_towa._tcp", domain: "local."), using: .tcp)
        #if DEBUG
        let attempt = NetworkAttempt()
        record(attempt.line("browse start"))
        #endif
        b.stateUpdateHandler = { [weak b] state in
            Task { @MainActor in
                guard let b, browser === b else { return }
                let event: MacSearch.Event
                switch state {
                case .ready: event = .ready
                case .waiting(let error): event = .waiting(dns: Self.dnsCode(error))
                case .failed(let error): event = .failed(dns: Self.dnsCode(error))
                default: return
                }
                #if DEBUG
                switch state {
                case .ready: record(attempt.line("browse ready"))
                case .waiting(let error): record(attempt.line("browse waiting \(error.networkDiagnostic)"))
                case .failed(let error): record(attempt.line("browse failed \(error.networkDiagnostic)"))
                default: break
                }
                #endif
                if discovery.observe(event) {
                    record("search restarted")
                    searchAgain()
                }
            }
        }
        b.browseResultsChangedHandler = { [weak b] results, _ in
            let devices = results.compactMap { result -> (String, String)? in
                if case let .service(name, _, _, _) = result.endpoint {
                    if case .bonjour(let txt) = result.metadata { return (name, txt["model"] ?? "") }
                    return (name, "")
                }
                return nil
            }
            Task { @MainActor in
                guard let b, browser === b else { return }
                models = Dictionary(devices, uniquingKeysWith: { $0.isEmpty ? $1 : $0 })
                hosts = models.keys.sorted()
                #if DEBUG
                record(attempt.line("browse results count=\(hosts.count)"))
                #endif
                launchIfNeeded()
                if phase == .browsing { record("hosts \(hosts.count)") }
            }
        }
        hosts = []
        browser = b
        b.start(queue: .main)
    }

    private static func dnsCode(_ error: NWError) -> Int32? {
        if case .dns(let code) = error { return code }
        return nil
    }

    private func saveDraft() {
        saveTask?.cancel()
        guard let host = draftID, draftWindow.canSave(host, storage: draftStorage) else { return }
        do {
            try draftStorage.save(prompt.record, host: host)
            storageFailed = false
        } catch {
            storageFailed = true
            record("draft write failed")
        }
    }

    private func loadDraft(_ host: String, legacy: String?) -> Bool {
        do {
            prompt = try draftWindow.open(host, legacy: legacy, storage: draftStorage)
            storageFailed = !draftWindow.canSave(host, storage: draftStorage)
        } catch DraftWindow.AccessError.busy {
            failure = "This Mac is open in another window. Close that session and try again."
            phase = .failed
            return false
        } catch {
            storageFailed = true
            record("draft read failed")
        }
        return true
    }

    private func leaveForeground() {
        endCaret()
        guard pendingReturn == nil else { return }
        guard resume > 0, showingDesktop, let host = currentHost else { reset(.background); return }
        viewport = (surface?.viewport ?? viewport).resumable
        pendingReturn = ReturnSession(host: host, left: .now, viewport: viewport)
        saveDraft()
        retryJob?.cancel()
        deadline?.cancel()
        if phase == .ready, !changingDisplay, let surface, session != nil,
           capabilities.contains("viewerPause"), pausedViewerID == nil {
            let id = DesktopInput.monotonicMicros
            pausedViewerID = id
            // 给有序暂停和最终关闭留出有限的执行时间，返回前台或系统提前收回时立即结束。
            backgroundCompletion = UIApplication.shared.beginBackgroundTask(withName: "Towa.SessionClose") {
                guard pausedViewerID == id, pendingReturn != nil else { return }
                record("suspended expired")
                closeBackgroundStream()
            }
            record("suspended task granted=\(backgroundCompletion != .invalid)")
            voiceDraft.cancel()
            microphone.stop()
            sound.end()
            apps?.close()
            surface.suspendInput()
            surface.send([ViewerPause.event(id: id, active: false)])
            record("suspended keeping session")
        } else {
            closeBackgroundStream()
        }
    }

    private func finishBackgroundTask() {
        guard backgroundCompletion != .invalid else { return }
        let task = backgroundCompletion
        backgroundCompletion = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    private func closeBackgroundStream() {
        prompt.retry()
        let closing = retire(.background)
        let task = backgroundCompletion
        backgroundCompletion = .invalid
        if task != .invalid {
            Task {
                await closing?.value
                UIApplication.shared.endBackgroundTask(task)
            }
        }
        endActivity()
        stopInput(retainingPicture: true)
        phase = .connecting
        record("suspended closed")
    }

    private func resumeIfNeeded() {
        guard let saved = pendingReturn else { return }
        finishBackgroundTask()
        pendingReturn = nil
        let live = pausedViewerID != nil && phase == .ready && session != nil && surface != nil
        switch saved.action(at: .now, seconds: resume, live: live) {
        case .close: reset(.background)
        case .reuse:
            guard let id = pausedViewerID, let client = session else { return }
            surface?.send([ViewerPause.event(id: id, active: true)])
            timeout(client, seconds: 2)
            record("foreground checking session")
        case .reconnect:
            if session != nil { closeBackgroundStream() }
            viewport = saved.viewport
            recovery = ReconnectPolicy()
            recovery.connected(at: .now)
            record("foreground reconnect")
            start(saved.host, via: activeAddress)
        }
    }

    @discardableResult
    private func retire(_ reason: ViewerExit) -> Task<Void, Never>? {
        let previous = job
        job = nil
        guard let client = session else { previous?.cancel(); return nil }
        archiveReport(.viewer(reason))
        session = nil
        guard phase == .ready else {
            previous?.cancel()
            client.socket.close()
            return nil
        }
        return Task {
            await client.finish(reason)
            previous?.cancel()
        }
    }

    private func reset(_ reason: ViewerExit = .user) {
        finishBackgroundTask()
        if phase != .browsing { record("end \(reason) phase \(phase) frames \(frames)") }
        prompt.retry()
        saveDraft()
        immersive = false
        showingKeyboard = false
        if let draftID { draftWindow.close(prompt, host: draftID, storage: draftStorage) }
        draftID = nil
        endActivity()
        prompt = PromptDraft()
        currentHost = nil
        activeAddress = nil
        pendingReturn = nil
        viewport = DesktopViewport()
        retryJob?.cancel()
        deadline?.cancel()
        retire(reason)
        recovery = ReconnectPolicy()
        stopInput()
        frames = 0
        inputs = 0
        code = ""
        codeMismatch = false
        phase = .browsing
    }

    // 会话记录从首帧开始，到用户退出、后台保留到期或重连耗尽为止；短暂重连算同一次会话。
    private func endActivity() {
        records.finish(activity)
        activity = nil
    }

    private func timeout(_ client: DesktopSession, seconds: Int) {
        deadline?.cancel()
        deadline = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard session === client else { return }
            record("timeout \(phase)")
            fail(client, phase == .pairing ? LinkError.pairingExpired : LinkError.closed)
        }
    }

    /// 重新配对成功后保留原主机凭据，取消配对不影响原记录。
    private func repair(_ host: String) {
        reset()
        start(host, repairing: true)
    }

    private func startDirect(_ target: DirectTarget) {
        start(target.account, via: target)
    }

    private func start(_ host: String, via target: DirectTarget? = nil, repairing: Bool = false) {
        invitation = nil
        if wide {
            selectedHost = host
            infoHost = nil
        }
        launchConnection.didStartConnection()
        identityChanged = false
        if session != nil || (currentHost != nil && (currentHost != host || activeAddress != target)) { reset() }
        currentHost = host
        activeAddress = target
        let client = DesktopSession(host: host, direct: target, repairing: repairing, resources: processResources)
        session = client
        reportConnection = .init(initialFrames: frames, at: .now)
        #if DEBUG
        client.socket.dial.record("connecting retry=\(recovery.attempts)")
        #endif
        phase = .connecting
        record("connecting")
        timeout(client, seconds: recovery.attempts > 0 ? 5 : 15)
        job = Task {
            do {
                let paired = try await client.connect { id in
                    guard session === client else { return }
                    reportConnection?.handshake(id, at: .now)
                }
                guard session === client else { return }
                if paired { try await receive(client) }
                else if recovery.hasSession { throw LinkError.rejected }
                else {
                    reportConnection?.mark(.pairing, at: .now)
                    phase = .pairing
                    record("pairing requested")
                    timeout(client, seconds: 120)
                    try await client.finishPairing()
                    guard session === client else { return }
                    record("pairing saved")
                    try await receive(client)
                }
            } catch { fail(client, error) }
        }
    }

    private func submit() {
        guard phase == .pairing, let client = session else { return }
        let digits = code
        code = ""
        codeMismatch = false
        phase = .connecting
        reportConnection?.mark(.verifying, at: .now)
        record("pairing autoSubmit")
        timeout(client, seconds: 15)
        Task {
            do { try await client.submitPairingCode(digits) }
            catch { fail(client, error) }
        }
    }

    private func receive(_ client: DesktopSession) async throws {
        reportConnection?.mark(.authenticated, at: .now)
        if let target = client.direct {
            guard let key = await client.verifiedKey, let pinned = target.verified(with: key) else { throw LinkError.identityChanged }
            guard session === client else { return }
            activeAddress = pinned
        }
        guard let binding = await client.verifiedDraft else { throw LinkError.rejected }
        let renames = await client.verifiedRenames
        let handshakeID = await client.handshakeID
        guard session === client else { return }
        recovery.authenticated(handshakeID)
        records.direct.rename(renames)
        if !renames.isEmpty { records.reload() }
        if let draftID, draftID != binding.id { throw LinkError.identityChanged }
        if draftWindow.mustOpen(binding.id, current: draftID, storage: draftStorage) {
            guard loadDraft(binding.id, legacy: binding.legacy) else {
                deadline?.cancel()
                retire(.user)
                return
            }
            draftID = binding.id
        }
        reportConnection?.mark(.receiving, at: .now)
        phase = .receiving
        record("authenticated")
        timeout(client, seconds: 20)
        let display = surface ?? DesktopSurface()
        display.viewport = viewport
        display.viewportChanged = {
            zoomed = $0.zoom > 1
            if fittedRegion != $0.region { fittedRegion = $0.region }
        }
        zoomed = viewport.zoom > 1
        surface = display
    }

    private func report(end: DesktopReport.End? = nil) -> DesktopReport? {
        reportConnection?.report(snapshot: snapshot, size: actualSize, frames: frames, attempts: recovery.attempts,
                                 responses: responses, repairs: repairs, generation: displayCatalog?.generation,
                                 picture: surface?.pictureTiming, end: end, at: .now)
    }

    private func archiveReport(_ end: DesktopReport.End) {
        if let finished = report(end: end) { lastReport = finished }
        reportConnection = nil
    }

    private func stream(_ client: DesktopSession, display: DesktopSurface, options: StreamOptions) async throws {
        guard let peer = await client.verifiedKey, session === client else { return }
        let historyID = peer.base64EncodedString()
        let channel = InputChannel()
        writer = Task {
            do {
                try await channel.drain { events in
                    try await client.send(events) { count, wroteText in
                        guard session === client else { return }
                        if let wroteText { prompt.written(wroteText) }
                        inputs += count
                    }
                }
            } catch { fail(client, error) }
        }
        let began = ContinuousClock.now
        display.waitForPicture(.initial, at: began)
        display.pictureProgress = { timing in
            guard session === client, let generation = displayCatalog?.generation else { return }
            channel.reportPicture(timing, generation: generation)
        }
        display.firstPicture = { [weak display] in
            guard let display, session === client, phase == .receiving else { return }
            channel.generation = displayCatalog?.generation
            let switcher = DesktopApps(send: channel.submit)
            switcher.applyCapabilities(capabilities)
            display.send = { [weak switcher, draft = $prompt] events in
                guard PendingInput.accepts(events, typing: switcher?.acceptsTyping != false) else { return }
                channel.submit(draft.wrappedValue.linkingReturn(events))
            }
            appSwitcher = switcher
            if let activeAddress { records.direct.remember(activeAddress) }
            lastAddress = activeAddress?.id ?? ""
            last = client.host
            if activity == nil { activity = records.begin(host: client.host, historyID: historyID) }
            deadline?.cancel()
            recovery.connected(at: .now)
            if recovery.attempts == 0 && !reduceMotion {
                withAnimation(.easeOut(duration: 0.38)) { phase = .ready }
            } else {
                phase = .ready
            }
            display.send([display.readyEvent(), DesktopInput(t: "cursorSync", down: trackpad)])
            if capabilities.contains("apps") { switcher.refresh() }
            #if DEBUG
            client.socket.dial.record("firstPicture retry=\(recovery.attempts)")
            #endif
            reportConnection?.mark(.ready, at: .now)
            record("picture ready retry \(recovery.attempts)")
        }
        try await client.stream(options: options, control: { event, health in
            guard session === client else { return }
            records.touch(activity)
            snapshot = health.snapshot
            snapshot.renderer = display.rendererReading
            if event.t == "ping" { display.sampleRenderer() }
            responses = health.pongs
            repairs = health.repairs
            #if DEBUG
            if event.t == "data" { record("quality \(event.kind ?? "") rttMS=\(health.roundTripMS ?? -1) \(health.load.summary)") }
            let seconds = (ContinuousClock.now - began).components.seconds
            if seconds.isMultiple(of: 5) || event.t == "keyframe" {
                record("seconds \(seconds) frames \(frames) inputs \(inputs) pongs \(health.pongs) rttMS \(health.roundTripMS ?? -1) repairs \(health.repairs) retries \(recovery.attempts) \(health.load.summary) \(health.loopWait.summary)")
            }
            #endif
        }, sound: { packet in
            guard session === client else { return }
            sound.receive(packet)
        }, updateApps: { reply in
            guard session === client else { return }
            apps?.accept(reply)
            #if DEBUG
            switch reply {
            case .apps(let items):
                let tools = apps?.codingTools.compactMap(\.toolOrder) ?? []
                record("apps count \(items.count) icons \(apps?.icons.count ?? 0) tools \(tools)")
            case .windows(let list): record("windows count \(list.windows.count)")
            case .activation(_, _, let success): record(success ? "app activated" : "app activation failed")
            case .raiseFailed: record("window raise failed")
            case .movement(_, _, let success, _): record(success ? "window moved" : "window move incomplete")
            case .picture, .unavailable, .installed, .icon: break
            }
            #endif
        }, updateDisplay: { update in
            guard session === client else { return }
            if update.t == "caret" {
                caret?.receive(id: update.t0, kind: update.kind)
            } else if update.t == "codexUsage" {
                codexUsage = update.msg.flatMap { try? JSONDecoder().decode(CodexUsage.self, from: Data($0.utf8)) }
            } else if update.t == "viewerResumed" {
                guard let id = pausedViewerID, update.t0 == id, pendingReturn == nil else { return }
                display.waitForPicture(.resume, at: .now)
                display.resumePicture = { [weak display] in
                    guard let display, session === client, pausedViewerID == id else { return }
                    channel.pictureResumed(id: id)
                    pausedViewerID = nil
                    deadline?.cancel()
                    if !changingDisplay {
                        display.send([display.readyEvent(), DesktopInput(t: "cursorSync", down: trackpad)])
                    }
                    record("foreground reused session")
                }
            } else if update.t == "displayChanged" || update.t == "displayList" {
                guard let catalog = DisplayCatalog.decode(update.msg) else { return }
                displayCatalog = catalog
                guard update.t == "displayChanged", phase == .ready else { return }
                changingDisplay = true
                manualFit = false
                fitUnavailable = false
                _ = sound.pause(.display)
                selection = DesktopSelection()
                caret = nil
                apps?.close()
                display.prepareDisplayChange()
                display.waitForPicture(.display, at: .now)
                display.firstPicture = { [weak display] in
                    guard let display, session === client, phase == .ready,
                          displayCatalog?.generation == catalog.generation else { return }
                    channel.generation = catalog.generation
                    changingDisplay = false
                    display.send([display.readyEvent(), DesktopInput(t: "cursorSync", down: trackpad)])
                    if let command = sound.resume(.display, id: DesktopInput.monotonicMicros) {
                        display.send([command])
                    }
                    apps?.refresh()
                    record("display ready \(catalog.generation)")
                }
            } else if update.t == "videoSettings" {
                encoderTarget = update
            } else if update.t == "textReceipt" { prompt.received(update) }
            else if update.t == "sound" {
                if let stop = sound.accept(update) { display.send([stop]) }
            } else if update.t == "selection" { selection.receive(update) }
            else if update.t == "windowRegion" {
                if update.kind == "resumeSelected", control, capabilities.contains("fitWindow") {
                    manualFit = true
                    return
                }
                guard fitting else { return }
                if update.kind == "off", manualFit {
                    manualFit = false
                    fitUnavailable = capabilities.contains("fitWindow")
                }
                display.viewport.focus(update.windowRegion)
            } else if update.t == "navigation" {
                if update.kind == "list", control {
                    navigation.update(update.msg)
                    record("navigation items=\(navigation.snapshot?.items.count ?? 0) state=\(navigation.snapshot?.reason?.rawValue ?? "available")")
                } else if let number = update.t0, let kind = update.kind, let result = NavigationResult(rawValue: kind),
                          navigation.complete(number, result: result) {
                    record("navigation press=\(result.rawValue)")
                }
            } else if update.t == "capabilities" {
                capabilities = Set((update.msg ?? "").split(separator: ",").map(String.init))

                if !capabilities.contains("caret") { caret = nil }
                navigation.receivesResults = capabilities.contains("navigationReceipt")
                appSwitcher?.applyCapabilities(capabilities)
                if !capabilities.contains("micDemand") { microphone.stop() }
                if !capabilities.contains("sound") { sound.end() }
                if capabilities.contains("viewOnly") {
                    selection = DesktopSelection()
                    if fitting { display.fitDesktop() }
                    manualFit = false
                    fitPrompt = false
                    fitUnavailable = false
                    navigation.update(nil)
                } else if phase == .ready {
                    if trackpad { display.send([DesktopInput(t: "cursorSync", down: true)]) }
                    apps?.refresh()
                }
            } else if update.t == "screens" {
                displayMode = DisplayMode(update)
                record("display \(displayMode)")
            } else if update.t == "cursor", !changingDisplay, trackpad, update.t0 == channel.cursorSequence {
                display.updateCursor(update)
            }
        }, firstVideo: { received in
            guard session === client else { return }
            display.markPicture(.received, at: received)
        }) { frame in
            guard session === client, phase == .receiving || phase == .ready else { throw CancellationError() }
            guard display.show(frame, scale: options.resolution.scale) else { return false }
            if actualSize != frame.size {
                actualSize = frame.size
                record("video \(videoSize)")
            }
            frames += 1
            return true
        }
    }

    private func stopInput(retainingPicture: Bool = false) {
        pausedViewerID = nil
        voiceDraft.cancel()
        sound.end()
        sound.failed = false
        microphone.stop()
        microphone.remoteFailed = false
        selection = DesktopSelection()
        caret = nil
        diagnostics = false
        manualFit = false
        fitPrompt = false
        fitUnavailable = false
        exclusivePrompt = false
        responses = 0
        repairs = 0
        snapshot = .empty
        displayCatalog = nil
        changingDisplay = false
        displayMode = .unknown
        traceNavigation(.notReady)
        navigation.receivesResults = false
        navigation.update(nil)
        capabilities = []
        codexUsage = nil
        showMirrorHelp = false
        appSwitcher?.applyCapabilities([])
        appSwitcher = nil
        writer?.cancel()
        writer = nil
        surface?.pictureProgress = nil
        surface?.send = { _ in }
        surface?.suspendInput()
        encoderTarget = nil
        fittedRegion = nil
        requestedResolution = nil
        if !retainingPicture {
            surface = nil
            zoomed = false
        }
    }

    private func fail(_ client: DesktopSession, _ error: Error) {
        guard session === client else { return }
        archiveReport((error as? LinkError).map(DesktopReport.End.link) ?? .network(error as? NWError))
        if error as? LinkError == .endedAtMac {
            record("ended at Mac")
            reset()
            return
        }
        // 明确结束的会话不能随切回前台而恢复。
        if let cause = error as? LinkError, [.captureDenied, .accessRevoked, .sharingStopped].contains(cause) {
            pendingReturn = nil
            finishBackgroundTask()
        }
        if pendingReturn != nil {
            record("suspended stream error \((error as? NWError)?.errorCode ?? 0) \(error as? LinkError ?? .closed)")
            closeBackgroundStream()
            return
        }
        viewport = (surface?.viewport ?? viewport).resumable
        prompt.retry()
        session = nil
        deadline?.cancel()
        job?.cancel()
        client.socket.close()
        code = ""
        if (error as? LinkError) == .wrongCode, !recovery.hasSession {
            // 配对码输错后 Mac 会作废这次配对并换一个新码：直接重新发起，让用户输入新码，不落到失败页。
            codeMismatch = true
            record("pairing challengeRejected")
            start(client.host, via: activeAddress, repairing: client.repairing)
            return
        }
        guard let delay = recovery.retry(after: error, at: .now) else {
            stopInput()
            endActivity()
            immersive = false
            record("failed \(phase) \(error as? LinkError ?? .closed)")
            identityChanged = client.direct == nil && (error as? LinkError) == .identityChanged
            switch error as? LinkError {
            case .hostBusy:
                failure = "This Mac is in use. End the other session and try again."
            case .pairingRead:
                failure = "Can’t read paired Macs. Unlock this device and try again."
            case .pairingWrite:
                failure = "This device couldn’t save the pairing. Unlock it and pair again."
            case .hostPairingStorage:
                failure = "Your Mac couldn’t save the pairing. Check Keychain access on your Mac and try again."
            case .identityChanged where client.direct != nil:
                failure = "This address doesn’t match the paired Mac. Check the address and your selection."
            case .identityChanged: failure = "This Mac’s identity has changed. This happens after reinstalling Towa or replacing your Mac. Pair again to keep using it."
            case .updateMac: failure = "Update Towa on your Mac to connect."
            case .updateViewer: failure = "Update Towa on this device to connect."
            case .pairingExpired: failure = "The pairing code expired. Request a new code."
            case .wrongCode: failure = "Check the six-digit code on your Mac and pair again."
            case .accessRevoked:
                failure = "Your Mac revoked access for this device. Pair again to reconnect."
            case .sharingStopped:
                failure = "Screen sharing stopped on your Mac. Start sharing in Towa on your Mac to reconnect."
            case .rejected: failure = "Your Mac ended or refused the session. Check pairing in Towa."
            case .missingVideo, .captureDenied: failure = "Check Screen Recording access for Towa on your Mac."
            case .malformed: failure = "Unexpected response. Check the Towa version on your Mac."
            default:
                if phase == .receiving { failure = "No picture arrived. Check Screen Recording access on your Mac." }
                else { failure = "Your Mac stopped responding. Check Wi-Fi and make sure Towa is running." }
            }
            phase = .failed
            return
        }
        stopInput(retainingPicture: DesktopPresentation.retainsDesktop(hasPicture: frames > 0, canRetry: true))
        phase = .connecting
        record("retry \(recovery.attempts) cause \(error as? LinkError ?? .closed)")
        retryJob = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, session == nil, phase == .connecting else { return }
            start(client.host, via: activeAddress)
        }
    }
}

private struct SessionTitle: View {
    let host: String
    let usage: CodexUsage?
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: host)
                .font(.subheadline.weight(.semibold))
                .truncationMode(.middle)
            if let usage, usage.valid(at: .now) {
                let period = Duration.seconds(usage.windowDurationMins * 60)
                    .formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow).locale(locale))
                let percent = (Double(usage.usedPercent) / 100).formatted(.percent.locale(locale))
                Text("Codex · \(period) · \(percent) used")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .minimumScaleFactor(0.85)
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

/// 六位配对码：六个明文数字格，填满即提交。实际接收输入的是一个看不见的文本框，系统数字键盘与验证码自动填充照常可用。
private struct PairingCodeField: View {
    @Binding var code: String
    var mismatch = false
    let submit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 12) {
            if mismatch {
                Text("That code didn’t match. Enter the new code shown on your Mac.")
                    .font(.subheadline)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            } else {
                Text("Code shown on your Mac")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ZStack {
                TextField("Code shown on your Mac", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .focused($focused)
                    .tint(.clear)
                    .foregroundStyle(.clear)
                    .labelsHidden()
                HStack(spacing: 10) {
                    ForEach(0..<6, id: \.self) { index in
                        Text(verbatim: digit(index))
                            .font(.title.weight(.semibold).monospacedDigit())
                            .frame(maxWidth: 44, minHeight: 56)
                            .background(.fill.tertiary, in: .rect(cornerRadius: 12))
                            .overlay {
                                // 光标所在的那一格描一圈强调色。
                                if focused, index == code.count {
                                    RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2)
                                }
                            }
                    }
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
            .contentShape(.rect)
            .onTapGesture { focused = true }
        }
        .onAppear { focused = true }
        .onChange(of: code) { _, value in
            let digits = MacDiscovery.pairingCode(value)
            if digits != value { code = digits; return }
            if digits.count == 6 { submit() }
        }
    }

    private func digit(_ index: Int) -> String {
        index < code.count ? String(code[code.index(code.startIndex, offsetBy: index)]) : ""
    }
}


private extension View {
    func sideControl(_ active: Bool = true) -> some View {
        frame(width: active ? 44 : nil, height: active ? 44 : nil)
            .contentShape(Rectangle())
    }
}

private struct MicLevelView: View {
    let meter: MicMeter

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<7, id: \.self) { index in
                Capsule()
                    .fill(meter.level * 7 > Double(index) ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: 3, height: CGFloat(5 + index * 2))
            }
        }
        .accessibilityHidden(true)
    }
}
