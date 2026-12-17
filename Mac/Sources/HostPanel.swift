import SwiftUI

struct PairingPrompt: Equatable, Identifiable {
    let id: String
    let code: String
}

/// 主窗口展示的全部状态。由 App 代理在每次主机状态变化时整体刷新，窗口只读取，不自己查询系统。
@MainActor @Observable final class HostPanelModel {
    struct Device: Identifiable, Equatable {
        let id: Data
        let label: String
        let paired: Date?
        let last: Date?
        let current: Bool
    }

    /// 状态图形只有这几种：未共享、受阻、准备中、可被发现、已有设备连接。
    enum Link { case off, blocked, starting, discoverable, connected }
    enum Control { case active, off, unauthorized }
    enum Permission { case screen, accessibility }

    var name = ""
    var link = Link.off
    var title = ""
    var detail: [String] = []
    var viewer: String?
    var microphone = false
    var stopHint: String?
    var offersAddresses = false
    var pairing: PairingPrompt?
    var sharing = false
    var busy = false
    var canCapture = false
    var needsNetworkPermission = false
    var canControl = false
    var allowsControl = false
    var allowsDisplays = false
    var allowsUsage = false
    var allowsSound = false
    var allowsMic = false
    var driver = DriverState(present: false, loaded: false, inUse: false)
    var changingDriver = false
    var login = false
    var autoShare = false
    var resumeAfterSleep = false
    var devices: [Device] = []
    var devicesFailed = false
    var addresses: [ConnectionAddresses.Entry] = []

    /// 主窗口只列出仍缺的权限。关闭远程控制后不再催促辅助功能，全部权限状态在设置窗口查看。
    /// 有设备连着却只能查看时，辅助功能的补救紧跟在设备行下面，不在这里重复。
    var attention: [Permission] {
        var missing: [Permission] = []
        if !canCapture { missing.append(.screen) }
        if control == .unauthorized && !repairsControlInSession { missing.append(.accessibility) }
        return missing
    }

    var repairsControlInSession: Bool { viewer != nil && control == .unauthorized }

    var control: Control { !allowsControl ? .off : canControl ? .active : .unauthorized }

    /// 设备通过认证前没有设备行，断开操作留在状态区，配对码旁始终可以取消。
    var disconnectsInHeader: Bool { busy && viewer == nil }

    /// 最近连接过的排前面；没有连接时间的按密钥字节序排在后面，顺序稳定。
    static func devices(_ credentials: HostCredentials, current: String?) -> [Device] {
        credentials.viewers.sorted {
            let a = credentials.details?[$0]?.lastSeen ?? .distantPast
            let b = credentials.details?[$1]?.lastSeen ?? .distantPast
            return a == b ? $0.lexicographicallyPrecedes($1) : a > b
        }.map { key in
            let label = credentials.label(for: key)
            return Device(id: key, label: label, paired: credentials.details?[key]?.pairedAt,
                          last: credentials.details?[key]?.lastSeen, current: current == label)
        }
    }
}

/// 窗口里的操作全部交回 App 代理执行：权限、登录项、钥匙串和驱动安装都不在视图里做。
@MainActor struct HostPanelActions {
    var pairingMounted: (String) -> Void = { _ in }
    var showSettings: (SettingsPane?) -> Void = { _ in }
    var toggleSharing: () -> Void = {}
    var disconnect: () -> Void = {}
    var screenPermission: () -> Void = {}
    var networkPermission: () -> Void = {}
    var inputPermission: () -> Void = {}
    var setControl: @MainActor @Sendable (Bool) -> Void = { _ in }
    var setDisplays: @MainActor @Sendable (Bool) -> Void = { _ in }
    var setUsage: @MainActor @Sendable (Bool) -> Void = { _ in }
    var setSound: @MainActor @Sendable (Bool) -> Void = { _ in }
    var setMic: @MainActor @Sendable (Bool) -> Void = { _ in }
    var changeDriver: (DriverState.Action) -> Void = { _ in }
    var setLogin: @MainActor @Sendable (Bool) -> Void = { _ in }
    var setAutoShare: @MainActor @Sendable (Bool) -> Void = { _ in }
    var setResume: @MainActor @Sendable (Bool) -> Void = { _ in }
    var revoke: (Data) -> Void = { _ in }
    var revokeAll: () -> Void = {}
    var copy: (String) -> Void = { _ in }
    var export: () -> Void = {}
}

/// 主窗口只回答两件事：这台 Mac 现在处于什么状态，下一步做什么。状态、配对码和主要操作固定在上方不随内容滚动，
/// 下方只在需要时出现待补的权限和已连接的设备。其余设置在独立的设置窗口。
struct HostPanel: View {
    let model: HostPanelModel
    let actions: HostPanelActions

