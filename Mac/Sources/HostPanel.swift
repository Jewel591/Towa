import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PairingPrompt: Equatable, Identifiable {
    let id: String
    let code: String
}

/// 远程控制所需的系统权限。macOS 27 把它从「辅助功能」改名为「设备控制和数据访问」，
/// 文字按系统版本取名称，用户才能在系统设置里找到同名的一项。
enum ControlPermission {
    static let renamed = if #available(macOS 27, *) { true } else { false }

    static func name(renamed: Bool = renamed) -> LocalizedStringResource {
        renamed ? "Device Control and Data Access" : "Accessibility"
    }

    static func setup(renamed: Bool = renamed) -> LocalizedStringResource {
        renamed ? "Allow Screen Recording to make this Mac available. Allow Device Control and Data Access for remote control."
            : "Allow Screen Recording to make this Mac available. Allow Accessibility for remote control."
    }

    static func viewOnly(renamed: Bool = renamed) -> LocalizedStringResource {
        renamed ? "View only. Allow Device Control and Data Access for remote control."
            : "View only. Allow Accessibility for remote control."
    }
}

/// 主窗口展示的全部状态。由 App 代理在每次主机状态变化时整体刷新，窗口只读取，不自己查询系统。
@MainActor @Observable final class HostPanelModel {
    struct Device: Identifiable, Equatable {
        let id: Data
        let label: String
        /// 显示的名称。知道具体机型时用产品名，同名的设备再加编号区分。
        var name = ""
        /// iPhone、iPad 或 Mac。早期记录没有这一项。
        var kind: String?
        /// 机型代号，如 iPhone18,2。
        var identifier: String?
        let paired: Date?
        let last: Date?
        let current: Bool
    }

    /// 状态图形只有这几种：未共享、受阻、准备中、可被发现、已有设备连接。
    enum Link { case off, blocked, starting, discoverable, connected }
    enum Control { case active, off, unauthorized }
    enum Permission { case screen, accessibility }

    /// 接在这台 Mac 上的一块屏幕。
    struct Screen: Equatable, Identifiable {
        let id: UInt32
        let name: String
        let builtIn: Bool
        /// 与系统设置一致的逻辑分辨率，以及送到显示器的像素尺寸。
        var size = CGSize.zero
        var pixels = CGSize.zero
        /// 刷新率。
        var rate = 0.0

        var resolution: String? { size == .zero ? nil : "\(Int(size.width)) × \(Int(size.height))" }
        func refreshRate(locale: Locale = .current) -> String? {
            rate > 0 ? rate.formatted(.number.precision(.fractionLength(0...2)).locale(locale)) + " Hz" : nil
        }

        /// 外接显示器的图。其他品牌的显示器以 Studio Display 代表。
        var artwork: String {
            name.localizedCaseInsensitiveContains("Pro Display XDR") ? "pro-display-xdr" : "studio-display"
        }

        /// 图中屏幕所在的区域，按图的宽高计。
        var glass: CGRect {
            artwork == "pro-display-xdr" ? CGRect(x: 4.0 / 384, y: 4.0 / 272, width: 376.0 / 384, height: 212.0 / 272) : Self.studioGlass
        }
        static let studioGlass = CGRect(x: 7.0 / 384, y: 7.0 / 295, width: 370.0 / 384, height: 210.0 / 295)
    }
    /// 按摆放位置从左到右。
    var screens = [Screen]()
    /// 主窗口所在的屏幕，其他 Mac 的画面在这里打开。
    var screen: Screen?
    /// 这台 Mac 的产品名，如 MacBook Pro (16-inch, 2021)。
    var machine = ""
    /// 外接的显示器。内建屏幕与这台 Mac 是同一台设备，合上盖子时系统不再列出它，这台 Mac 仍然显示。
    var displays: [Screen] { screens.filter { !$0.builtIn } }
    /// 其他 Mac 在哪块显示器上打开。只有一台设备、在内建屏幕上或有同名显示器时不点名，返回空。
    var destination: String? {
        guard let screen, !screen.builtIn, displays.filter({ $0.name == screen.name }).count == 1 else { return nil }
        return screen.name
    }
    /// 各屏幕当前的壁纸。读不到时缩略图保留原来的蓝色。
    var wallpapers = [UInt32: CGImage]()
    /// 各显示器接到这台 Mac 的线路。系统没有登记的（如隔空播放）不在其中。
    var cables = [UInt32: DisplayCable]()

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
    /// 开关已打开，等待屏幕录制权限。得到权限后自动开始共享。
    var awaitsPermission = false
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
    /// 系统还没有回应时为空。
    var login: Bool?
    var autoShare = false
    var resumeAfterSleep = false
    var devices: [Device] = []
    var devicesFailed = false
    var addresses: [ConnectionAddresses.Entry] = []

    /// 开关的位置。它表示用户的意愿，缺少权限时也停在打开的一侧，并在下方列出要允许的权限。
    var wantsSharing: Bool { sharing || awaitsPermission }

    /// 共享开关下面除状态外还写明说明：受阻时写原因，还没有设备连接过时写怎样连接。
    var explains: Bool { link == .blocked || offersAddresses || (link == .discoverable && devices.isEmpty) }

    /// 主窗口只列出仍缺的权限。没有打开共享或关闭远程控制后不催促，全部权限状态在设置窗口查看。
    /// 有设备连着却只能查看时，辅助功能的补救紧跟在设备行下面，不在这里重复。
    var attention: Permission? {
        if awaitsPermission { return .screen }
        return sharing && control == .unauthorized && !repairsControlInSession ? .accessibility : nil
    }

    /// 主窗口列出的其他设备。正在连接的那台在共享一栏里。
    var connected: Device? { devices.first(where: \.current) }
    var others: [Device] { devices.filter { !$0.current } }

    var repairsControlInSession: Bool { viewer != nil && control == .unauthorized }

