import AppKit
import Foundation
import Network
import ServiceManagement
import Testing

/// 主窗口的状态取舍、设置窗口分页，以及 #15「已配对的设备」的排序与当前连接标记。
@MainActor @Suite struct HostPanelTests {
    // #14 A05。不能用处理器架构或内部标识替代机型，也不能丢失选图所需的尺寸。
    @Test func advertisedMacModel() {
        let book = "MacBook Pro (16-inch, 2021)"
        #expect(HostPublication.model(product: Data((book + "\0").utf8), identifier: "Macmini8,1") == book)
        #expect(HostPublication.model(product: nil, identifier: "MacBookPro16,1") == "MacBook Pro")
        #expect(HostPublication.model(product: Data("arm64".utf8), identifier: "Macmini8,1") == "Mac mini")
        #expect(HostPublication.model(product: Data("Mac14,2".utf8), identifier: "Mac14,2") == "Mac")
        #expect(HostPublication.model(product: nil, identifier: "x86_64") == "Mac")
    }

    // #14 A08 等待恢复、终态失败和钥匙串错误分别处理，只有明确的策略拒绝才引导授权。
    @Test func networkGuidanceFollowsListenerState() {
        typealias State = HostService.State
        let waiting = State.idle(.waiting(.dns(-65570)))
        #expect(waiting == .waiting(.localNetwork) && waiting.needsNetworkPermission)
        let denied = State.idle(.failed(.dns(-65570)))
        #expect(denied == .failed(.localNetwork) && denied.needsNetworkPermission)
        let offline = State.idle(.waiting(.posix(.ENETDOWN)))
        #expect(offline == .waiting(.network) && !offline.needsNetworkPermission)
        #expect(State.idle(.failed(.dns(-65563))) == .failed(.network))
        #expect(!State.failed(.credentials).needsNetworkPermission)
        #expect(State.idle(.ready) == .ready && !State.idle(.ready).needsNetworkPermission)
        #expect(State.idle(nil) == .stopped && State.idle(.cancelled) == .stopped)
    }

    // #14 A08 凭据读取失败时不能启动监听器，也不应要求用户更改网络权限。
    @Test func inaccessibleIdentityStopsBeforeListening() {
        let store = CredentialStore(load: { throw CocoaError(.fileReadNoPermission) }, save: { _ in Issue.record("意外写入凭据") })
        let service = HostService(store: store, activity: HostActivity { Issue.record("未进入桌面时不应申请保活"); return {} }, input: RemoteInput(post: { _ in }, now: { 0 }), name: "test",
                                  now: Date.init, captureAllowed: { true }, trusted: { false }, pin: { "000042" }, device: { nil },
                                  selection: { nil }, focused: { nil }, geometry: { _ in nil },
                                  resources: { ProcessResources(resident: nil, footprint: nil, thermal: .nominal) })
        service.start()
        #expect(service.state == .failed(.credentials))
        #expect(!service.sharing && !service.advertised && service.port == nil)
        #expect(service.diagnostics.contains { $0.contains("startFailed credentials") })
    }

    // #14 C01 同名广播自动改名后，面板使用实际名称，导出的诊断不包含名称。
    @Test func publicationTracksTheNameThePhoneCanDiscover() {
        let start = ContinuousClock.now
        var publication = HostPublication(started: start)
        let name = "Office Mac"
        let first = NWEndpoint.service(name: name, type: "_towa._tcp", domain: "local.", interface: nil)
        let next = NWEndpoint.service(name: "Office Mac (2)", type: "_towa._tcp", domain: "local.", interface: nil)
        let initial = publication.observe(.add(first), requested: name, at: start + .milliseconds(70))
        #expect(initial == "listener registered renamed=false elapsedMs=70")
        let changed = publication.observe(.add(next), requested: name, at: start + .milliseconds(150))
        #expect(changed == "listener registered renamed=true elapsedMs=150")
        let stale = publication.observe(.remove(first), requested: name, at: start + .milliseconds(200))
        #expect(stale == nil && publication.registered == "Office Mac (2)")
        let removed = publication.observe(.remove(next), requested: name, at: start + .milliseconds(300))
        #expect(removed == "listener removed elapsedMs=300" && publication.registered == nil)
    }