    var body: some View {
        let attention = model.attention
        let rows = !attention.isEmpty || model.viewer != nil
        VStack(spacing: 0) {
            HostStatus(model: model, actions: actions)
                .padding(.horizontal, 28)
                .padding(.top, rows ? 16 : 0)
                .padding(.bottom, rows ? 4 : 0)
                .frame(maxWidth: .infinity, maxHeight: rows ? nil : .infinity)
            if rows {
                Form {
                    if let viewer = model.viewer { session(viewer) }
                    if !attention.isEmpty {
                        Section("Permissions") {
                            // 两项都缺只出现在尚未共享时，状态区此时写明了两项的用途，行内不再重复。
                            ForEach(attention, id: \.self) {
                                PermissionRow($0, model: model, actions: actions, compact: attention.count > 1)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
            }
            Divider()
            HStack(spacing: 12) {
                if let hint = model.stopHint {
                    Label { Text(verbatim: hint) } icon: { Image(systemName: "keyboard") }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button("Settings…") { actions.showSettings(nil) }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 420, minHeight: 460)
    }

    @ViewBuilder private var sessionState: some View {
        switch model.control {
        case .active: Text("Remote control is active.")
        case .off: Text("View only. Turn on Allow Remote Control to control this Mac.")
        case .unauthorized: Text("View only. Allow Accessibility for remote control.")
        }
        if model.microphone { Text("Phone microphone connected") }
    }

    private func session(_ viewer: String) -> some View {
        Section {
            LabeledContent {
                Button("Disconnect", action: actions.disconnect)
            } label: {
                Text(verbatim: viewer)
                sessionState
            }
            // 分组表单默认只朗读控制状态和断开按钮，漏掉设备名（#14 B09）。整行合为一个节点并写明朗读内容，
            // 按下仍由系统按钮断开当前会话。
            .accessibilityElement(children: .combine)
            .accessibilityLabel { _ in
                Text(verbatim: viewer)
                sessionState
                Text("Disconnect")
            }
            if model.repairsControlInSession { PermissionRow(.accessibility, model: model, actions: actions) }
            Toggle(isOn: Binding(get: { model.allowsControl }, set: actions.setControl)) {
                Text("Allow Remote Control")
                Text("Connected devices can use the pointer and keyboard.")
            }
        } header: {
            Text("Connected")
        } footer: {
            Text("Disconnect ends this session and keeps this Mac available. Stop Sharing also makes this Mac unavailable until you start sharing again.")
        }
    }
}

/// 状态区：图标、电脑名称、状态标题、配对码、一句说明和当前状态下的主要操作。
private struct HostStatus: View {
    let model: HostPanelModel
    let actions: HostPanelActions

    var body: some View {
        VStack(spacing: 10) {
            if let prompt = model.pairing {
                Text(verbatim: model.title)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text(verbatim: prompt.code)
                    .font(.system(size: 54, weight: .semibold, design: .rounded).monospacedDigit())
                    .tracking(8)
                    .padding(.leading, 8)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    // 配对码不可选择。可选择的 Text 由系统文本视图承载，再加自定义无障碍标签后，辅助功能客户端读取
                    // 标签时会在 accessibilityLabel 与 resolvedRole 之间无限递归，栈溢出崩溃（#14 A12 真实 Mac 两次配对）。
                    .accessibilityLabel(Text(verbatim: prompt.code.map(String.init).joined(separator: " ")))
                    .onAppear { actions.pairingMounted(prompt.id) }
                    .id(prompt.id)
            } else {
                LinkMark(link: model.link, control: model.control)
                    .frame(height: 56)
                    .accessibilityHidden(true)
                Text(verbatim: model.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(verbatim: model.title)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
            VStack(spacing: 4) {
                ForEach(model.detail, id: \.self) { line in
                    Text(verbatim: line)
                }
            }
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { buttons }
                VStack(spacing: 8) { buttons }
            }
            .controlSize(.large)
            .padding(.top, 6)
        }
        .frame(maxWidth: 440)
    }

    @ViewBuilder private var buttons: some View {
        if model.needsNetworkPermission {
            Button("Open System Settings…", action: actions.networkPermission)
        }
        if model.offersAddresses {
            Button("Connection Addresses…") { actions.showSettings(.devices) }
        }
        if model.sharing {
            Button("Stop Sharing", action: actions.toggleSharing)
        } else {
            Button("Start Sharing", action: actions.toggleSharing)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
        if model.disconnectsInHeader {
            Button("Disconnect", action: actions.disconnect)
        }
    }
}

/// 状态图形呼应应用图标：一台显示器，屏幕里的内容随连接状态变化。等待时是向外的信号，
/// 设备接入并可以控制后，图标里的指针才出现；仅查看时是一只眼睛。
/// 等待连接会持续很久，信号保持静止的完整图形；无限循环的符号动效会让空闲的主机一直重绘（77d49f5 实测约占单核 15%）。
/// 只有启动和握手这段短暂过程才播放动效。开启「减弱动态效果」后全部静止，替换不做过渡。
private struct LinkMark: View {
    let link: HostPanelModel.Link
    let control: HostPanelModel.Control
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let blocked = link == .blocked
        Image(systemName: blocked ? "display.trianglebadge.exclamationmark" : "display")
            .font(.system(size: 48))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(blocked ? AnyShapeStyle(.orange) : link == .off ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            .overlay {
                if let glyph {
                    Image(systemName: glyph)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.tint)
                        .symbolEffect(.variableColor.iterative, isActive: link == .starting && !reduceMotion)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .offset(y: -6)
                }
            }
    }

    private var glyph: String? {
        switch link {
        case .off, .blocked: nil
        case .starting: "ellipsis"
        case .discoverable: "dot.radiowaves.left.and.right"
        case .connected: control == .active ? "cursorarrow" : "eye"
        }
    }
}