    var control: Control { !allowsControl ? .off : canControl ? .active : .unauthorized }

    /// 设备通过认证前没有设备行。显示配对码时断开操作在配对码旁，其余时候在共享开关下面。
    var disconnectsBeforeSession: Bool { busy && viewer == nil }

    /// 最近连接过的排前面；没有连接时间的按密钥字节序排在后面，顺序稳定。
    static func devices(_ credentials: HostCredentials, current: String?,
                        product: (String) -> String? = DeviceProduct.name) -> [Device] {
        let names = credentials.viewers.reduce(into: [Data: String]()) { names, key in
            let detail = credentials.details?[key]
            names[key] = detail?.identifier.flatMap(product) ?? detail?.model
        }
        return credentials.viewers.sorted {
            let a = credentials.details?[$0]?.lastSeen ?? .distantPast
            let b = credentials.details?[$1]?.lastSeen ?? .distantPast
            return a == b ? $0.lexicographicallyPrecedes($1) : a > b
        }.map { key in
            let label = credentials.label(for: key)
            let name = names[key].map { name in
                names.values.filter { $0 == name }.count == 1 ? name
                    : [name, ViewerIdentifier.shortID(publicKey: key)].joined(separator: " · ")
            } ?? label
            return Device(id: key, label: label, name: name, kind: credentials.details?[key]?.model,
                          identifier: credentials.details?[key]?.identifier, paired: credentials.details?[key]?.pairedAt,
                          last: credentials.details?[key]?.lastSeen, current: current == label)
        }
    }
}

/// 窗口里的操作全部交回 App 代理执行：权限、登录项、钥匙串和驱动安装都不在视图里做。
@MainActor struct HostPanelActions {
    var useMac: (MacDestination) -> Void = { _ in }
    var pairAgain: (MacDestination) -> Void = { _ in }
    var connectAddress: (DirectAddress, String?) -> Void = { _, _ in }
    var forgetAddress: (MacDestination) -> Void = { _ in }
    var refreshMacs: () -> Void = {}
    var showViewer: () -> Void = {}
    var stopViewing: () -> Void = {}
    var toggleSound: () -> Void = {}
    var pairingMounted: (String) -> Void = { _ in }
    var showSettings: (SettingsPane?) -> Void = { _ in }
    var setSharing: @MainActor @Sendable (Bool) -> Void = { _ in }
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

/// 主窗口只有一页：上方是这台 Mac 现在的连接，下方依次是其他 Mac、这台 Mac 的共享和连接过的设备。
/// 使用其他 Mac 和共享这台 Mac 互不影响，不必先选用途。
struct HostPanel: View {
    let model: HostPanelModel
    /// 无法显示远程画面的 Mac 没有这一项，只提供共享。
    let viewer: MacViewerModel?
    let actions: HostPanelActions
    @State private var stage = PointerStage()
    @State private var position = ScrollPosition(edge: .top)
    /// 内容滚到标题栏下面时标题栏的高度，停在顶部时为零。
    @State private var titlebar: CGFloat = 0

    /// 顶部和共享一栏要用户留意的几件事。任何一项变化都回到页面顶部，配对码和断开按钮不会留在看不见的地方。
    private struct Notice: Equatable {
        var pairing: String?
        var viewer: String?
        var busy: Bool?
        var issue: String?
    }

    var body: some View {
        // 整页一起滚动，顶部的连接图也不固定。
        ScrollView {
            VStack(spacing: 0) {
                if let prompt = model.pairing {
                    PairingHeader(prompt: prompt, model: model, actions: actions)
                } else {
                    ScreensHeader(setup: model, viewer: viewer, actions: actions)
                }
                if let issue = viewer?.issue {
                    Text(verbatim: issue)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 28).padding(.vertical, 8)
                }
                Form {
                    // 有设备连着时，断开和控制权限排在最前面，不用滚动。
                    if model.viewer != nil { SharingSection(model: model, viewer: viewer, actions: actions) }
                    if let viewer { MacSections(model: viewer, actions: actions) }
                    if model.viewer == nil { SharingSection(model: model, viewer: viewer, actions: actions) }
                    if !model.others.isEmpty { DeviceSection(devices: model.others) }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                // 表单自己不滚动，按内容高度排在页面里。
                .scrollDisabled(true)
                .fixedSize(horizontal: false, vertical: true)
            }
            #if canImport(MascotKit)
            .overlay { PointerMascot() }
            #endif
            .coordinateSpace(.named(PointerStage.space))
        }
        .scrollPosition($position)
        .scrollBounceBehavior(.basedOnSize)
        // 内容滚到窗口按钮下面时渐隐。系统的渐隐效果要求标题栏不透明，停在顶部时会多出一条分隔线。
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top > 1 ? $0.contentInsets.top : 0 } action: { titlebar = $1 }
        .overlay(alignment: .top) {
            if titlebar > 0 {
                let color = Color(nsColor: .windowBackgroundColor)
                LinearGradient(stops: [.init(color: color, location: 0.55), .init(color: color.opacity(0), location: 1)], startPoint: .top, endPoint: .bottom)
                    .frame(height: titlebar + 8)
                    .offset(y: -titlebar)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: Notice(pairing: model.pairing?.id, viewer: model.viewer, busy: viewer?.busy, issue: viewer?.issue)) {
            position.scrollTo(edge: .top)
        }
        .environment(stage)
        .frame(minWidth: 420, minHeight: 500)
    }
}

/// 有新设备请求配对时，代替顶部的连接图显示六位码。
private struct PairingHeader: View {
    let prompt: PairingPrompt
    let model: HostPanelModel
    let actions: HostPanelActions