    // #14 A12 区分配对控件加载和系统窗口状态，前台窗口也可能仍被遮挡。
    @Test func pairingWindowReportsOnlyObservedState() {
        func snapshot(minimized: Bool = false, visible: Bool = true, space: Bool = true,
                      occluded: Bool = false, key: Bool = true, mounted: Bool = true) -> PairingWindow {
            PairingWindow(minimized: minimized, visible: visible, activeSpace: space,
                          occluded: occluded, key: key, mounted: mounted)
        }
        #expect(snapshot(minimized: true, visible: false).visibility == .minimized)
        #expect(snapshot(visible: false, space: false).visibility == .hidden)
        #expect(snapshot(space: false, occluded: true).visibility == .offSpace)
        #expect(snapshot(occluded: true).visibility == .occluded)
        #expect(snapshot(key: false).visibility == .visible)
        #expect(snapshot(mounted: false).summary == "pairing window=key content=pending")
        #expect(snapshot().summary == "pairing window=key content=mounted")
    }

    // 主窗口只列出仍缺的权限。没有打开共享时不催促，关闭远程控制后不再催促辅助功能，授权齐全时不占位置。
    @Test func mainWindowListsOnlyTheMissingPermissionsThatMatter() {
        let model = HostPanelModel()
        model.allowsControl = true
        #expect(model.attention == nil && model.control == .unauthorized && !model.wantsSharing)
        // 开关停在打开的一侧，先要屏幕录制。
        model.awaitsPermission = true
        #expect(model.attention == .screen && model.wantsSharing)
        model.awaitsPermission = false
        model.sharing = true
        model.canCapture = true
        #expect(model.attention == .accessibility && model.wantsSharing)
        model.allowsControl = false
        #expect(model.attention == nil && model.control == .off)
        model.canControl = true
        #expect(model.control == .off)
        model.allowsControl = true
        #expect(model.attention == nil && model.control == .active)
    }

    // 共享开关下面平时只写状态。受阻时写原因，还没有设备连接过时写怎样连接。
    @Test func sharingExplainsItselfOnlyWhenItHelps() {
        let model = HostPanelModel()
        #expect(!model.explains)
        model.link = .blocked
        #expect(model.explains)
        model.link = .discoverable
        #expect(model.explains)
        model.devices = [.init(id: Data([1]), label: "iPhone", paired: nil, last: nil, current: false)]
        #expect(!model.explains)
        model.offersAddresses = true
        #expect(model.explains)
    }

    // #45。macOS 27 改了这项权限的名称。各处文字须与所在系统的系统设置用同一个名称。
    @Test func controlPermissionUsesTheNameInSystemSettings() {
        for (renamed, name, other) in [(true, "Device Control and Data Access", "Accessibility"),
                                       (false, "Accessibility", "Device Control and Data Access")] {
            #expect(ControlPermission.name(renamed: renamed).key == name)
            let sentences = [ControlPermission.setup(renamed: renamed), ControlPermission.viewOnly(renamed: renamed)].map(\.key)
            #expect(sentences.allSatisfy { $0.contains(name) && !$0.contains(other) })
        }
    }

    // #45。默认名称取自当前系统版本，选反了用户仍会看到对不上的名称。
    @Test func controlPermissionFollowsTheRunningSystem() {
        #expect(ControlPermission.renamed == (ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27))
    }

    // #45。新旧两套说明在每种语言都要有译文，缺一条就会显示英文。
    @Test func controlPermissionIsTranslatedInEveryLanguage() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Sources").standardized
        let keys = [true, false].flatMap { renamed in
            [ControlPermission.name(renamed: renamed), ControlPermission.setup(renamed: renamed),
             ControlPermission.viewOnly(renamed: renamed)].map(\.key)
        }
        for language in ["zh-Hans", "zh-Hant", "ja", "ko", "de", "es", "fr", "pt-BR"] {
            let file = sources.appending(path: "\(language).lproj/Localizable.strings")
            let table = try #require(NSDictionary(contentsOf: file) as? [String: String])
            for key in keys { #expect(table[key].map { !$0.isEmpty && $0 != key } == true, "\(language): \(key)") }
        }
    }

