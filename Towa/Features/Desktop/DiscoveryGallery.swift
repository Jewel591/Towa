import SwiftUI

/// 设备列表。对照 iOS 设置的蓝牙页：上面一组是「我的 Mac」（已配对，离线的置灰），下面一组是此网络上尚未配对的 Mac，
/// 组头带搜索进度。行用设置的设备行。
/// 放在外部已有的导航容器里，不设导航标题。窄屏整行点按即连接，行尾的详情按钮进入这台 Mac 的详情页；
/// 宽屏作为分栏的侧栏，行由列表选中，详情栏负责连接与详情。
struct DiscoveryGallery: View {
    let sections: MacDiscovery.Sections
    let hidden: [String]
    let last: String
    let problem: MacSearch.Problem?
    let pairingsUnavailable: Bool
    let reloadPairings: () -> Void
    /// 设备搜索是否仍在进行。
    let searching: Bool
    /// 宽屏传入选中项；窄屏传 nil，行本身是按钮。
    let selection: Binding<String?>?
    let model: (String) -> String
    let open: (String) -> Void
    let info: (String) -> Void
    let preview: (String) -> Void
    let hide: (String) -> Void
    let restore: (String) -> Void
    let search: () -> Void
    let openSettings: () -> Void
    let openAddress: () -> Void
    let openGuide: () -> Void
    @State private var slow = false

    private var empty: Bool { sections.isEmpty && hidden.isEmpty && problem == nil && !pairingsUnavailable }