    var body: some View {
        VStack(spacing: 10) {
            Text(verbatim: model.title)
                .font(.title2.weight(.semibold))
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
            ForEach(model.detail, id: \.self) { Text(verbatim: $0) }
                .foregroundStyle(.secondary)
            if model.disconnectsBeforeSession {
                Button("Disconnect", action: actions.disconnect)
                    .controlSize(.large)
                    .padding(.top, 6)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 440)
        .padding(.horizontal, 28).padding(.top, 16).padding(.bottom, 4)
    }
}

/// 顶部始终显示当前的连接：外接的显示器接着这台 Mac，连接后右边再接上另一台 Mac 提供的屏幕。
private struct ScreensHeader: View {
    let setup: HostPanelModel
    let viewer: MacViewerModel?
    let actions: HostPanelActions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var active

    var body: some View {
        // 正在使用的另一台 Mac。
        let remote = viewer.flatMap { $0.busy ? $0 : nil }
        let displays = setup.displays, alone = displays.isEmpty && remote == nil
        // 按实物的大小关系，这台 Mac 画得比显示器小。电脑名称往往比机型长，没有连接其他 Mac 时这一栏加宽。
        let ratio = alone ? 1 : MacShape.resolve(setup.machine, host: "").scale
        let column = alone ? 2.5 : remote != nil ? max(ratio, 0.72) : 1.25
        let slack: CGFloat = remote != nil && !displays.isEmpty ? 18 : 0, gap: CGFloat = remote != nil ? 100 : 0
        let width = min(130, (384 - slack - gap) / (CGFloat(displays.count) + column + (remote != nil ? 1 : 0)))
        // 这台 Mac 的图两侧到这一栏边缘的留白。
        let margin = width * (column - ratio) / 2
        let cables = DisplayCables(count: displays.count, width: width, reach: slack + margin + width * ratio * 0.04)
        let live = remote?.phase == .watching
        VStack(spacing: 6) {
            HStack(alignment: .top, spacing: 0) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(displays) { screen in
                        VStack(spacing: 8) {
                            picture(screen).frame(width: width, height: width * 0.77, alignment: .bottom)
                            caption(screen.name)
                        }
                        .frame(width: width)
                        .accessibilityElement(children: .combine)
                        .accessibilityValue(Text(verbatim: CableFacts.summary(screen, setup.cables[screen.id])))
                    }
                    VStack(spacing: 8) {
                        Image(nsImage: ThisMac.artwork).resizable().interpolation(.high).scaledToFit()
                            // 有设备在控制这台 Mac 时，光标站在它的上沿。
                            .overlay(alignment: .top) {
                                if setup.link == .connected, setup.control == .active {
                                    PointerMark().alignmentGuide(.top) { $0[.bottom] - 1 }
                                }
                            }
                            .frame(width: width * ratio, height: width * 0.77, alignment: .bottom)
                            .accessibilityHidden(true)
                        caption(setup.name, Text("(This Mac)"))
                    }
                    .frame(width: width * column)
                    .padding(.leading, slack)
                    .accessibilityElement(children: .combine)
                }
                .background(alignment: .top) {
                    cables
                        .stroke(.tertiary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .overlay {
                            // 正被另一台设备查看时停下，不让静止的画面不断有新帧要编码。
                            CableLight(cables: cables, moves: !reduceMotion && setup.viewer == nil && (active || live), relay: live)
                        }
                        .background {
                            Color.clear.pointerPlace(\.picture)
                                .padding(.trailing, margin).padding(.leading, displays.isEmpty ? margin : 0)
                        }
                        .frame(height: width * 0.77)
                        .accessibilityHidden(true)
                }
                .overlay(alignment: .top) {
                    // 设备图的透明部分会挡住后面的线，悬停的区域放在最上层。
                    ZStack {
                        ForEach(Array(displays.enumerated()), id: \.element.id) { index, screen in
                            CableInfo(screen: screen, cable: setup.cables[screen.id], cables: cables, index: index)
                        }
                    }
                    .frame(height: width * 0.77)
                    .accessibilityHidden(true)
                }
                if let remote {
                    connection(remote).frame(width: gap, height: width * 0.77).transition(.opacity)
                    VStack(spacing: 8) {
                        screen(of: remote, width: width)
                        caption(remote.name, remote.fiveK ? Text("Virtual Display") : Text("Shared Display"))
                    }
                    .frame(width: width)
                    .accessibilityElement(children: .combine)
                    .transition(.opacity)
                }
            }
            .padding(.bottom, 8)
            if let remote { status(remote) }
            else if setup.link == .connected { sharingTitle }
            else if viewer != nil {
                Group {
                    if let destination = setup.destination { Text("Other Macs open on \(destination).") }
                    else if setup.screen != nil { Text("Other Macs open on this display.") }
                }
                .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 28).padding(.top, 16).padding(.bottom, 4)
        .animation(reduceMotion ? nil : .smooth, value: displays)
        .animation(reduceMotion ? nil : .smooth, value: remote == nil)
        .animation(reduceMotion ? nil : .smooth, value: remote?.phase == .watching)
    }

    /// 这台 Mac 正被查看。能控制时光标已经站在图上，只能查看时标题前是一只眼睛。
    private var sharingTitle: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if setup.control != .active {
                Image(systemName: "eye").foregroundStyle(.tint).accessibilityHidden(true)
            }
            Text(verbatim: setup.title)
        }
        .font(.title2.weight(.semibold))
    }