    // 设备连着却只能查看时，辅助功能的补救紧跟设备行，最小窗口也不用滚动；不再重复这一行。
    @Test func viewOnlySessionOffersAccessibilityBesideTheDevice() {
        let model = HostPanelModel()
        model.sharing = true
        model.canCapture = true
        model.allowsControl = true
        #expect(model.attention == .accessibility && !model.repairsControlInSession)
        model.viewer = "iPhone · 0A1B2C3D"
        #expect(model.attention == nil && model.repairsControlInSession)
        model.allowsControl = false
        #expect(model.attention == nil && !model.repairsControlInSession)
        model.allowsControl = true
        model.canControl = true
        #expect(!model.repairsControlInSession)
    }

    // 确认框附着在窗口上后不再阻塞：等待期间再次点击不会叠加第二个确认，也不会执行。
    @Test func aPendingConfirmationRejectsReentry() async {
        let gate = Confirmation()
        var performed = [String]()
        let (answers, answer) = AsyncStream.makeStream(of: Bool.self)
        let first = Task { @MainActor in
            await gate.run(valid: { true }, ask: {
                for await value in answers { return value }
                return false
            }, perform: { performed.append("first") })
        }
        while !gate.pending { await Task.yield() }
        let second = await gate.run(valid: { true }, ask: { true }, perform: { performed.append("second") })
        #expect(!second && performed.isEmpty)
        answer.yield(true)
        #expect(await first.value && performed == ["first"] && !gate.pending)
        #expect(await gate.run(valid: { true }, ask: { true }, perform: { performed.append("third") }))
    }

    // 等待确认期间设备已被撤销或主机已有连接时，用户点确认也不执行；取消同样不执行。
    @Test func aConfirmationIsVoidOnceItsConditionNoLongerHolds() async {
        let gate = Confirmation()
        var paired: Set<Data> = [Data([1]), Data([2])]
        var revoked = [Data]()
        func revoke(_ key: Data, removedWhileWaiting: Bool, answer: Bool) async -> Bool {
            await gate.run(valid: { paired.contains(key) }, ask: {
                if removedWhileWaiting { paired.remove(key) }
                return answer
            }, perform: { revoked.append(key) })
        }
        #expect(!(await revoke(Data([1]), removedWhileWaiting: true, answer: true)))
        #expect(!(await revoke(Data([1]), removedWhileWaiting: false, answer: true)))
        #expect(!(await revoke(Data([2]), removedWhileWaiting: false, answer: false)))
        #expect(revoked.isEmpty)
        #expect(await revoke(Data([2]), removedWhileWaiting: false, answer: true))
        #expect(revoked == [Data([2])])
    }

