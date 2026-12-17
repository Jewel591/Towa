import AppKit
import SwiftUI

/// 设置窗口的分页。顺序即工具栏顺序，原始值是分页下标。
enum SettingsPane: Int, CaseIterable {
    case general, access, devices

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .access: String(localized: "Access")
        case .devices: String(localized: "Devices")
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .access: "hand.raised"
        case .devices: "macbook.and.iphone"
        }
    }

    fileprivate var height: CGFloat {
        switch self {
        case .general: 250
        case .access: 590
        case .devices: 480
        }
    }
}

/// 设置窗口的内容：系统设置样式的工具栏分页，窗口标题跟随当前分页。两个窗口读同一个模型，状态自然同步。
@MainActor final class SettingsTabs: NSTabViewController {
    init(model: HostPanelModel, actions: HostPanelActions) {
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        for pane in SettingsPane.allCases {
            let page = NSHostingController(rootView: HostSettings(pane: pane, model: model, actions: actions))
            page.sizingOptions = [.preferredContentSize]
            // 工具栏分页在每次切换后用所选分页控制器的标题给窗口命名，缺了它窗口会显示 Untitled。
            page.title = pane.title
            let item = NSTabViewItem(viewController: page)
            item.label = pane.title
            item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: nil)
            addTabViewItem(item)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ pane: SettingsPane) { selectedTabViewItemIndex = pane.rawValue }
}

/// 设置窗口各分页高度不同，记住的是左上角。保存的位置已不在任何屏幕上时回到屏幕中央。
@MainActor struct SettingsPosition {
    let preferences: UserDefaults

    func save(_ window: NSWindow) {
        preferences.set(NSStringFromPoint(NSPoint(x: window.frame.minX, y: window.frame.maxY)), forKey: "settingsTopLeft")
    }

    func restore(_ window: NSWindow) {
        guard let saved = preferences.string(forKey: "settingsTopLeft") else { return window.center() }
        window.setFrameTopLeftPoint(NSPointFromString(saved))
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) { window.center() }
    }
}

struct HostSettings: View {
    let pane: SettingsPane
    let model: HostPanelModel
    let actions: HostPanelActions

    var body: some View {
        Form {
            switch pane {
            case .general: GeneralSettings(model: model, actions: actions)
            case .access: AccessSettings(model: model, actions: actions)
            case .devices: DeviceSettings(model: model, actions: actions)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: pane.height)
    }
}

/// 一项系统权限：已允许时只显示状态，未允许时给出直达系统设置的按钮。主窗口和设置窗口共用。
struct PermissionRow: View {
    let permission: HostPanelModel.Permission
    let model: HostPanelModel
    let actions: HostPanelActions
    /// 主窗口首次启动时两项权限都缺，状态区的说明已写明两项各自的用途。此时每行只留名称和按钮，
    /// 最小窗口不滚动就能看全两个按钮（#14）。用途仍在朗读内容和悬停提示里。
    let compact: Bool

    init(_ permission: HostPanelModel.Permission, model: HostPanelModel, actions: HostPanelActions, compact: Bool = false) {
        self.permission = permission
        self.model = model
        self.actions = actions
        self.compact = compact
    }

    var body: some View {
        let screen = permission == .screen
        let allowed = screen ? model.canCapture : model.canControl
        let name: LocalizedStringKey = screen ? "Screen Recording" : "Accessibility"
        let note: LocalizedStringKey = screen ? "Required to share this Mac’s display." : "Required to control this Mac from your device."
        let row = Group {
            if compact {
                // 名称和按钮排得下就同一行，排不下时按钮换到名称下方靠右，与分组表单的换行方式一致。
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        Text(name)
                        Spacer(minLength: 0)
                        state(allowed, screen: screen)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(name)
                        state(allowed, screen: screen)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            } else {
                LabeledContent {
                    state(allowed, screen: screen)
                } label: {
                    Text(name)
                    Text(note)
                }
            }
        }
        // 分组表单默认只朗读说明和状态，漏掉权限名称（#14 B10）。整行合为一个节点并写明朗读内容，
        // 未允许时仍由系统按钮承担打开系统设置的操作。
        .accessibilityElement(children: .combine)
        .accessibilityLabel { _ in
            Text(name)
            if allowed { Text("Allowed") }
            Text(note)
            if !allowed { Text("Open System Settings…") }
        }
        // 悬停提示加在合并后的整行上。加在合并之前会分别落到名称和按钮上，合并时用途被读成两遍。
        if compact { row.help(Text(note)) } else { row }
    }

    @ViewBuilder private func state(_ allowed: Bool, screen: Bool) -> some View {
        if allowed {
            Label("Allowed", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } else {
            Button("Open System Settings…", action: screen ? actions.screenPermission : actions.inputPermission)
        }
    }
}

private struct GeneralSettings: View {
    let model: HostPanelModel
    let actions: HostPanelActions

    var body: some View {
        Section {
            Toggle("Open at Login", isOn: Binding(get: { model.login }, set: actions.setLogin))
            Toggle("Start Sharing When Towa Opens", isOn: Binding(get: { model.autoShare }, set: actions.setAutoShare))
            Toggle("Resume Sharing After Sleep", isOn: Binding(get: { model.resumeAfterSleep }, set: actions.setResume))
        }
        Section {
            LabeledContent {
                Button("Export Diagnostics…", action: actions.export)
            } label: {
                Text("Diagnostics")
                Text("Includes session times and connection stages. Screen contents and typed text are excluded.")
            }
        }
    }
}

private struct AccessSettings: View {
    let model: HostPanelModel
    let actions: HostPanelActions