    @ViewBuilder private func picture(_ screen: HostPanelModel.Screen) -> some View {
        if let picture = NSImage(named: screen.artwork) {
            Image(nsImage: picture).resizable().interpolation(.high).scaledToFit()
                .overlay {
                    if let wallpaper = setup.wallpapers[screen.id] { fill(screen.glass, with: wallpaper) }
                }
                .accessibilityHidden(true)
        } else {
            Image(systemName: "display").resizable().scaledToFit().fontWeight(.light).foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    /// 壁纸铺在图中屏幕的位置。
    private func fill(_ glass: CGRect, with wallpaper: CGImage) -> some View {
        GeometryReader { space in
            Image(decorative: wallpaper, scale: 1).resizable().interpolation(.high).scaledToFill()
                .frame(width: space.size.width * glass.width, height: space.size.height * glass.height)
                .clipped()
                .offset(x: space.size.width * glass.minX, y: space.size.height * glass.minY)
        }
    }

    /// 屏幕里放着提供画面的那台 Mac，背景是它的壁纸。收到画面前为灰色，表示这块屏幕还不能用。
    private func screen(of model: MacViewerModel, width: CGFloat) -> some View {
        let live = model.phase == .watching
        // 社区版不含设备图。
        let artwork = NSImage(named: "studio-display"), wallpaper = artwork == nil ? nil : model.wallpaper
        return (artwork.map { Image(nsImage: $0) } ?? Image(systemName: "display")).resizable().interpolation(.high).scaledToFit()
            .overlay {
                if let wallpaper { fill(HostPanelModel.Screen.studioGlass, with: wallpaper).transition(.opacity) }
            }
            .overlay(alignment: .top) {
                MacThumbnail(shape: MacShape.resolve(model.machine, host: model.name))
                    .frame(width: width * 0.46, height: width * 0.26)
                    .shadow(radius: wallpaper == nil ? 0 : 3, y: wallpaper == nil ? 0 : 1)
                    .padding(.top, width * 0.16)
            }
            .frame(width: width, height: width * 0.77, alignment: .bottom)
            .animation(reduceMotion ? nil : .smooth, value: wallpaper == nil)
            .saturation(live ? 1 : 0)
            .opacity(live ? 1 : 0.4)
            .accessibilityHidden(true)
    }

    /// 两块屏幕之间的线路，上方是画面，下方是线路。读到实际线路前，按是否选用雷雳显示。
    private func connection(_ model: MacViewerModel) -> some View {
        let live = model.phase == .watching
        let kind = model.link?.kind ?? (model.wired ? .thunderbolt : .other)
        // 上下两半等高，文字陆续出现时线路始终对准屏幕中央。
        return VStack(spacing: 3) {
            VStack(spacing: 0) {
                if live, let display = model.display {
                    // 与系统设置一致，写逻辑分辨率。画面的像素尺寸放在提示里。
                    let size = display.bounds.size, scale = display.scale
                    Text(verbatim: "\(Int(size.width)) × \(Int(size.height))").font(.caption.weight(.medium))
                        .help("\(String(Int(size.width * scale))) × \(String(Int(size.height * scale))) pixels")
                        .transition(.opacity)
                    if let rate = model.rate {
                        Text("Up to \(rate) fps").font(.caption2).foregroundStyle(.secondary)
                            .contentTransition(.numericText(value: Double(rate)))
                            .help("The highest frame rate that both the other Mac and this display support.")
                            .transition(.opacity)
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            ZStack {
                LinkWire(live: live, moves: !reduceMotion).frame(height: 2)
                Image(systemName: kind == .thunderbolt ? "cable.connector" : kind == .wifi ? "wifi" : "network")
                    .font(.body.weight(.medium))
                    .foregroundStyle(live ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    .symbolEffect(.bounce, value: live)
                    .symbolEffectsRemoved(reduceMotion)
            }
            .accessibilityHidden(true)
            VStack(spacing: 0) {
                Group {
                    switch kind {
                    case .thunderbolt: Text("Thunderbolt")
                    case .ethernet: Text("Ethernet")
                    case .wifi: Text(verbatim: "Wi-Fi")
                    case .other: model.active?.direct == nil ? Text("Local network") : Text("Network")
                    }
                }
                .font(.caption.weight(.medium))
                if live, let speed = model.link?.speed() {
                    Text("Up to \(speed)").font(.caption2).foregroundStyle(.secondary)
                        .help("The link speed of this Mac’s connection. Actual transfer speeds are lower.")
                        .transition(.opacity)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .lineLimit(1).minimumScaleFactor(0.8)
        .padding(.horizontal, 6)
        .animation(reduceMotion ? nil : .smooth, value: model.display)
        .animation(reduceMotion ? nil : .smooth, value: model.rate)
        .animation(reduceMotion ? nil : .smooth, value: model.link)
        .accessibilityElement(children: .combine)
    }

    private func caption(_ name: String, _ role: Text? = nil) -> some View {
        VStack(spacing: 1) {
            Text(verbatim: name).font(.callout.weight(.medium)).lineLimit(2).truncationMode(.middle).help(Text(verbatim: name))
            role?.font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder private func status(_ model: MacViewerModel) -> some View {
        Group {
            switch model.phase {
            case .watching: Text("Connected")
            case .reconnecting: Text("Reconnecting…")
            default: Text("Connecting…")
            }
        }
        .font(.title2.weight(.semibold))
        if model.phase == .pairing {
            Text("Enter the six-digit code shown on the other Mac.").foregroundStyle(.secondary)
        }
        HStack(spacing: 12) {
            Button("Show Screen", action: actions.showViewer).buttonStyle(.borderedProminent)
            Button("Disconnect", action: actions.stopViewing)
        }
        .controlSize(.large)
        .padding(.top, 8)
    }
}

/// 显示器接到这台 Mac 的线，画在设备图后面：从这台 Mac 的左侧沿桌面伸出，接到每个底座的右侧，与画面传送的方向一致。
private struct DisplayCables: Shape {
    let count: Int
    /// 每块显示器的宽度。
    var width: CGFloat
    /// 最右一块显示器的右边缘到线头的距离。
    var reach: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(width, reach) }
        set { (width, reach) = (newValue.first, newValue.second) }
    }

    func path(in rect: CGRect) -> Path {
        Path { path in (0..<count).forEach { path.addPath(cable($0, in: rect)) } }
    }

    func cable(_ index: Int, in rect: CGRect) -> Path {
        let start = CGPoint(x: rect.minX + CGFloat(count) * width + reach, y: rect.maxY - 2)
        let end = CGPoint(x: rect.minX + (CGFloat(index) + 0.6) * width, y: rect.maxY - width * 0.1)
        let middle = (start.x + end.x) / 2
        return Path { path in
            path.move(to: start)
            path.addCurve(to: end, control1: CGPoint(x: middle, y: start.y), control2: CGPoint(x: middle, y: end.y))
        }
    }
}

/// 连线附近的悬停区域。指针停留片刻后，在连线上方显示这条线的连接信息。
private struct CableInfo: View {
    let screen: HostPanelModel.Screen
    let cable: DisplayCable?
    let cables: DisplayCables
    let index: Int
    @State private var hovering = false
    @State private var shown = false

    private struct Band: Shape {
        let cables: DisplayCables
        let index: Int
        func path(in rect: CGRect) -> Path {
            cables.cable(index, in: rect).strokedPath(StrokeStyle(lineWidth: 24, lineCap: .round))
        }
    }

    var body: some View {
        let band = Band(cables: cables, index: index)
        GeometryReader { space in
            Color.clear
                .contentShape(band)
                .onHover { hovering = $0 }
                // 卡片贴着悬停区域的外缘，不会盖住指针后又因指针离开而收起。
                .popover(isPresented: $shown, attachmentAnchor: .rect(.rect(band.path(in: CGRect(origin: .zero, size: space.size)).boundingRect)),
                         arrowEdge: .top) { CableFacts(screen: screen, cable: cable) }
        }
        .task(id: hovering) {
            if hovering {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
            shown = hovering
        }
    }
}

/// 一条显示器连线的线路、分辨率、刷新率与速率。读不到的项不列出。
private struct CableFacts: View {
    let screen: HostPanelModel.Screen
    let cable: DisplayCable?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                if let kind = Self.kind(cable) { Text(kind) } else { Text(verbatim: screen.name) }
            } icon: {
                Image(systemName: "cable.connector").foregroundStyle(.tint)
            }
            .font(.headline)
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 5) {
                if let resolution = screen.resolution {
                    GridRow {
                        Text("Resolution").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: resolution)
                            if screen.pixels != screen.size {
                                Text("\(String(Int(screen.pixels.width))) × \(String(Int(screen.pixels.height))) pixels")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let rate = screen.refreshRate() {
                    GridRow {
                        Text("Refresh Rate").foregroundStyle(.secondary)
                        Text(verbatim: rate)
                    }
                }
                if let speed = cable?.speed() {
                    GridRow {
                        Text("Link Speed").foregroundStyle(.secondary)
                        Text("Up to \(speed)")
                    }
                }
            }
            .font(.callout)
            .monospacedDigit()
        }
        .fixedSize()
        .padding(14)
    }

    private static func kind(_ cable: DisplayCable?) -> LocalizedStringResource? {
        switch cable?.kind {
        case .thunderbolt: "Thunderbolt"
        case .usbC: "USB-C"
        case .hdmi: "HDMI"
        case nil: nil
        }
    }

    /// 旁白在显示器名称后朗读同样的内容。
    static func summary(_ screen: HostPanelModel.Screen, _ cable: DisplayCable?) -> String {
        [kind(cable).map { String(localized: $0) }, screen.resolution, screen.refreshRate(),
         cable?.speed().map { String(localized: "Up to \($0)") }].compactMap(\.self).formatted(.list(type: .and, width: .narrow))
    }
}

/// 沿连线从这台 Mac 流向显示器的光。
private struct CableLight: NSViewRepresentable {
    let cables: DisplayCables
    let moves: Bool
    /// 另一台 Mac 的线路上也有光点时，等它到达这台 Mac 再接着出发。
    let relay: Bool

    func makeNSView(context: Context) -> CableLightView { CableLightView() }
    func updateNSView(_ view: CableLightView, context: Context) { view.show(cables, moves: moves, relay: relay) }
}

/// 与 `LinkWireView` 相同，动画由系统渲染，窗口被完全遮挡时停止。
private final class CableLightView: NSView {
    /// 光与连线一样粗，外面只有柔和的光晕。两层阴影叠出近处亮、远处淡的过渡。
    private var lights = [(halo: CAShapeLayer, core: CAShapeLayer)]()
    private var cables = DisplayCables(count: 0, width: 0, reach: 0)
    private var moves = false
    private var relay = false
    private var laid = CGSize.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = false
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        // 与官网的连线光效同色，不随强调色变化。
        let color = NSColor.systemBlue.cgColor
        for layer in lights.flatMap({ [$0.halo, $0.core] }) {
            layer.strokeColor = color
            layer.shadowColor = color
        }
    }

    func show(_ cables: DisplayCables, moves: Bool, relay: Bool) {
        let shaped = cables.count != self.cables.count || cables.width != self.cables.width || cables.reach != self.cables.reach
        guard shaped || moves != self.moves || relay != self.relay else { return }
        (self.cables, self.moves, self.relay) = (cables, moves, relay)
        if shaped { shape() }
        animate()
    }

    override func layout() {
        super.layout()
        guard bounds.size != laid else { return }
        laid = bounds.size
        shape()
        animate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default, name = NSWindow.didChangeOcclusionStateNotification
        center.removeObserver(self, name: name, object: nil)
        if let window { center.addObserver(self, selector: #selector(animate), name: name, object: window) }
        animate()
    }

    private func shape() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        while lights.count > cables.count {
            let light = lights.removeLast()
            light.halo.removeFromSuperlayer()
            light.core.removeFromSuperlayer()
        }
        while lights.count < cables.count {
            let light = (halo: CAShapeLayer(), core: CAShapeLayer())
            for (layer, radius) in [(light.halo, 5.0), (light.core, 2.0)] {
                layer.fillColor = nil
                layer.lineCap = .round
                layer.lineWidth = 2
                layer.shadowRadius = radius
                layer.shadowOffset = .zero
                layer.shadowOpacity = 1
                // 平时看不见，只在沿线移动时显现。
                layer.opacity = 0
                self.layer?.addSublayer(layer)
            }
            lights.append(light)
        }
        for (index, light) in lights.enumerated() {
            let path = cables.cable(index, in: bounds).cgPath
            for layer in [light.halo, light.core] {
                layer.frame = bounds
                layer.path = path
            }
        }
        needsDisplay = true
    }

    @objc private func animate() {
        let layers = lights.flatMap { [$0.halo, $0.core] }
        layers.forEach { $0.removeAllAnimations() }
        guard moves, laid.width > 0, window?.occlusionState.contains(.visible) == true else { return }
        let duration = relay ? 1.2 : 1.6, cycle = relay ? LinkWireView.cycle : 3.6
        // 光段的两端先后走完全程，从这台 Mac 里伸出，在显示器处收尾。
        func travel(_ key: String, delay: Double) -> CABasicAnimation {
            let move = CABasicAnimation(keyPath: key)
            move.fromValue = 0
            move.toValue = 1
            move.beginTime = delay
            move.duration = duration * 0.84
            move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            move.fillMode = .both
            return move
        }
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.12, 0.85, 1]
        fade.duration = duration
        let flow = CAAnimationGroup()
        flow.animations = [travel("strokeEnd", delay: 0), travel("strokeStart", delay: duration * 0.16), fade]
        flow.duration = cycle
        flow.repeatCount = .infinity
        for layer in layers {
            flow.beginTime = layer.convertTime(relay ? LinkWireView.departure() + LinkWireView.arrival : CACurrentMediaTime() + 0.4, from: nil)
            layer.add(flow, forKey: "flow")
        }
    }
}

private extension MacShape {
    /// 与 27 英寸显示器并排时的宽度比例。
    var scale: CGFloat {
        switch self {
        case .book, .largeBook, .air, .largeAir, .neo: 0.8
        case .imac: 0.95
        case .mini, .studio, .tower: 0.42
        case .unknown: 0.6
        }
    }
}

/// 两块屏幕之间的线。连接途中光点从这台 Mac 移向对方，收到画面后从对方移过来。
private struct LinkWire: NSViewRepresentable {
    let live: Bool
    let moves: Bool

    func makeNSView(context: Context) -> LinkWireView { LinkWireView() }
    func updateNSView(_ view: LinkWireView, context: Context) { view.show(live: live, moves: moves) }
}

/// 动画由系统渲染，不占用主线程，观看画面的绘制也在主线程。窗口被完全遮挡时停止。
private final class LinkWireView: NSView {
    /// 光点往返一轮的时长，以及出发后到达这台 Mac 的时刻。
    static let cycle = 2.4
    static let arrival = 1.05
    /// 下一轮出发的时刻，按统一的时钟对齐，显示器连线上的光由此接上。
    static func departure() -> CFTimeInterval { (CACurrentMediaTime() / cycle).rounded(.up) * cycle }

    /// 中间留给图标的空隙。
    private static let gap: CGFloat = 26
    private let light = CAGradientLayer()
    private let wire = CAShapeLayer()
    private var live = false
    private var moves = false
    private var laid = CGSize.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        light.locations = [0, 0.25, 1]
        layer?.addSublayer(light)
        layer?.mask = wire
    }
    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let color = live ? NSColor.controlAccentColor : .secondaryLabelColor
        layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        light.colors = [color.withAlphaComponent(0), color, color.withAlphaComponent(0)].map(\.cgColor)
    }

    func show(live: Bool, moves: Bool) {
        guard live != self.live || moves != self.moves else { return }
        self.live = live
        self.moves = moves
        needsDisplay = true
        animate()
    }

    override func layout() {
        super.layout()
        guard bounds.size != laid else { return }
        laid = bounds.size
        let side = max(0, (laid.width - Self.gap) / 2), radius = min(laid.height, side) / 2
        let path = CGMutablePath()
        for x in [0, laid.width - side] {
            path.addRoundedRect(in: CGRect(x: x, y: 0, width: side, height: laid.height), cornerWidth: radius, cornerHeight: radius)
        }
        wire.path = path
        animate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default, name = NSWindow.didChangeOcclusionStateNotification
        center.removeObserver(self, name: name, object: nil)
        if let window { center.addObserver(self, selector: #selector(animate), name: name, object: window) }
        animate()
    }

    @objc private func animate() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        light.removeAllAnimations()
        // 每轮之间光点停在线外。
        let length = laid.width * 0.5, start = -length / 2, end = laid.width + length / 2
        light.bounds = CGRect(x: 0, y: 0, width: length, height: laid.height)
        light.position = CGPoint(x: start, y: laid.height / 2)
        light.startPoint = CGPoint(x: live ? 0 : 1, y: 0.5)
        light.endPoint = CGPoint(x: live ? 1 : 0, y: 0.5)
        guard moves, laid.width > 0, window?.occlusionState.contains(.visible) == true else { return }
        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = live ? end : start
        move.toValue = live ? start : end
        move.duration = 1.5
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        let cycle = CAAnimationGroup()
        cycle.animations = [move]
        cycle.duration = Self.cycle
        cycle.repeatCount = .infinity
        cycle.beginTime = light.convertTime(Self.departure(), from: nil)
        light.add(cycle, forKey: "flow")
    }
}

/// 列出正在共享的 Mac 和已存的地址，点按名称即连接。
private struct MacSections: View {
    let model: MacViewerModel
    let actions: HostPanelActions
    @State private var entering = false
    /// 表单关闭后再连接，新开的窗口才能取得键盘。
    @State private var request: (address: DirectAddress, account: String?)?

    var body: some View {
        // 这台 Mac 正被查看时不能使用其他 Mac，不提示去查找。
        if !model.macs.isEmpty || !model.incoming {
            Section {
                ForEach(model.macs) { row($0) }
                if !model.incoming, !model.busy, model.macs.isEmpty || (model.searchFailed && model.items.isEmpty) { guide }
                Button("Connect by Address…") { entering = true }
                    .disabled(model.busy || model.incoming)
                    .sheet(isPresented: $entering, onDismiss: {
                        if let request { actions.connectAddress(request.address, request.account) }
                        request = nil
                    }) {
                        AddressForm(model: model) { request = ($0, $1) }
                    }
            } header: {
                Text("Other Macs")
            } footer: {
                if model.incoming { Text("Disconnect the current viewer first.") }
                else if model.busy, model.macs.count > 1 { Text("Disconnect from \(model.name) to use another Mac.") }
            }
        }
        if !model.macs.isEmpty {
            Section {
                Toggle("Play Mac audio", isOn: Binding(get: { model.sound }, set: { _ in actions.toggleSound() }))
                    .disabled(model.phase == .watching && !model.soundAvailable)
            }
        }
    }

    private var guide: some View {
        Group {
            if model.searchFailed {
                VStack(spacing: 12) {
                    Text("Check Local Network access in System Settings.")
                    Button("Open System Settings…", action: actions.networkPermission)
                }
            } else {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small).padding(.bottom, 2)
                    Text("Start sharing in Towa on the other Mac.")
                    Text("Connect both Macs with a Thunderbolt cable or to the same network.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Refresh", action: actions.refreshMacs).padding(.top, 4)
                }
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private func row(_ item: MacDestination) -> some View {
        let phase = model.phase(of: item)
        return HStack {
            if phase != .browsing {
                // 点按正在使用的 Mac 回到画面。
                Button(action: actions.showViewer) { label(item, phase: phase) }.buttonStyle(.plain)
            } else if model.busy || model.incoming {
                // 一次只能使用一台 Mac。其余的照常显示，不可点按。
                label(item, phase: phase)
            } else {
                Button { actions.useMac(item) } label: { label(item, phase: phase) }.buttonStyle(.plain)
                if model.changedIdentity == item.id {
                    Button("Pair Again") { actions.pairAgain(item) }
                }
                if item.wired && model.cableFailure == item.id {
                    Button("Use Local Network") { actions.useMac(item.overNetwork) }
                }
                if item.direct != nil {
                    Menu {
                        Button("Forget Address") { actions.forgetAddress(item) }
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }
            }
        }
    }

    private func label(_ item: MacDestination, phase: MacViewerModel.Phase) -> some View {
        HStack(spacing: 12) {
            MacThumbnail(shape: MacShape.resolve(item.model, host: item.name)).frame(width: 22, height: 20)
                .deviceDisc(active: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.name).lineLimit(1)
                HStack(spacing: 4) {
                    switch phase {
                    case .browsing: Text("Not Connected")
                    case .watching: Text("Connected")
                    case .reconnecting: Text("Reconnecting…")
                    default: Text("Connecting…")
                    }
                    if item.direct == nil {
                        Text(verbatim: "·")
                        model.wired(item) ? Text("Thunderbolt") : Text("Local network")
                    } else if let address = item.address {
                        Text(verbatim: "·")
                        Text(verbatim: address).lineLimit(1).truncationMode(.middle)
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Group {
                switch phase {
                case .browsing:
                    if !model.busy && !model.incoming {
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                case .watching: Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                default: ProgressView().controlSize(.small)
                }
            }
            .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
    }
}

/// 输入局域网发现不到的 Mac 的地址。已配对的 Mac 选中名称即可核对身份，不必重新配对。
private struct AddressForm: View {
    let model: MacViewerModel
    let connect: (DirectAddress, String?) -> Void
    @State private var address = ""
    @State private var account: String?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Connect by Address").font(.headline).padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Host Name or IP Address", text: $address)
                        .autocorrectionDisabled().focused($focused)
                    if !model.pairings.isEmpty {
                        Picker("Mac", selection: $account) {
                            Text("Pair a New Mac").tag(String?.none)
                            ForEach(model.pairings) { Text(verbatim: $0.host).tag(Optional($0.host)) }
                        }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("On the other Mac, open Towa and find Connection Addresses. For a paired Mac, select its name to verify its identity.")
                        Text("To connect from another place, join both Macs to the same private network, such as Tailscale. Then enter the other Mac’s address on that network.")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect") {
                    guard let parsed else { return }
                    connect(parsed, account)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(parsed == nil || model.busy || model.incoming)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 400)
        .onAppear { focused = true }
        .onChange(of: address) {
            guard let parsed else { return }
            if let known = DirectTarget.account(for: parsed, saved: model.saved.compactMap(\.direct), pairings: model.pairings) {
                account = known
            }
        }
    }

    private var parsed: DirectAddress? { DirectAddress(address) }
}

/// 这台 Mac 的共享：开关下方写当前状态，受阻时写明原因并给出处理办法。有设备连着时接着列出这台设备。
private struct SharingSection: View {
    let model: HostPanelModel
    let viewer: MacViewerModel?
    let actions: HostPanelActions

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { model.wantsSharing }, set: actions.setSharing)) {
                Text("Share This Mac")
                // 等待权限时状态仍是未共享，与打开的开关对不上，只写要做什么。
                if !model.awaitsPermission { Text(verbatim: model.title) }
                if model.explains {
                    ForEach(model.detail, id: \.self) { Text(verbatim: $0) }
                }
            }
            .pointerPlace(\.card)
            // 查找其他 Mac 也缺这项权限时，那一栏已有同一个按钮。
            if model.needsNetworkPermission, viewer?.searchFailed != true {
                Button("Open System Settings…", action: actions.networkPermission)
            }
            if model.offersAddresses {
                Button("Connection Addresses…") { actions.showSettings(.devices) }
            }
            if let permission = model.attention {
                // 屏幕录制的用途已写在开关下面，行内不再重复。
                PermissionRow(permission, model: model, actions: actions, compact: permission == .screen)
            }
            if model.disconnectsBeforeSession, model.pairing == nil {
                Button("Disconnect", action: actions.disconnect)
            }
            if let viewer = model.viewer { session(viewer) }
        } footer: {
            if let hint = model.stopHint { Text(verbatim: hint) }
        }
    }

    @ViewBuilder private var sessionState: some View {
        switch model.control {
        case .active: Text("Remote control is active.")
        case .off: Text("View only. Turn on Allow Remote Control to control this Mac.")
        case .unauthorized: Text(ControlPermission.viewOnly())
        }
        if model.microphone { Text("Phone microphone connected") }
    }

    @ViewBuilder private func session(_ viewer: String) -> some View {
        let name = model.connected?.name ?? viewer
        LabeledContent {
            Button("Disconnect", action: actions.disconnect)
        } label: {
            HStack(spacing: 12) {
                if let device = model.connected { DeviceThumbnail(device: device) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name)
                    Group { sessionState }.font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        // 分组表单默认只朗读控制状态和断开按钮，漏掉设备名（#14 B09）。整行合为一个节点并写明朗读内容，
        // 按下仍由系统按钮断开当前会话。
        .accessibilityElement(children: .combine)
        .accessibilityLabel { _ in
            Text(verbatim: name)
            sessionState
            Text("Disconnect")
        }
        if model.repairsControlInSession { PermissionRow(.accessibility, model: model, actions: actions) }
        Toggle(isOn: Binding(get: { model.allowsControl }, set: actions.setControl)) {
            Text("Allow Remote Control")
            Text("Connected devices can use the pointer and keyboard.")
        }
    }
}

/// 系统按机型代号提供的产品名和设备图。系统还不认识的新机型返回空。
enum DeviceProduct {
    static func type(_ identifier: String) -> UTType? {
        let type = UTType(tag: identifier, tagClass: UTTagClass(rawValue: "com.apple.device-model-code"), conformingTo: nil)
        return type?.isDynamic == false ? type : nil
    }

    static func name(_ identifier: String) -> String? { type(identifier)?.localizedDescription }
}

private extension View {
    /// 列表里的设备图统一放在圆底里。可用或正在连接时为彩色，未连接时为灰色。
    func deviceDisc(active: Bool) -> some View {
        saturation(active ? 1 : 0)
            .opacity(active ? 1 : 0.5)
            .frame(width: 32, height: 32)
            .background(active ? AnyShapeStyle(.background) : AnyShapeStyle(.quaternary), in: .circle)
            .accessibilityHidden(true)
    }
}

/// 连接过这台 Mac 的其他设备。
private struct DeviceSection: View {
    let devices: [HostPanelModel.Device]

    var body: some View {
        Section("Devices") {
            ForEach(devices) { device in
                HStack(spacing: 12) {
                    DeviceThumbnail(device: device)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: device.name).lineLimit(1)
                        DeviceStamp(device: device).font(.callout).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// 设备图。
private struct DeviceThumbnail: View {
    let device: HostPanelModel.Device

    var body: some View {
        picture
            .deviceDisc(active: device.current)
    }

    @ViewBuilder private var picture: some View {
        if let type = device.identifier.flatMap(DeviceProduct.type) {
            // 系统图四周自带留白，图槽比裁好的图稍大，机身看起来才一样高。
            Image(nsImage: NSWorkspace.shared.icon(for: type)).resizable().interpolation(.high).frame(width: 24, height: 24)
        } else if device.kind == "Mac" {
            MacThumbnail(shape: .imac).frame(width: 22, height: 20)
        } else if let name = device.kind == "iPhone" ? "iphone-17-pro-silver" : device.kind == "iPad" ? "ipad-pro-11-m5" : nil,
                  let image = NSImage(named: name) {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFit().frame(width: 20, height: 20)
        } else {
            Image(systemName: device.kind == "iPhone" ? "iphone" : device.kind == "iPad" ? "ipad" : "macbook.and.iphone")
                .foregroundStyle(.secondary)
        }
    }
}

/// 最近一次连接的时间，从未连接过时显示配对日期。
struct DeviceStamp: View {
    let device: HostPanelModel.Device

    var body: some View {
        if let last = device.last {
            Text("Last connected \(last, format: .dateTime.year().month().day().hour().minute())")
        } else if let paired = device.paired {
            Text("Paired \(paired, format: .dateTime.year().month().day())")
        }
    }
}

/// 本机的产品图：系统为这台 Mac 提供的电脑图标（与「关于本机」同一套 Apple 设备图，机型与颜色都对应本机），
/// 裁掉四周的透明留白，图槽高度才等于机身高度。图来自系统，不随安装包打包，社区版同样可用。
@MainActor private enum ThisMac {
    static let artwork: NSImage = {
        let icon = NSImage(named: NSImage.computerName) ?? NSImage()
        let side = 640
        var rect = CGRect(x: 0, y: 0, width: side, height: side)
        guard let source = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return icon }
        context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self), let drawn = context.makeImage() else { return icon }
        // 位图内存按从上到下排列，与 cropping(to:) 的坐标一致。阈值略高于零，忽略机身下方极淡的投影。
        var top = side, bottom = -1, left = side, right = -1
        for y in 0..<side {
            for x in 0..<side where pixels[(y * side + x) * 4 + 3] > 24 {
                top = min(top, y); bottom = max(bottom, y); left = min(left, x); right = max(right, x)
            }
        }
        guard bottom >= top, let trimmed = drawn.cropping(to: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1))
        else { return icon }
        return NSImage(cgImage: trimmed, size: NSSize(width: trimmed.width / 2, height: trimmed.height / 2))
    }()
}
