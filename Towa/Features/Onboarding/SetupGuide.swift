import SwiftUI

/// 首次启动的引导，也是主页找不到 Mac 时的设置指南。正文是三步：装 Mac 端、在 Mac 上授权、连接并配对；
/// 权限细节、配对码来源和找不到 Mac 时的排查按需展开。
/// 系统权限框不在本页出现时弹出：首次启动时用户点「继续」后才开始搜索设备。
struct SetupGuide: View {
    /// 首次启动：整页呈现，底部一颗「继续」。从主页打开：作为 sheet，右上角关闭。
    let firstRun: Bool
    let done: () -> Void
    private let content: SetupGuideContent
    @State private var showsRecovery: Bool
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.openURL) private var openURL

    init(firstRun: Bool, done: @escaping () -> Void) {
        self.firstRun = firstRun
        self.done = done
        let content = SetupGuideContent(firstRun: firstRun, download: ProductCapabilities.macDownloadURL)
        self.content = content
        _showsRecovery = State(initialValue: content.expandsRecovery)
    }

    /// 横屏手机的高度只够放正文，装饰图标让位。
    private var compact: Bool { verticalSize == .compact }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    ForEach(content.steps) { step in row(step) }
                    Divider()
                    DisclosureGroup(isExpanded: $showsRecovery) {
                        VStack(alignment: .leading, spacing: 12) {
                            points(content.recovery.points)
                            if content.offersDeviceSettings {
                                Button("Open Settings") {
                                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                                }
                                .font(.subheadline)
                            }
                        }
                        .padding(.top, 12)
                    } label: {
                        Text(content.recovery.title)
                            .font(.headline)
                            .foregroundStyle(Color.primary)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: 560, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .safeAreaBar(edge: .bottom) {
                if firstRun {
                    Button(action: done) {
                        Text("Continue").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .frame(maxWidth: 480)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 12)
                }
            }
            .toolbar {
                if !firstRun {
                    ToolbarItem(placement: .topBarTrailing) { CloseButton(action: done) }
                }
            }
        }
        .interactiveDismissDisabled(firstRun)
    }

    private var header: some View {
        VStack(spacing: 12) {
            if !compact {
                Image(systemName: "macbook.and.iphone")
                    .font(.system(size: 56, weight: .light))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
            }
            (firstRun ? Text("Welcome to Towa") : Text("Set Up Your Mac"))
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text("See and control your Mac from this device over your local network. No account is needed.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, compact ? 8 : firstRun ? 40 : 12)
    }

    /// 序号与正文并排；辅助功能字号下序号移到正文上方，把整行宽度留给文字。
    private func row(_ step: SetupGuideContent.Step) -> some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        return layout {
            Image(systemName: "\(step.id).circle.fill")
                .font(.title)
                .foregroundStyle(.tint)
                .accessibilityLabel(Text("Step \(step.id)"))
                .accessibilityRemoveTraits(.isImage)
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(step.title).font(.headline)
                    Text(step.summary).font(.subheadline).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                if let url = step.download {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) { downloadActions(url) }.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 4) { downloadActions(url) }
                    }
                    .font(.subheadline)
                }
                if let more = step.more {
                    DisclosureGroup {
                        points(more.points).padding(.top, 8)
                    } label: {
                        Text(more.title).font(.subheadline).multilineTextAlignment(.leading)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func downloadActions(_ url: URL) -> some View {
        Link("Get Towa for Mac", destination: url)
            .frame(minHeight: 44)
        ShareLink(item: url) {
            Label("Share Download Link", systemImage: "square.and.arrow.up")
                .frame(minHeight: 44)
        }
    }

    private func points(_ items: [LocalizedStringResource]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: "•").accessibilityHidden(true)
                    Text(item)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview("First Run") {
    SetupGuide(firstRun: true) {}
}

#Preview("Help") {
    SetupGuide(firstRun: false) {}
}