    var body: some View {
        Section("Permissions") {
            PermissionRow(.screen, model: model, actions: actions)
            PermissionRow(.accessibility, model: model, actions: actions)
        }
        Section {
            option("Allow Remote Control", note: "Connected devices can use the pointer and keyboard.",
                   isOn: model.allowsControl, set: actions.setControl)
            option("Show Codex Usage", note: "While connected, use the signed Codex client to check usage with OpenAI and share it with the controlling device.",
                   isOn: model.allowsUsage, set: actions.setUsage)
            option("Allow Other Displays", note: "Connected devices can switch to displays other than the main display.",
                   isOn: model.allowsDisplays, set: actions.setDisplays)
            option("Allow System Audio Sharing", note: "Connected devices can play this Mac’s sound.",
                   isOn: model.allowsSound, set: actions.setSound)
            if model.driver.loaded && model.driver.present && !model.changingDriver {
                option("Allow Phone Microphone as Default Input", note: "A connected device’s microphone becomes this Mac’s audio input.",
                       isOn: model.allowsMic, set: actions.setMic)
            }
            LabeledContent {
                if model.changingDriver {
                    ProgressView().controlSize(.small)
                } else if let action = model.driver.action {
                    Button(action == .install ? "Install…" : "Remove…") { actions.changeDriver(action) }
                        .disabled(!model.driver.allows(action, connected: model.busy))
                }
            } label: {
                Text("Phone Microphone")
                if model.changingDriver {
                    Text("Updating audio devices…")
                } else if model.driver.needsRestart {
                    Text("Restart Your Mac to Finish")
                } else if model.busy {
                    Text("Disconnect devices before managing Towa.")
                } else if model.driver.inUse {
                    Text("Select another input and close apps using Towa Community Microphone.")
                } else if !model.driver.present {
                    Text("Install the Towa Community Microphone audio driver to use a device’s microphone on this Mac.")
                }
            }
        } footer: {
            Text("Other displays, system audio, and the phone microphone turn off each time Towa quits.")
        }
    }

    private func option(_ title: LocalizedStringKey, note: LocalizedStringKey, isOn: Bool,
                        set: @escaping @MainActor @Sendable (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: set)) {
            Text(title)
            Text(note)
        }
    }
}

private struct DeviceSettings: View {
    let model: HostPanelModel
    let actions: HostPanelActions
    @State private var copied: String?

    var body: some View {
        Section {
            if model.devicesFailed {
                Text("Couldn’t Load Paired Devices").foregroundStyle(.secondary)
            } else if model.devices.isEmpty {
                Text("No Paired Devices").foregroundStyle(.secondary)
            }
            ForEach(model.devices) { device in
                LabeledContent {
                    Button("Revoke Access…") { actions.revoke(device.id) }
                } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: device.label)
                        if device.current {
                            Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(.tint)
                                .accessibilityLabel("Connected")
                        }
                    }
                    stamp(device)
                }
                // 分组表单默认只朗读日期和撤销按钮，分不清撤销的是哪台设备（#14 B09）。整行合为一个节点并
                // 写明朗读内容，按下仍由系统按钮进入这台设备的确认流程。
                .accessibilityElement(children: .combine)
                .accessibilityLabel { _ in
                    Text(verbatim: device.label)
                    if device.current { Text("Connected") }
                    stamp(device)
                    Text("Revoke Access…")
                }
            }
        } header: {
            Text("Paired Devices")
        } footer: {
            if !model.devices.isEmpty {
                HStack {
                    Spacer()
                    Button("Revoke All Pairings…", role: .destructive, action: actions.revokeAll)
                        .buttonStyle(.link)
                }
            }
        }
        Section {
            if model.addresses.isEmpty {
                Text("No Connection Address Available").foregroundStyle(.secondary)
            }
            ForEach(model.addresses, id: \.label) { address in
                LabeledContent {
                    Button {
                        actions.copy(address.label)
                        copied = address.label
                    } label: {
                        Label(copied == address.label ? "Copied" : "Copy",
                              systemImage: copied == address.label ? "checkmark" : "doc.on.doc")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help("Copy")
                } label: {
                    Text(verbatim: address.label).monospaced().textSelection(.enabled)
                    if address.tailscale {
                        Text(verbatim: "Tailscale")
                    }
                }
            }
        } header: {
            Text("Connection Addresses")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("If this Mac doesn’t appear in Towa on your device, choose Connect by Address there and enter one of these.")
                if model.addresses.contains(where: \.tailscale) {
                    Text("Tailscale addresses also work away from home while Tailscale is on for both devices.")
                } else {
                    Text("To connect away from home, join this Mac and your device to the same private network, such as Tailscale.")
                }
            }
        }
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = nil
        }
    }

    @ViewBuilder private func stamp(_ device: HostPanelModel.Device) -> some View {
        if let last = device.last {
            Text("Last connected \(last, format: .dateTime.year().month().day().hour().minute())")
        } else if let paired = device.paired {
            Text("Paired \(paired, format: .dateTime.year().month().day())")
        }
    }
}
