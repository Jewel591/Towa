import AppKit
import Network
import IOKit
import ApplicationServices
import SwiftUI
import UniformTypeIdentifiers
import ServiceManagement

@main @MainActor final class TowaHost: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static func advertisedModel() -> String {
        func productName() -> Data? {
            let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
            guard entry != IO_OBJECT_NULL else { return nil }
            defer { IOObjectRelease(entry) }
            return IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Data
        }
        func identifier() -> String {
            var bytes = [UInt8](repeating: 0, count: 256)
            var size = bytes.count
            guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return "" }
            return String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return HostPublication.model(product: productName(), identifier: identifier())
    }

    private let host: HostService
    private let shortcut: StopShortcut
    private var wallpaperRead: Task<Void, Never>?
    private var loginRead: Task<Void, Never>?
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 620),
        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    private let panel = HostPanelModel()
    private lazy var settingsTabs = SettingsTabs(model: panel, actions: actions())
    private lazy var settingsWindow: NSWindow = {
        let window = NSWindow(contentViewController: settingsTabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        SettingsPosition(preferences: preferences).restore(window)
        for event in [NSWindow.didMoveNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(settingsMoved), name: event, object: window)
        }
        return window
    }()
    private let confirmation = Confirmation()
    private let help = HelpLinks(info: Bundle.main.infoDictionary ?? [:],
                                 language: Bundle.main.preferredLocalizations.first,
                                 system: ProcessInfo.processInfo.operatingSystemVersion)
    private var lastPairingWindow: PairingWindow?
    private let tray = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let trayStatus = NSMenuItem()
    private var attention = PairingAttention()
    private let trayToggle = NSMenuItem()
    private let trayEnd = NSMenuItem()
    private let fileToggle = NSMenuItem()
    private let fileEnd = NSMenuItem()
    private let maintenance: HostMaintenance
    /// 更换驱动会重启系统音频，期间不接受新的连接。
    private var changingDriver = false { didSet { host.refusesConnections = changingDriver } }
    private let unfinished = UnfinishedCalls()
    private var quitting = false
    private var viewer: DesktopWindowController?
    private var desktop: TowaDisplay?
    // 虚拟屏与观看端不同步。为 60 Hz 观看端提供更新的采样，减小错过一帧时的等待。
    private static let desktopRefresh: UInt = 120
    // 系统没有公开这个显示器接口。以后的系统移除它时不声明这项能力，观看端直接使用主屏。
    private static let offersDesktop = NSClassFromString("CGVirtualDisplay") != nil
    private var desktopRelease: Task<Void, Never>?
    private var desktopMirror: DesktopMirror?
    private var readyDisplayID: UInt32? {
        guard let id = desktop?.displayID,
              NSScreen.screens.contains(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
                      && $0.backingScaleFactor == 2
              }),
              let mode = CGDisplayCopyDisplayMode(id), mode.pixelWidth == 5120, mode.pixelHeight == 2880,
              mode.width == 2560, mode.height == 1440, abs(mode.refreshRate - Double(Self.desktopRefresh)) < 0.1 else { return nil }
        return id
    }
    private let availability: HostAvailability
    private let preferences: UserDefaults

    private static let reopen = Notification.Name("org.towa.community.Mac.reopen")

    static func main() {
        let app = NSApplication.shared
        let instance: HostInstance
        do {
            let directory = URL.applicationSupportDirectory.appendingPathComponent("org.towa.community.Mac")
            guard let owner = try HostInstance.acquire(in: directory) else {
                DistributedNotificationCenter.default().postNotificationName(reopen, object: nil,
                    userInfo: nil, deliverImmediately: true)
                return
            }
            instance = owner
        } catch {
            app.presentError(error)
            return
        }
        let post: @Sendable (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
        let input = RemoteInput(post: post, now: { ProcessInfo.processInfo.systemUptime },
                                replaceSelection: Controls.replaceSelection,
                                draftKeyboard: .init(post: post, captureFocus: { Controls.draftFocus(frontmost: { NSWorkspace.shared.frontmostApplication }) }))
        let service = HostService(store: .keychain(), activity: .local(), input: input, name: Host.current().localizedName ?? "Towa Mac",
                                  model: Self.advertisedModel(),
                                  now: Date.init, captureAllowed: CGPreflightScreenCaptureAccess, trusted: { AXIsProcessTrusted() }, pin: { String(format: "%06d", Int.random(in: 0...999999)) },
                                  device: MicrophoneDevice.discover, selection: Controls.selectedText, navigationScan: { Controls.scan() }, navigationMemory: .local(.standard),
                                  textFocus: { Controls.textFocus() },
                                  caretTarget: Controls.caretTarget, focused: { WindowFit.frontWindow(onScreen: PreviewBinding.onScreen) },
                                  geometry: WindowFit.screenGeometry,
                                  resources: ProcessResources.current, library: .local(), usage: .local, phoneVoice: .local, outputDevice: SoundRoute.Output.current,
                                  screens: HostScreens.physical, primaryDisplay: PhysicalDisplays.primaryID,
                                  cursorPosition: { CGEvent(source: nil)?.location })
        let availability = HostAvailability(preferences: .standard)
        let shortcut = StopShortcut(register: StopShortcut.install, stop: {
            availability.pause()
            service.stop()
        })
        let controller = TowaHost(host: service, preferences: .standard, shortcut: shortcut, availability: availability, maintenance: .local())
        service.cableInterfaces = { await CablePath.current() }
        service.offersDesktop = offersDesktop
        service.desktopID = { [weak controller] in controller?.readyDisplayID }
        service.prepareDesktop = { [weak controller] in await controller?.prepareDesktop() }
        service.releaseDesktop = { [weak controller] in controller?.releaseDesktop() }
        service.reclaimDesktop = { [weak controller] in await controller?.reclaimDesktop() ?? false }
        service.wallpaper = { await Wallpaper.current([$0])[$0].flatMap(Wallpaper.encode) }
        if let device = MTLCreateSystemDefaultDevice(), let surface = DesktopSurface(device: device) {
            let discovery = MacDiscovery(interfaces: { await CablePath.current() }, makeBrowser: {
                NWBrowser(for: .bonjourWithTXTRecord(type: "_towa._tcp", domain: "local."), using: .tcp)
            })
            let viewer = DesktopWindowController(discovery: discovery, surface: surface, speaker: DesktopSpeaker(),
                preferences: .standard, own: { [weak service] in
                    guard let service, service.sharing else { return nil }
                    return service.name
                }, socket: { DesktopSocket($0.endpoint, interface: $0.interface) },
                addresses: DirectBook(read: { UserDefaults.standard.data(forKey: "viewer.addresses") },
                                      write: { UserDefaults.standard.set($0, forKey: "viewer.addresses") }),
                pairings: { try await HostIdentity.loadPairings() })
            controller.viewer = viewer
            viewer.changed = { [weak controller] in controller?.refresh() }
            viewer.returned = { [weak controller] in controller?.openWindow() }
            service.isViewing = { [weak viewer] in viewer?.busy == true }
            service.viewerAdmission = { [weak viewer] in viewer?.yieldHiddenViewer() == true }
        }
        app.delegate = controller
        withExtendedLifetime((controller, instance)) { app.run() }
    }

    init(host: HostService, preferences: UserDefaults, shortcut: StopShortcut, availability: HostAvailability, maintenance: HostMaintenance) {
        self.maintenance = maintenance
        self.availability = availability
        self.shortcut = shortcut
        self.preferences = preferences
        host.allowsControl = !preferences.bool(forKey: "viewOnly")
        host.allowsUsage = preferences.bool(forKey: "showCodexUsage")
        self.host = host
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = mainMenu()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reopenExisting(_:)),
                                                            name: Self.reopen, object: nil)

        // 菜单栏图标只留状态与最常用的开关；主窗口和设置窗口都能从这里打开。
        let menu = NSMenu()
        trayStatus.isEnabled = false
        menu.addItem(trayStatus)
        menu.addItem(.separator())
        for item in [trayToggle, fileToggle] {
            item.target = self
            item.action = #selector(toggleSharing)
        }
        for item in [trayEnd, fileEnd] {
            item.target = self
            item.action = #selector(disconnect)
            item.title = String(localized: "Disconnect")
        }
        menu.addItem(withTitle: String(localized: "Connect to Mac…"), action: #selector(openViewer), keyEquivalent: "").target = self
        menu.addItem(trayToggle)
        menu.addItem(trayEnd)
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Open Towa"), action: #selector(openWindow), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "Settings…"), action: #selector(openSettingsWindow), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Quit Towa"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        tray.menu = menu

        window.title = "Towa"
        // 标题栏与内容融为一体：不显示标题文字和分隔线，标题仍供窗口菜单与辅助功能使用。
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // 设置入口在工具栏右侧，与系统 App 一致。工具栏只有这一个按钮，不显示标题，也不提供自定义。
        let toolbar = NSToolbar(identifier: "TowaStatus")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 420, height: 500)
        // 主窗口的位置只在旧版运行后才会保存，须在下方设置保存名之前读取。0.2 版在 purpose 里记录选过的用途。
        availability.firstLaunch(usedBefore: CGPreflightScreenCaptureAccess()
            || ["NSWindow Frame TowaStatus", "purpose"].contains { preferences.object(forKey: $0) != nil })
        window.contentView = NSHostingView(rootView: HostPanel(model: panel, viewer: viewer?.model, actions: actions()))
        // 主窗口改为紧凑布局后换了保存名，旧版较高的窗口尺寸不再沿用。
        window.setFrameAutosaveName("TowaStatus")
        if !window.setFrameUsingName("TowaStatus") { window.center() }

        host.changed = { [weak self] in self?.refresh() }
        host.captureRevoked = { [weak self] in self?.availability.captureRevoked() }
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            center.addObserver(self, selector: #selector(suspendHost), name: event, object: nil)
        }
        for event in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            center.addObserver(self, selector: #selector(resumeHost), name: event, object: nil)
        }
        // 切换桌面或离开其他应用的全屏时，窗口不一定收到遮挡或关键窗口变化，配对窗口的可见状态在这里补取一次。
        center.addObserver(self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        refresh()
        openWindow()
        // 开启键盘导航时，系统会把初始焦点给工具栏里的设置按钮，一打开窗口就带一圈焦点环。
        // 初始焦点交还窗口本身，按 Tab 仍能移到设置按钮。
        window.makeFirstResponder(nil)
        if availability.launch(authorized: CGPreflightScreenCaptureAccess()) { host.start() }
    }

    private func actions() -> HostPanelActions {
        HostPanelActions(
            useMac: { [weak self] in self?.viewer?.start($0, on: self?.window.screen) },
            pairAgain: { [weak self] in self?.viewer?.start($0, on: self?.window.screen, repairing: true) },
            connectAddress: { [weak self] in self?.viewer?.start($0, account: $1, on: self?.window.screen) },
            forgetAddress: { [weak self] in self?.viewer?.forget($0) },
            refreshMacs: { [weak self] in self?.viewer?.refresh() },
            showViewer: { [weak self] in self?.openViewer() },
            stopViewing: { [weak self] in self?.viewer?.end() },
            toggleSound: { [weak self] in self?.viewer?.toggleSound() },
            pairingMounted: { [weak self] id in
                guard let self, self.panel.pairing?.id == id else { return }
                self.observePairingWindow(mounted: true)
            },
            showSettings: { [unowned self] pane in showSettings(pane) },
            setSharing: { [unowned self] in setSharing($0) },
            disconnect: { [unowned self] in disconnect() },
            screenPermission: { [unowned self] in screenPermission() },
            networkPermission: {
                if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?privacy-localnetwork") {
                    NSWorkspace.shared.open(url)
                }
            },
            inputPermission: { [unowned self] in inputPermission() },
            setControl: { [unowned self] allowed in
                host.allowsControl = allowed
                preferences.set(!allowed, forKey: "viewOnly")
                refresh()
            },
            setDisplays: { [unowned self] allowed in
                host.allowsOtherDisplays = allowed
                refresh()
            },
            setUsage: { [unowned self] enabled in
                preferences.set(enabled, forKey: "showCodexUsage")
                host.allowsUsage = enabled
                refresh()
            },
            setSound: { [unowned self] allowed in
                host.allowsSound = allowed
                refresh()
            },
            setMic: { [unowned self] allowed in
                host.allowsMic = allowed && host.microphoneInstalled
                refresh()
            },
            changeDriver: { [unowned self] in changeDriver($0) },
            setLogin: { [unowned self] enabled in setLogin(enabled) },
            setAutoShare: { [unowned self] enabled in
                availability.automatic = enabled
                if enabled, !host.sharing, availability.launch(authorized: CGPreflightScreenCaptureAccess()) { host.start() }
                refresh()
            },
            setResume: { [unowned self] enabled in
                availability.resumeAfterSleep = enabled
                refresh()
            },
            revoke: { [unowned self] key in revokeDevice(key) },
            revokeAll: { [unowned self] in revokeAll() },
            copy: { address in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(address, forType: .string)
            },
            export: { [unowned self] in exportDiagnostics() }
        )
    }

    @objc private func openHelp() { help.guide.map { _ = NSWorkspace.shared.open($0) } }
    @objc private func reportProblem() { help.report.map { _ = NSWorkspace.shared.open($0) } }
    @objc private func openPrivacy() { help.privacy.map { _ = NSWorkspace.shared.open($0) } }

    /// 标准的 Mac 菜单栏：App、文件、编辑、窗口、帮助。
    private func mainMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ build: (NSMenu) -> Void) -> NSMenu {
            let menu = NSMenu(title: title)
            build(menu)
            let root = NSMenuItem()
            root.submenu = menu
            main.addItem(root)
            return menu
        }
        _ = add("Towa") { menu in
            menu.addItem(withTitle: String(localized: "About Towa"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Settings…"), action: #selector(openSettingsWindow), keyEquivalent: ",").target = self
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Hide Towa"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
            let others = menu.addItem(withTitle: String(localized: "Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            others.keyEquivalentModifierMask = [.command, .option]
            menu.addItem(withTitle: String(localized: "Show All"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Uninstall Towa…"), action: #selector(uninstall), keyEquivalent: "").target = self
            menu.addItem(withTitle: String(localized: "Quit Towa"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        }
        _ = add(String(localized: "File")) { menu in
            menu.addItem(withTitle: String(localized: "Connect to Mac…"), action: #selector(openViewer), keyEquivalent: "k").target = self
            menu.addItem(.separator())
            menu.addItem(fileToggle)
            menu.addItem(fileEnd)
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Export Diagnostics…"), action: #selector(exportDiagnostics), keyEquivalent: "").target = self
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        }
        _ = add(String(localized: "Edit")) { menu in
            menu.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
            let redo = menu.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
            redo.keyEquivalentModifierMask = [.command, .shift]
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
            menu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
            menu.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
            menu.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        }
        NSApp.windowsMenu = add(String(localized: "Window")) { menu in
            menu.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
            menu.addItem(withTitle: String(localized: "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
            menu.addItem(.separator())
            menu.addItem(withTitle: "Towa", action: #selector(openWindow), keyEquivalent: "0").target = self
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Bring All to Front"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        }
        NSApp.helpMenu = add(String(localized: "Help")) { menu in
            if help.guide != nil {
                menu.addItem(withTitle: String(localized: "Towa Help"), action: #selector(openHelp), keyEquivalent: "?").target = self
            }
            if help.report != nil {
                menu.addItem(withTitle: String(localized: "Report a Problem…"), action: #selector(reportProblem), keyEquivalent: "").target = self
            }
            if help.privacy != nil {
                menu.addItem(withTitle: String(localized: "Privacy Policy"), action: #selector(openPrivacy), keyEquivalent: "").target = self
            }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(withTitle: String(localized: "Export Diagnostics…"), action: #selector(exportDiagnostics), keyEquivalent: "").target = self
        }
        return main
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        checkAuthorization()
        readLogin()
        observePairingWindow()
    }

    func applicationDidResignActive(_ notification: Notification) { observePairingWindow() }
    @objc private func spaceChanged() { observePairingWindow(); viewer?.visibility(); updateHeader() }

    private func checkAuthorization() {
        if availability.permissionChanged(authorized: host.checkCaptureAccess()) { host.start() }
        refresh()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        viewer?.end(closing: true)
        let ending = host.prepareToQuit(), calls = unfinished.settle()
        guard ending != nil || calls != nil else { return .terminateNow }
        quitting = true
        Task {
            await ending?.value
            await calls?.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        host.stop()
        removeDesktop()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if viewer?.busy == true { viewer?.open() } else { openWindow() }
        return true
    }

    @objc private func openViewer() {
        if viewer?.busy == true { viewer?.open() } else { openWindow() }
    }

    /// 只在列表可见时查找其他 Mac。
    private func updateBrowsing() {
        viewer?.setBrowsing(window.isVisible || window.isMiniaturized)
    }

    func windowWillClose(_ notification: Notification) { viewer?.setBrowsing(false) }

    /// 有 Mac 请求 5K 画面时才创建显示器，并让主屏镜像它。平时不占用一块看不见的屏幕。
    private func prepareDesktop() async -> UInt32? {
        desktopRelease?.cancel()
        desktopRelease = nil
        if let id = readyDisplayID, PhysicalDisplays.primaryID() == id { return id }
        removeDesktop()
        guard Self.offersDesktop, let created = TowaDisplay.create(withRefresh: Self.desktopRefresh) else { return nil }
        desktop = created
        if await waitForDesktop(created, ready: { true }), let mirror = DesktopMirror(onto: created.displayID) {
            desktopMirror = mirror
            // 切换主屏后系统会重排屏幕，画面尺寸和主屏都确认后才开始共享。
            if await waitForDesktop(created, ready: { PhysicalDisplays.primaryID() == created.displayID }) {
                return created.displayID
            }
        }
        if desktop === created { removeDesktop() }
        return nil
    }

    private func waitForDesktop(_ created: TowaDisplay, ready: () -> Bool) async -> Bool {
        for _ in 0..<50 {
            guard desktop === created else { return false }
            if readyDisplayID != nil && ready() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func removeDesktop() {
        desktopMirror?.restore()
        desktopMirror = nil
        desktop = nil
    }

    /// 断线后常会马上重连。立即收回会让系统来回移动窗口，因此保留一小段时间。
    private func releaseDesktop() {
        guard desktop != nil else { return }
        desktopRelease?.cancel()
        desktopRelease = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.removeDesktop()
            self?.desktopRelease = nil
        }
    }

    /// 手机等会话直接使用原来的主屏。等系统切回后再返回，避免会话先拿到即将消失的屏幕。
    private func reclaimDesktop() async -> Bool {
        guard let id = desktop?.displayID else { return false }
        desktopRelease?.cancel()
        desktopRelease = nil
        removeDesktop()
        for _ in 0..<50 {
            if desktop != nil { break }
            if let main = PhysicalDisplays.primaryID(), main != id { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    @objc private func reopenExisting(_ notification: Notification) { openWindow() }

    @objc private func openWindow() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        updateScreen()
        updateBrowsing()
    }

    @objc private func openSettingsWindow() { showSettings(nil) }
    @objc private func settingsMoved() { SettingsPosition(preferences: preferences).save(settingsWindow) }

    /// 设置窗口只有一个：已打开时前置，指定分页时切过去。关闭它只是收起，不影响共享。
    private func showSettings(_ pane: SettingsPane?) {
        if let pane { settingsTabs.show(pane) }
        readLogin()
        settingsWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { observePairingWindow(); updateHeader() }
    func windowDidBecomeKey(_ notification: Notification) { observePairingWindow(); updateHeader() }
    func windowDidResignKey(_ notification: Notification) { observePairingWindow() }
    func windowDidMiniaturize(_ notification: Notification) { observePairingWindow() }
    func windowDidDeminiaturize(_ notification: Notification) { observePairingWindow() }

    private func observePairingWindow(mounted: Bool = false) {
        guard let id = panel.pairing?.id else { return }
        let snapshot = PairingWindow(minimized: window.isMiniaturized, visible: window.isVisible,
                                     activeSpace: window.isOnActiveSpace, occluded: !window.occlusionState.contains(.visible),
                                     key: window.isKeyWindow, mounted: mounted || lastPairingWindow?.mounted == true)
        guard snapshot != lastPairingWindow else { return }
        lastPairingWindow = snapshot
        host.recordPairingWindow(snapshot, for: id)
    }

    @objc private func suspendHost(_ notification: Notification) {
        if viewer?.busy == true { viewer?.end(returns: false) }
        availability.suspend(sleep: notification.name == NSWorkspace.willSleepNotification, sharing: host.sharing)
        host.stop()
    }

    @objc private func resumeHost(_ notification: Notification) {
        if availability.resume(sleep: notification.name == NSWorkspace.didWakeNotification,
                               authorized: CGPreflightScreenCaptureAccess()) { host.start() }
    }

    /// 登录项只会在设置里或系统设置里改变，因此只在回到 Towa、打开设置和修改之后读取，不随共享状态反复查询。
    private func readLogin() {
        loginRead?.cancel()
        loginRead = Task { [weak self, login = maintenance.login] in
            guard let enabled = try? await login.enabled(), !Task.isCancelled else { return }
            self?.panel.login = enabled
        }
    }

    /// 开关先停在用户选的位置，系统处理完再以实际状态为准。
    private func setLogin(_ enabled: Bool) {
        let origin = settingsWindow
        loginRead?.cancel()
        panel.login = enabled
        Task {
            do {
                if try await unfinished.run({ [maintenance] in try await maintenance.login.set(enabled) }) { SMAppService.openSystemSettingsLoginItems() }
                readLogin()
            } catch {
                readLogin()
                await report(error, on: origin)
            }
        }
    }

    /// 确认框附着在发起操作的窗口上。那个窗口已关闭或最小化时先把它拿到前面。
    private func confirm(_ alert: NSAlert, on window: NSWindow) async -> Bool {
        await show(alert, on: window) == .alertFirstButtonReturn
    }

    @discardableResult
    private func show(_ alert: NSAlert, on window: NSWindow) async -> NSApplication.ModalResponse {
        front(window)
        return await alert.beginSheetModal(for: window)
    }

    private func front(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func report(_ error: Error, title: String? = nil, on window: NSWindow) async {
        let alert = NSAlert(error: error)
        if let title { alert.messageText = title }
        await show(alert, on: window)
    }

    /// 菜单里发起的操作没有固定窗口：当前在设置窗口就留在设置窗口，否则用主窗口。
    private var commandWindow: NSWindow {
        NSApp.keyWindow === settingsWindow ? settingsWindow : window
    }

    private func changeDriver(_ action: DriverState.Action) {
        let origin = settingsWindow
        Task {
            await confirmation.run(valid: { [unowned self] in
                !changingDriver && maintenance.inspect().allows(action, connected: host.busy)
            }, ask: { [unowned self] in
                let alert = NSAlert()
                if action == .install {
                    alert.messageText = String(localized: "Install Towa Community Microphone?")
                    alert.informativeText = String(localized: "Towa adds an audio driver so a connected device’s microphone can be used on this Mac. You’ll be asked for an administrator password, and sound will pause briefly while audio restarts.")
                    alert.addButton(withTitle: String(localized: "Install"))
                } else {
                    alert.messageText = String(localized: "Remove Towa Community Microphone?")
                    alert.informativeText = String(localized: "Only the Towa audio driver will be removed. This requires an administrator password and briefly interrupts audio.")
                    alert.addButton(withTitle: String(localized: "Remove")).hasDestructiveAction = true
                }
                alert.addButton(withTitle: String(localized: "Cancel"))
                return await confirm(alert, on: origin)
            }, perform: { [unowned self] in
                changingDriver = true
                refresh()
                do {
                    try await unfinished.run { [maintenance] in try await maintenance.change(action) }
                } catch {
                    changingDriver = false
                    refresh()
                    if !(error is CancellationError) {
                        await report(error, title: action == .install ? String(localized: "Couldn’t Install Towa Community Microphone")
                                     : String(localized: "Couldn’t Remove Towa Community Microphone"), on: origin)
                    }
                    return
                }
                host.allowsMic = false
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    guard let self else { return }
                    changingDriver = false
                    refresh()
                }
            })
            refresh()
        }
    }

    @objc private func uninstall() {
        let origin = commandWindow
        Task {
            guard !confirmation.pending else { return }
            guard !host.busy, !changingDriver else {
                let alert = NSAlert()
                alert.messageText = String(localized: "Disconnect devices before managing Towa.")
                await show(alert, on: origin)
                return
            }
            await confirmation.run(valid: { [unowned self] in !host.busy && !changingDriver }, ask: { [unowned self] in
                let alert = NSAlert()
                alert.messageText = String(localized: "Move Towa to the Trash?")
                var message = String(localized: "Towa will quit and stop opening at login. Pairings, settings, and drafts are kept. To revoke access, use Paired Devices first.")
                if maintenance.inspect().present {
                    message += "\n\n" + String(localized: "The audio driver will stay installed. To remove it, use Phone Microphone first.")
                }
                alert.informativeText = message
                alert.addButton(withTitle: String(localized: "Move to Trash")).hasDestructiveAction = true
                alert.addButton(withTitle: String(localized: "Cancel"))
                return await confirm(alert, on: origin)
            }, perform: { [unowned self] in
                let resume = host.sharing
                host.stop()
                do {
                    try await unfinished.run { [maintenance] in try await maintenance.removal.perform() }
                    if !quitting { NSApp.terminate(nil) }
                } catch {
                    if resume { host.start() }
                    refresh()
                    await report(error, on: origin)
                }
            })
        }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        host.displaysChanged()
        updateScreen()
    }

    func windowDidChangeScreen(_ notification: Notification) { updateScreen() }

    private func updateScreen() {
        func describe(_ screen: NSScreen) -> HostPanelModel.Screen? {
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return nil }
            var found = HostPanelModel.Screen(id: id, name: screen.localizedName, builtIn: CGDisplayIsBuiltin(id) != 0)
            guard let mode = CGDisplayCopyDisplayMode(id) else { return found }
            found.size = CGSize(width: mode.width, height: mode.height)
            found.pixels = CGSize(width: mode.pixelWidth, height: mode.pixelHeight)
            // 缩放分辨率先画得比显示器大，再缩到显示器的原生像素。
            if mode.pixelWidth > mode.width,
               let all = CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode],
               let native = all.first(where: { $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 }), native.pixelWidth < mode.pixelWidth {
                found.pixels = CGSize(width: native.pixelWidth, height: native.pixelHeight)
            }
            found.rate = mode.refreshRate > 0 ? mode.refreshRate : Double(screen.maximumFramesPerSecond)
            return found
        }
        // Towa 5K 屏由本机提供给其他设备，不是接着的显示器。
        let all = NSScreen.screens.sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }.compactMap(describe)
            .filter { CGDisplayVendorNumber($0.id) != TowaDisplayVendor }
        if panel.screens != all { panel.screens = all }
        // 窗口暂时不在任何屏幕上时保留上一次的结果。
        if let current = window.screen.flatMap(describe), panel.screen != current { panel.screen = current }
        updateHeader()
    }

    /// 重读顶部的壁纸与各条线路。系统不通知这两项的变化，在窗口重新可见、成为当前窗口或切换桌面时重读。
    private func updateHeader() {
        guard window.isVisible, window.occlusionState.contains(.visible) else { return }
        viewer?.refreshLink()
        wallpaperRead?.cancel()
        wallpaperRead = Task { [weak self] in
            // 合并同一时刻的多次通知。
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            self?.viewer?.requestWallpaper()
            guard let ids = self?.panel.screens.filter({ !$0.builtIn }).map(\.id) else { return }
            let cables = await DisplayCable.current(ids)
            guard !Task.isCancelled else { return }
            if self?.panel.cables != cables { self?.panel.cables = cables }
            let found = await Wallpaper.current(ids)
            guard let self, !Task.isCancelled else { return }
            // 某块屏幕这次没读到时沿用上一次的。
            panel.wallpapers = panel.wallpapers.filter { ids.contains($0.key) }.merging(found) { $1 }
        }
    }

    @objc private func disconnect() { host.disconnect() }
    @objc private func toggleSharing() { setSharing(!host.sharing) }

    private func setSharing(_ enabled: Bool) {
        if !enabled {
            availability.pause()
            host.stop()
            // 还在等待权限时主机没有变化，不会触发刷新。
            refresh()
        }
        else if availability.start(authorized: CGPreflightScreenCaptureAccess()) { host.start() }
        else { screenPermission() }
    }

    private func screenPermission() {
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        if !CGPreflightScreenCaptureAccess() { openSettings("ScreenCapture") }
        checkAuthorization()
    }

    private func inputPermission() {
        if !AXIsProcessTrusted() { openSettings("Accessibility") }
    }

    private func openSettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func revokeAll() {
        let origin = settingsWindow
        Task {
            await confirmation.run(valid: { [unowned self] in (try? host.devices().viewers.isEmpty) == false }, ask: { [unowned self] in
                let alert = NSAlert()
                alert.messageText = String(localized: "Revoke all pairings?")
                alert.informativeText = String(localized: "Sharing will stop. Every device will need a new pairing code.")
                alert.addButton(withTitle: String(localized: "Revoke Access"))
                alert.addButton(withTitle: String(localized: "Cancel"))
                return await confirm(alert, on: origin)
            }, perform: { [unowned self] in
                availability.pause()
                do { try host.revokeAll() } catch { await report(error, on: origin) }
            })
            refresh()
        }
    }

    /// 确认框里显示的名称和最终撤销的设备都取自同一把密钥。等待期间这台设备已被撤销时，确认作废。
    private func revokeDevice(_ key: Data) {
        let origin = settingsWindow
        Task {
            await confirmation.run(valid: { [unowned self] in (try? host.devices().viewers.contains(key)) == true }, ask: { [unowned self] in
                guard let devices = try? host.devices() else { return false }
                let alert = NSAlert()
                alert.messageText = String(localized: "Revoke access for this device?")
                alert.informativeText = (HostPanelModel.devices(devices, current: nil).first { $0.id == key }?.name ?? devices.label(for: key)) + "\n" + String(localized: "This device will disconnect and need a new pairing code.")
                alert.addButton(withTitle: String(localized: "Revoke Access"))
                alert.addButton(withTitle: String(localized: "Cancel"))
                return await confirm(alert, on: origin)
            }, perform: { [unowned self] in
                do { try host.revoke(key) } catch { await report(error, on: origin) }
            })
            refresh()
        }
    }

    /// 保存面板附着在发起导出的窗口上：设置里的按钮留在设置窗口，菜单发起时用当前窗口。
    @objc private func exportDiagnostics() {
        let origin = commandWindow
        Task {
            await confirmation.exclusive { [unowned self] in
                do {
                    try await host.exportDiagnostics(choosing: { [unowned self] in await diagnosticDestination($0, on: origin) }) { url, snapshot in
                        try snapshot.write(to: url, atomically: true, encoding: .utf8)
                    }
                } catch { await report(error, on: origin) }
            }
        }
    }

    private func diagnosticDestination(_ snapshot: String, on window: NSWindow) async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Towa-Mac.txt"
        panel.message = String(localized: "Includes session times and connection stages. Screen contents and typed text are excluded.")
        let preview = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 190))
        preview.borderType = .bezelBorder
        preview.hasVerticalScroller = true
        let text = NSTextView(frame: NSRect(origin: .zero, size: preview.contentSize))
        text.isEditable = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        text.string = snapshot
        preview.documentView = text
        panel.accessoryView = preview
        front(window)
        return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
    }

    private func refresh() {
        viewer?.incoming(host.busy)
        let canCapture = CGPreflightScreenCaptureAccess()
        let canControl = AXIsProcessTrusted()
        shortcut.update(busy: host.busy)

        var title: String
        var detail: [String] = []
        panel.addresses = host.port.map(ConnectionAddresses.current) ?? []
        var pairing: PairingPrompt?
        var link = HostPanelModel.Link.blocked
        var offersAddresses = false
        switch host.state {
        case .stopped:
            title = String(localized: "Sharing is off")
            link = availability.waitingForPermission ? .blocked : .off
            if availability.waitingForPermission { detail.append(String(localized: ControlPermission.setup())) }
        case .starting, .connecting:
            title = String(localized: "Connecting…")
            link = .starting
        case .ready:
            title = String(localized: "Ready to connect")
            link = .discoverable
            if host.advertised {
                detail.append(String(localized: "Open Towa on your other device and select this Mac."))
            } else if panel.addresses.isEmpty {
                link = .blocked
                detail.append(String(localized: "Check this Mac’s network connection and make sure your devices are on the same network."))
            } else {
                offersAddresses = true
                detail.append(String(localized: "If this Mac doesn’t appear in Towa, connect using one of its connection addresses."))
            }
        case .pairing(let prompt):
            title = String(localized: "Pair this device")
            link = .starting
            detail.append(String(localized: "Enter this code on your device within two minutes. Disconnect if you did not request access."))
            pairing = prompt
        case .streaming:
            title = host.secondaryName.map { String(localized: "Sharing \($0)") } ?? String(localized: "Sharing your main display")
            link = .connected
        case .failed(let issue), .waiting(let issue):
            title = host.sharing ? String(localized: "Waiting for network access…") : String(localized: "Could not start sharing")
            switch issue {
            case .credentials:
                detail.append(String(localized: "Towa couldn’t access its pairing information in Keychain. Unlock your Mac and try again."))
            case .localNetwork:
                detail.append(String(localized: "In System Settings, open Privacy & Security, then Local Network and allow Towa."))
            case .network:
                detail.append(String(localized: "Check this Mac’s network connection and make sure your devices are on the same network."))
            }
        }
        // 已连接的设备、控制状态和麦克风在主窗口的设备行里；紧急停止的快捷键写在共享一栏下面。
        panel.viewer = host.currentViewer
        panel.microphone = host.microphoneInUse
        panel.stopHint = !host.busy ? nil
            : shortcut.available ? String(localized: "Press Control–Option–Command–Period to stop sharing.")
            : String(localized: "Stop shortcut unavailable. Use Stop Sharing in the menu bar.")

        panel.name = host.name
        if panel.machine.isEmpty { panel.machine = Self.advertisedModel() }
        panel.link = link
        panel.offersAddresses = offersAddresses
        panel.title = title
        panel.detail = detail
        let newRequest = panel.pairing?.id != pairing?.id
        if newRequest { lastPairingWindow = nil }
        panel.pairing = pairing
        updateBrowsing()
        panel.sharing = host.sharing
        panel.awaitsPermission = availability.waitingForPermission && !host.sharing
        panel.busy = host.busy
        panel.canCapture = canCapture
        panel.needsNetworkPermission = host.state.needsNetworkPermission
        panel.canControl = canControl
        panel.allowsControl = host.allowsControl
        panel.allowsDisplays = host.allowsOtherDisplays
        panel.allowsUsage = host.allowsUsage
        panel.allowsSound = host.allowsSound
        panel.allowsMic = host.allowsMic
        panel.driver = maintenance.inspect()
        panel.changingDriver = changingDriver
        panel.autoShare = availability.automatic && !availability.paused
        panel.resumeAfterSleep = availability.resumeAfterSleep
        do {
            panel.devices = HostPanelModel.devices(try host.devices(), current: host.currentViewer)
            panel.devicesFailed = false
        } catch {
            panel.devices = []
            panel.devicesFailed = true
        }

        let toggleTitle = host.sharing ? String(localized: "Stop Sharing") : String(localized: "Start Sharing")
        for item in [trayToggle, fileToggle] {
            item.title = toggleTitle
            // 停止共享的全局快捷键在菜单里照常标出；开始共享没有快捷键。
            item.keyEquivalent = host.sharing && shortcut.available ? "." : ""
            item.keyEquivalentModifierMask = [.control, .option, .command]
        }
        for item in [trayEnd, fileEnd] { item.isHidden = !host.busy }
        trayStatus.title = panel.connected?.name ?? host.currentViewer ?? title
        // 有设备连着时图标换成实心，不打开菜单也看得出这台 Mac 正被查看。
        // 等待配对时第一项可以点，直接找回显示配对码的窗口。菜单、图标说明和程序坞都不出现码值。
        trayStatus.target = pairing == nil ? nil : self
        trayStatus.action = pairing == nil ? nil : #selector(openWindow)
        let icon = pairing != nil ? "lock.display" : host.busy ? "rectangle.fill.on.rectangle.fill" : host.sharing ? "rectangle.on.rectangle" : "display"
        let description = pairing != nil ? title : host.busy ? String(localized: "Towa, device connected") : "Towa"
        tray.button?.image = NSImage(systemSymbolName: icon, accessibilityDescription: description)

        if newRequest, pairing != nil {
            observePairingWindow()
            if !window.isKeyWindow { openWindow() }
        }
        // 其他应用全屏时上面的前置可能不被系统采纳，配对码也不会盖到别的应用上。尚未认证的设备就能发起请求，
        // 所以只让程序坞图标跳一次，不持续打扰；Towa 已在前台时系统不会跳动。配对结束、取消或过期后取消这次请求。
        attention.update(pairing: pairing?.id, request: { NSApp.requestUserAttention(.informationalRequest) },
                         cancel: { NSApp.cancelUserAttentionRequest($0) })
    }
}

extension HostMaintenance {
    static func local() -> Self {
        let app = Bundle.main.bundleURL
        let source = app.appendingPathComponent("Contents/PlugIns").appendingPathComponent(DriverMaintenance.name)
        let driver = DriverMaintenance(source: source, folder: DriverMaintenance.directory)
        let original = try? app.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let login = LoginItem.mainApp()
        return Self(inspect: {
            DriverState.inspect(present: FileManager.default.fileExists(atPath: driver.destination.path),
                                device: MicrophoneDevice.discover())
        }, change: { action in
            try await Script.run(Script.administrator(driver.command(action) + "\n/usr/bin/killall coreaudiod || true"))
        }, login: login, removal: AppRemoval(login: login, trashCurrentCopy: {
            let fresh = try URL(fileURLWithPath: app.path).resourceValues(forKeys: [.fileResourceIdentifierKey])
            guard let original, original.isEqual(fresh.fileResourceIdentifier), app.pathExtension == "app" else {
                throw CocoaError(.fileWriteUnknown)
            }
            try FileManager.default.trashItem(at: app, resultingItemURL: nil)
        }))
    }
}

extension TowaHost: NSToolbarDelegate {
    private static let settingsItem = NSToolbarItem.Identifier("settings")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, Self.settingsItem] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard identifier == Self.settingsItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = String(localized: "Settings")
        item.toolTip = item.label
        item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: item.label)
        item.isBordered = true
        item.target = self
        item.action = #selector(openSettingsWindow)
        return item
    }
}