    var body: some View {
        Group {
            if let selection {
                List(selection: selection) { rows }
            } else {
                List { rows }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if empty { looking }
        }
        .task(id: empty) {
            slow = false
            guard empty else { return }
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            slow = true
        }
    }

    @ViewBuilder private var rows: some View {
        if pairingsUnavailable {
            Section {
                Text("Can’t read paired Macs. Unlock this device and try again.")
                Button("Try Again", action: reloadPairings)
            }
        }
        if let problem { trouble(problem) }
        if !sections.mine.isEmpty {
            Section {
                ForEach(sections.mine) { mac in mine(mac) }
            } header: {
                Text("My Macs")
            } footer: {
                if !sections.mine.contains(where: \.online) {
                    Text("A Mac is available when Towa is open on it and both devices are on the same network.")
                }
            }
        }
        if !pairingsUnavailable, !sections.others.isEmpty || (!sections.mine.isEmpty && searching && problem == nil) {
            Section {
                ForEach(sections.others, id: \.self) { host in other(host) }
            } header: {
                HStack(spacing: 8) {
                    Text("Other Macs on This Network")
                    if searching, problem == nil { ProgressView().controlSize(.small) }
                }
            }
        }
        if sections.isEmpty, !hidden.isEmpty, problem == nil, !pairingsUnavailable {
            Section {
                ContentUnavailableView {
                    Label("All Macs Hidden", systemImage: "eye.slash")
                } description: {
                    Text("Show a hidden Mac to connect to it. New Macs appear here automatically.")
                }
            }
            .listRowBackground(Color.clear)
        }
        hiddenMacs
    }

    /// 列表为空时的整页状态。找了一会儿还没有结果，就给出排查步骤和两条出路。
    private var looking: some View {
        ContentUnavailableView {
            if slow {
                Label("No Macs Found", systemImage: "desktopcomputer.trianglebadge.exclamationmark")
            } else {
                Label("Looking for Macs…", systemImage: "dot.radiowaves.left.and.right")
                    .symbolEffect(.variableColor.iterative)
            }
        } description: {
            if slow {
                Text("Make sure Towa is open on your Mac with sharing turned on, and that both devices are on the same Wi-Fi network.")
            } else {
                Text("Connect to the same network and open Towa on your Mac.")
            }
        } actions: {
            if slow {
                Button("Set Up Your Mac", action: openGuide)
                Button("Connect by Address", action: openAddress)
            }
        }
    }

    private func trouble(_ problem: MacSearch.Problem) -> some View {
        Section {
            ContentUnavailableView {
                Label("Can’t Search for Macs", systemImage: "wifi.exclamationmark")
            } description: {
                // 只有本地网络权限被拒时才引导去设置；其他失败与权限无关。
                switch problem {
                case .denied: Text("Allow Local Network access in Settings and check Wi-Fi.")
                case .unavailable: Text("Check Wi-Fi, then search again.")
                }
            } actions: {
                if problem == .denied { Button("Open Settings", action: openSettings) }
                Button("Search Again", action: search)
            }
            // 同一行里有两颗按钮：不用 borderless 时，点行内任意位置会同时触发两者。
            .buttonStyle(.borderless)
            .listRowBackground(Color.clear)
        }
    }

    private func picture(_ host: String, dimmed: Bool = false) -> some View {
        MacArtwork(host: host, model: model(host), animated: false, slot: true)
            .opacity(dimmed ? 0.45 : 1)
            .allowsHitTesting(false)
    }

    @ViewBuilder private func mine(_ mac: MacDiscovery.Sections.Mine) -> some View {
        let kind = MacShape.family(model(mac.host))
        let subtitle = mac.online ? (kind.isEmpty ? nil : Text(verbatim: kind)) : Text("Offline")
        let label = AppleSettingsDeviceRow(name: Text(verbatim: mac.host), model: subtitle,
                                           value: mac.host == last ? Text("Last Used") : nil) {
            picture(mac.host, dimmed: !mac.online)
        }
        Group {
            if selection != nil {
                label.tag(mac.host)
            } else {
                HStack(spacing: 4) {
                    // 行内按钮的文字默认跟随 tint；设备名按列表行处理，固定为正文色。
                    Button { open(mac.host) } label: { label.foregroundStyle(Color.primary).contentShape(.rect) }
                    Button { info(mac.host) } label: {
                        Image(systemName: "info.circle").font(.title3).frame(width: 36, height: 44)
                    }
                    .accessibilityLabel(Text("Details for \(mac.host)"))
                }
                // 同一行里有两颗按钮：不用 borderless 时，点行内任意位置会同时触发两者。
                .buttonStyle(.borderless)
            }
        }
        .swipeActions {
            Button("Hide", systemImage: "eye.slash") { hide(mac.host) }
        }
        .contextMenu {
            Button("Connect", systemImage: "display") { open(mac.host) }
            Button("Mac Details", systemImage: "info.circle") { info(mac.host) }
            Button("Hide", systemImage: "eye.slash") { hide(mac.host) }
        }
    }

    @ViewBuilder private func other(_ host: String) -> some View {
        let kind = MacShape.family(model(host))
        let label = AppleSettingsDeviceRow(name: Text(verbatim: host),
                                           model: kind.isEmpty ? nil : Text(verbatim: kind)) { picture(host) }
        Group {
            if selection != nil {
                label.tag(host)
            } else {
                Button { open(host) } label: { label.foregroundStyle(Color.primary) }
            }
        }
        .swipeActions {
            Button("Hide", systemImage: "eye.slash") { hide(host) }
        }
        .contextMenu {
            Button("View Mac", systemImage: "cube") { preview(host) }
            Button("Connect", systemImage: "display") { open(host) }
            Button("Hide", systemImage: "eye.slash") { hide(host) }
        }
    }

    @ViewBuilder private var hiddenMacs: some View {
        if !hidden.isEmpty {
            if sections.isEmpty {
                // 没有可见的 Mac 时直接展开，恢复入口不藏在折叠里。
                Section("Hidden Macs") { hiddenRows }
            } else {
                Section {
                    DisclosureGroup("Hidden Macs") { hiddenRows }
                }
            }
        }
    }

    private var hiddenRows: some View {
        ForEach(hidden, id: \.self) { host in
            LabeledContent {
                Button("Show") { restore(host) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Show \(host)"))
            } label: {
                Text(verbatim: host)
            }
        }
    }
}

/// 一台 Mac 的连接面板内容：设备名、机型、渲染图，底部一块随状态变化的操作区（连接、配对码、进度、失败重试）。
/// 首次发现时的邀请与之后的连接、配对共用这一张，状态切换时只换底部。
/// 本类型只有内容：窄屏由调用方放进 sheet 并加关闭按钮，宽屏直接放在分栏的详情栏里。
/// 渲染图吸收剩余高度，操作区始终贴底。
struct MacPanel<Footer: View>: View {
    let host: String
    let model: String
    var animated = true
    var lit = false
    @ViewBuilder let footer: () -> Footer
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.verticalSizeClass) private var verticalSize

    var body: some View {
        Group {
            if textSize.isAccessibilitySize || verticalSize == .compact {
                ScrollView { content }
            } else {
                content
            }
        }
    }

    private var content: some View {
        let family = MacShape.family(model)
        return VStack(spacing: 0) {
            Text(verbatim: host)
                .font(.title.weight(.bold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                // 窄屏标题首行与右上角关闭钮同一高度，左右让出关闭钮的宽度。
                .padding(.horizontal, 32)
                .accessibilityAddTraits(.isHeader)

            if !family.isEmpty {
                Text(verbatim: family)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }

            MacArtwork(host: host, model: model, animated: animated, lit: lit)
                .frame(maxWidth: .infinity, minHeight: 140, maxHeight: .infinity)
                .padding(.vertical, 28)
                .accessibilityHidden(true)

            footer()
                .controlSize(.large)
                .frame(maxWidth: .infinity)
                // 操作区比正文更贴近卡边：正文左右 32pt，操作区只让 22pt。
                .padding(.horizontal, -10)
        }
        .padding(.horizontal, 32)
        .padding(.top, 30)
        .padding(.bottom, 22)
    }
}