    // 设置窗口各分页高度不同，重开后回到上次的左上角；没有记录或记录已在屏幕外时居中。
    @Test func settingsWindowReturnsToItsLastTopLeftCorner() throws {
        let suite = "HostPanelTests.settingsPosition"
        let preferences = try #require(UserDefaults(suiteName: suite))
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let position = SettingsPosition(preferences: preferences)
        let screen = try #require(NSScreen.main).visibleFrame
        let corner = NSPoint(x: screen.minX + 80, y: screen.maxY - 60)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 250), styleMask: [.titled, .closable],
                              backing: .buffered, defer: true)
        window.setFrameTopLeftPoint(corner)
        position.save(window)
        let reopened = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 480), styleMask: [.titled, .closable],
                                backing: .buffered, defer: true)
        position.restore(reopened)
        #expect(reopened.frame.minX == corner.x && reopened.frame.maxY == corner.y)
        preferences.set(NSStringFromPoint(NSPoint(x: -90_000, y: -90_000)), forKey: "settingsTopLeft")
        position.restore(reopened)
        #expect(screen.intersects(reopened.frame))
    }

    // 配对和握手期间始终可以断开；设备通过认证后改由设备行提供。
    @Test func disconnectIsOfferedBeforeTheDeviceIsAuthenticated() {
        let model = HostPanelModel()
        #expect(!model.disconnectsBeforeSession)
        model.busy = true
        model.pairing = PairingPrompt(id: "session", code: "000042")
        #expect(model.disconnectsBeforeSession)
        model.pairing = nil
        model.viewer = "iPhone · 0A1B2C3D"
        #expect(!model.disconnectsBeforeSession)
        model.busy = false
        model.viewer = nil
        #expect(!model.disconnectsBeforeSession)
    }

    // 设置窗口的分页下标与工具栏顺序一致，主窗口按分页直达连接地址。
    @Test func settingsPanesFollowToolbarOrder() {
        let tabs = SettingsTabs(model: HostPanelModel(), actions: HostPanelActions())
        #expect(tabs.tabViewItems.map(\.label) == SettingsPane.allCases.map(\.title))
        tabs.show(.devices)
        #expect(tabs.selectedTabViewItemIndex == SettingsPane.devices.rawValue)
    }

    // 6c68521 实测：点工具栏切到其他分页后标题变成 Untitled。这里走工具栏项自己的 target 和 action，不调用 show。
    @Test func clickingAToolbarTabTitlesTheSettingsWindow() throws {
        let tabs = SettingsTabs(model: HostPanelModel(), actions: HostPanelActions())
        let window = NSWindow(contentViewController: tabs)
        window.layoutIfNeeded()
        #expect(window.title == SettingsPane.general.title)
        let toolbar = try #require(window.toolbar)
        for pane in [SettingsPane.access, .devices, .general] {
            let item = try #require(toolbar.items.first { $0.label == pane.title })
            let action = try #require(item.action)
            #expect(NSApplication.shared.sendAction(action, to: item.target, from: item))
            #expect(tabs.selectedTabViewItemIndex == pane.rawValue)
            #expect(window.title == pane.title)
        }
    }

    // #14 A12 其他应用全屏时用程序坞跳动提醒新配对。每个请求只提醒一次，反复刷新不重复，结束或换新请求时取消上一次。
    @Test func pairingAttentionIsRequestedOncePerRequestAndCancelledWhenItEnds() {
        var attention = PairingAttention()
        var next = 0
        var events = [String]()
        func update(_ id: String?) {
            attention.update(pairing: id, request: { next += 1; events.append("request \(next)"); return next },
                             cancel: { events.append("cancel \($0)") })
        }
        update(nil)
        #expect(events.isEmpty && !attention.active)
        update("first")
        update("first")
        #expect(events == ["request 1"] && attention.active)
        update("second")
        #expect(events == ["request 1", "cancel 1", "request 2"])
        update(nil)
        update(nil)
        #expect(events == ["request 1", "cancel 1", "request 2", "cancel 2"] && !attention.active)
    }

    @Test func recentlyConnectedDevicesComeFirstAndTheConnectedOneIsMarked() {
        let old = Data([1]), recent = Data([2]), never = Data([3])
        var credentials = HostCredentials(secret: Data(repeating: 7, count: 32))
        credentials.viewers = [old, recent, never]
        credentials.details = [
            old: .init(model: "iPad", pairedAt: Date(timeIntervalSince1970: 10), lastSeen: Date(timeIntervalSince1970: 100)),
            recent: .init(model: "iPhone", pairedAt: Date(timeIntervalSince1970: 20), lastSeen: Date(timeIntervalSince1970: 200)),
        ]
        let devices = HostPanelModel.devices(credentials, current: credentials.label(for: old))
        #expect(devices.map(\.id) == [recent, old, never])
        #expect(devices.map(\.current) == [false, true, false])
        #expect(devices[0].paired == Date(timeIntervalSince1970: 20))
        #expect(devices[2].last == nil)
        #expect(devices.map(\.kind) == ["iPhone", "iPad", nil])
    }

    // 知道机型时显示产品名，同名的设备加编号区分，没有机型的旧记录仍显示类型。
    @Test func devicesAreNamedByProductAndNumberedOnlyWhenAmbiguous() throws {
        let max = Data([1]), air = Data([2]), twin = Data([3]), old = Data([4]), unknown = Data([5])
        var credentials = HostCredentials(secret: Data(repeating: 7, count: 32))
        credentials.viewers = [max, air, twin, old, unknown]
        for (key, identifier) in [(max, "iPhone18,2"), (air, "iPhone18,4"), (twin, "iPhone18,4"), (old, nil), (unknown, "iPhone99,9")] as [(Data, String?)] {
            try credentials.connected(key, model: key == old ? "iPad" : "iPhone", identifier: identifier, at: .distantPast)
        }
        let saved = try JSONDecoder().decode(HostCredentials.self, from: JSONEncoder().encode(credentials))
        let known = ["iPhone18,2": "iPhone 17 Pro Max", "iPhone18,4": "iPhone Air"]
        let names = Dictionary(uniqueKeysWithValues: HostPanelModel.devices(saved, current: nil, product: { known[$0] }).map { ($0.id, $0.name) })
        #expect(names[max] == "iPhone 17 Pro Max")
        #expect(names[air] == "iPhone Air · " + ViewerIdentifier.shortID(publicKey: air))
        #expect(names[twin] == "iPhone Air · " + ViewerIdentifier.shortID(publicKey: twin))
        #expect(names[old] == "iPad" && names[unknown] == "iPhone")
        // 改用旧版连接时不带机型，已知的机型保留。
        try credentials.connected(max, model: "iPhone", at: .now)
        #expect(credentials.details?[max]?.identifier == "iPhone18,2")
    }

    // 机型代号由对方设备提供，格式不符的不保存。
    @Test func onlyWellFormedModelCodesAreKept() {
        for value in ["iPhone18,2", "iPad8,1", "Mac16,10", "MacBookPro18,1", "iMac21,1"] { #expect(DeviceModel.valid(value) == value) }
        for value in [nil, "", "arm64", "iPhone", "iPhone18,2\n", "Watch7,1", "iPhone" + String(repeating: "1", count: 40) + ",1"] {
            #expect(DeviceModel.valid(value) == nil)
        }
    }

    // 列表在连接期间保留全部 Mac，每台只显示自己的状态。
    @Test func theListKeepsEveryMacWithItsOwnState() {
        func mac(_ name: String) -> MacDestination { MacDestination(name: name, type: "_towa._tcp", domain: "local.", interface: nil, fiveK: false) }
        let model = MacViewerModel()
        model.items = [mac("Air"), mac("Mini"), mac("Studio")]
        #expect(model.macs.map(\.name) == ["Air", "Mini", "Studio"])
        #expect(model.macs.allSatisfy { model.phase(of: $0) == .browsing })

        model.active = mac("Mini")
        model.wired = true
        for phase in [MacViewerModel.Phase.connecting, .watching, .reconnecting] {
            model.phase = phase
            #expect(model.macs.map { model.phase(of: $0) } == [.browsing, phase, .browsing])
        }
        #expect(model.macs.map { model.wired($0) } == [false, true, false])

        // 其他 Mac 停止共享后从列表消失，正在使用的那台即使不再广播也保留在原来的位置。
        model.items = [mac("Air"), mac("Studio")]
        #expect(model.macs.map(\.name) == ["Air", "Mini", "Studio"])
        model.items = []
        #expect(model.macs.map(\.name) == ["Mini"])
    }

    // 壁纸只取铺满该屏幕的系统壁纸层，不取其他窗口或别的屏幕。
    @Test func wallpaperComesFromTheLayerCoveringThatScreen() {
        let main = CGRect(x: 0, y: 0, width: 2560, height: 1440), side = CGRect(x: 2560, y: 0, width: 1920, height: 1080)
        let layers = [
            Wallpaper.Layer(owner: "com.example.app", title: "Wallpaper", frame: main),
            Wallpaper.Layer(owner: "com.apple.WindowManager", title: "Wallpaper", frame: main),
            Wallpaper.Layer(owner: "com.apple.WindowManager", title: "Other", frame: side),
            Wallpaper.Layer(owner: "com.apple.wallpaper.agent", title: "Any", frame: main),
        ]
        #expect(Wallpaper.index(in: layers, covering: main) == 3)
        #expect(Wallpaper.index(in: Array(layers.dropLast()), covering: main) == 1)
        #expect(Wallpaper.index(in: layers, covering: side) == nil)
    }

    // 发给另一台 Mac 的壁纸保持比例，收到后不超过缩略图尺寸。
    @Test func wallpaperTravelsAsASmallPicture() throws {
        let context = try #require(CGContext(data: nil, width: 2560, height: 1440, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = try #require(context.makeImage().flatMap(Wallpaper.encode))
        let picture = try #require(Wallpaper.decode(data))
        #expect(picture.width == 640 && picture.height == 360)
        #expect(Wallpaper.decode(Data([1, 2, 3])) == nil)
    }

    // 壁纸画在图中屏幕的位置。区域曾因整数相除变成零，壁纸读到了却看不见。
    @Test func wallpaperFillsTheGlassOfTheArtwork() {
        for name in ["Studio Display", "Pro Display XDR"] {
            let glass = HostPanelModel.Screen(id: 1, name: name, builtIn: false).glass
            #expect(glass.width > 0.9 && glass.height > 0.7 && glass.minX > 0 && glass.minY > 0)
            #expect(glass.maxX < 1 && glass.maxY < 0.85)
        }
    }

    // 线路与协商速率取自接口清单。雷雳网桥自身没有速率，取已连接的端口。
    @Test func linkReportsTheInterfaceInUse() {
        let inventory = """
        bridge0: flags=8863<UP> mtu 1500 index 15
        \tmember: en1 flags=3<LEARNING,DISCOVER>
        \tmember: en2 flags=3<LEARNING,DISCOVER>
        \tstatus: active
        en1: flags=8963<UP> mtu 1500 index 10
        \tstatus: inactive
        \ttype: IP over Thunderbolt
        en2: flags=8963<UP> mtu 1500 index 11
        \tstatus: active
        \ttype: IP over Thunderbolt
        \tlink rate: 80.00 Gbps
        en0: flags=8863<UP> mtu 1500 index 14
        \tstatus: active
        \ttype: Wi-Fi
        \tuplink rate: 162.40 Mbps [eff] / 239.04 Mbps
        \tdownlink rate: 162.40 Mbps [eff] / 239.04 Mbps [max]
        en14: flags=8863<UP> mtu 1500 index 8
        \tstatus: active
        \ttype: USB Ethernet
        \tlink rate: 2.50 Gbps
        en9: flags=8863<UP> mtu 1500 index 9
        \tstatus: active
        """
        let english = Locale(identifier: "en_US")
        #expect(DesktopLink.parse(inventory, interface: "bridge0") == DesktopLink(kind: .thunderbolt, megabits: 80_000))
        #expect(DesktopLink.parse(inventory, interface: "en0") == DesktopLink(kind: .wifi, megabits: 239.04))
        #expect(DesktopLink.parse(inventory, interface: "en14") == DesktopLink(kind: .ethernet, megabits: 2500))
        #expect(DesktopLink.parse(inventory, interface: "en9") == DesktopLink(kind: .other))
        #expect(DesktopLink.parse(inventory, interface: "en7") == nil)
        #expect(DesktopLink(kind: .thunderbolt, megabits: 80_000).speed(locale: english) == "80 Gb/s")
        #expect(DesktopLink(kind: .ethernet, megabits: 2500).speed(locale: english) == "2.5 Gb/s")
        #expect(DesktopLink(kind: .wifi, megabits: 239.04).speed(locale: english) == "239 Mb/s")
        #expect(DesktopLink(kind: .other).speed(locale: english) == nil)
    }

    // 外接显示器按名称选图。
    @Test func currentScreenPicksItsArtwork() {
        #expect(HostPanelModel.Screen(id: 1, name: "Studio Display", builtIn: false).artwork == "studio-display")
        #expect(HostPanelModel.Screen(id: 1, name: "Pro Display XDR", builtIn: false).artwork == "pro-display-xdr")
        #expect(HostPanelModel.Screen(id: 1, name: "DELL U2723QE", builtIn: false).artwork == "studio-display")
    }

    // 顶部画出接在这台 Mac 上的显示器。内建屏幕属于这台 Mac 自己，开合盖子都不另画一块。
    @Test func headerShowsTheDisplaysWiredToThisMac() {
        let builtIn = HostPanelModel.Screen(id: 1, name: "Built-in Retina Display", builtIn: true)
        let studio = HostPanelModel.Screen(id: 2, name: "Studio Display", builtIn: false)
        let twin = HostPanelModel.Screen(id: 3, name: "Studio Display", builtIn: false)
        let model = HostPanelModel()
        model.screens = [studio]
        model.screen = studio
        #expect(model.displays == [studio] && model.destination == "Studio Display")
        model.screens = [builtIn, studio]
        #expect(model.displays == [studio] && model.destination == "Studio Display")
        model.screen = builtIn
        #expect(model.destination == nil)
        // 两块同名的显示器点名也分不清是哪一块。
        model.screens = [studio, twin]
        model.screen = twin
        #expect(model.displays.count == 2 && model.destination == nil)
        model.screens = [builtIn]
        #expect(model.displays.isEmpty)
    }

    // 主窗口列出连接过的设备。正在连接的那台在共享一栏，不重复出现。
    @Test func mainWindowListsTheOtherDevices() {
        let model = HostPanelModel()
        let phone = HostPanelModel.Device(id: Data([1]), label: "iPhone", paired: nil, last: nil, current: false)
        let pad = HostPanelModel.Device(id: Data([2]), label: "iPad", paired: nil, last: nil, current: true)
        model.devices = [phone, pad]
        #expect(model.others == [phone] && model.connected == pad)
    }
}

