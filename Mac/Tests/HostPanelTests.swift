import AppKit
import Foundation
import Network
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

    // 主窗口只列出仍缺的权限。关闭远程控制后不再催促辅助功能，授权齐全时不占位置。
    @Test func mainWindowListsOnlyTheMissingPermissionsThatMatter() {
        let model = HostPanelModel()
        model.allowsControl = true
        #expect(model.attention == [.screen, .accessibility] && model.control == .unauthorized)
        model.canCapture = true
        #expect(model.attention == [.accessibility])
        model.allowsControl = false
        #expect(model.attention.isEmpty && model.control == .off)
        model.canControl = true
        #expect(model.control == .off)
        model.allowsControl = true
        #expect(model.attention.isEmpty && model.control == .active)
    }

    // 设备连着却只能查看时，辅助功能的补救紧跟设备行，最小窗口也不用滚动；权限分组不再重复这一行。
    @Test func viewOnlySessionOffersAccessibilityBesideTheDevice() {
        let model = HostPanelModel()
        model.canCapture = true
        model.allowsControl = true
        #expect(model.attention == [.accessibility] && !model.repairsControlInSession)
        model.viewer = "iPhone · 0A1B2C3D"
        #expect(model.attention.isEmpty && model.repairsControlInSession)
        model.allowsControl = false
        #expect(model.attention.isEmpty && !model.repairsControlInSession)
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

    // 配对和握手期间断开操作留在配对码旁；设备通过认证后改由设备行提供，状态区只剩停止共享。
    @Test func disconnectStaysBesideTheCodeUntilTheDeviceIsAuthenticated() {
        let model = HostPanelModel()
        #expect(!model.disconnectsInHeader)
        model.busy = true
        model.pairing = PairingPrompt(id: "session", code: "000042")
        #expect(model.disconnectsInHeader)
        model.pairing = nil
        model.viewer = "iPhone · 0A1B2C3D"
        #expect(!model.disconnectsInHeader)
        model.busy = false
        model.viewer = nil
        #expect(!model.disconnectsInHeader)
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
    }
}

extension HostPanelTests {
    // #14 K10 卸载只处理当前副本和登录项，移到废纸篓失败时恢复原登录配置。
    @Test(arguments: [false, true]) func appRemovalRestoresLoginOnlyWhenPreviouslyRegistered(enabled: Bool) {
        var events = [String]()
        let removal = AppRemoval(registered: { enabled }, unregister: { events.append("off") },
                                 register: { events.append("on") }, trashCurrentCopy: {
            events.append("trash")
            throw CocoaError(.fileWriteNoPermission)
        })
        #expect(throws: CocoaError.self) { try removal.perform() }
        #expect(events == (enabled ? ["off", "trash", "on"] : ["trash"]))
    }

    @Test func removalDoesNotTrashAppIfUnregisterFails() {
        var moved = false
        let removal = AppRemoval(registered: { true }, unregister: { throw CocoaError(.fileWriteUnknown) },
                                 register: {}, trashCurrentCopy: { moved = true })
        #expect(throws: CocoaError.self) { try removal.perform() }
        #expect(!moved)
    }

    @Test func appRemovalDisablesLoginAndMovesOnlyOnce() throws {
        var events = [String]()
        let removal = AppRemoval(registered: { true }, unregister: { events.append("off") },
                                 register: { events.append("on") }, trashCurrentCopy: { events.append("trash") })
        try removal.perform()
        #expect(events == ["off", "trash"])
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