extension HostPanelTests {
    // #14 K10 卸载只处理当前副本和登录项，移到废纸篓失败时恢复原登录配置。
    @Test(arguments: [SMAppService.Status.notRegistered, .enabled, .requiresApproval])
    func appRemovalRestoresLoginOnlyWhenPreviouslyRegistered(status: SMAppService.Status) async {
        let events = LoginEvents()
        let removal = AppRemoval(login: events.login(status), trashCurrentCopy: {
            events.add("trash")
            throw CocoaError(.fileWriteNoPermission)
        })
        await #expect(throws: CocoaError.self) { try await removal.perform() }
        #expect(events.all == (status == .notRegistered ? ["trash"] : ["off", "trash", "on"]))
    }

    @Test func removalDoesNotTrashAppIfUnregisterFails() async {
        var moved = false
        let login = LoginItem(status: { .enabled }, register: {}, unregister: { throw CocoaError(.fileWriteUnknown) })
        let removal = AppRemoval(login: login, trashCurrentCopy: { moved = true })
        await #expect(throws: CocoaError.self) { try await removal.perform() }
        #expect(!moved)
    }

    @Test func appRemovalDisablesLoginAndMovesOnlyOnce() async throws {
        let events = LoginEvents()
        try await AppRemoval(login: events.login(.enabled), trashCurrentCopy: { events.add("trash") }).perform()
        #expect(events.all == ["off", "trash"])
    }

    @Test func driverManagementSeparatesDiskStateFromAudioConsumers() {
        let absent = DriverState.inspect(present: false, device: nil)
        #expect(absent.allows(.install, connected: false))
        #expect(!absent.allows(.install, connected: true) && !absent.allows(.remove, connected: false))
        let pending = DriverState.inspect(present: true, device: nil)
        #expect(pending.needsRestart && pending.action == .remove)
        var current: UInt32? = 1
        var clients: UInt64 = 0
        let device = MicrophoneDevice(id: 8, stats: { .init(clients: clients, written: 0, delivered: 0) },
                                      write: { _ in false }, current: { current }, select: { _ in false })
        let stale = DriverState.inspect(present: false, device: device)
        #expect(stale.needsRestart && stale.action == nil)
        let idle = DriverState.inspect(present: true, device: device)
        #expect(idle.allows(.remove, connected: false) && !idle.allows(.remove, connected: true))
        current = 8
        #expect(!DriverState.inspect(present: true, device: device).allows(.remove, connected: false))
        current = nil
        #expect(DriverState.inspect(present: true, device: device).inUse)
        current = 1
        clients = 1
        #expect(DriverState.inspect(present: true, device: device).inUse)
    }
}
