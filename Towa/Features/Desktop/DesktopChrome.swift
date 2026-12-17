import SwiftUI
import TipKit

/// 只读弹层右上角的关闭按钮。编辑类弹层用「完成」，不用这个。
struct CloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(role: .close, action: action)
    }
}

/// 从右上角算起，记录在可移动范围内的比例，随可见画布一起变化。
nonisolated struct ImmersivePlacement: Equatable {
    private var horizontal: CGFloat = 0
    private var vertical: CGFloat = 0

    func moved(by translation: CGSize, in travel: CGSize) -> Self {
        func fraction(_ current: CGFloat, _ delta: CGFloat, _ length: CGFloat) -> CGFloat {
            guard length > 0 else { return current }
            return min(1, max(0, current + delta / length))
        }
        return Self(horizontal: fraction(horizontal, -translation.width, travel.width),
                    vertical: fraction(vertical, translation.height, travel.height))
    }

    func offset(in travel: CGSize) -> CGSize {
        CGSize(width: -horizontal * max(0, travel.width), height: vertical * max(0, travel.height))
    }
}

/// 按钮可以拖动，位置只在本次沉浸期间有效。手势只挂在按钮上，画布仍接收其他触点。
struct ImmersiveExitButton: View {
    let action: () -> Void
    @State private var dimmed = false
    @State private var placement = ImmersivePlacement()
    @State private var buttonSize = CGSize.zero
    @GestureState private var translation = CGSize.zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let travel = CGSize(width: proxy.size.width - buttonSize.width,
                                height: proxy.size.height - buttonSize.height)
            let current = placement.moved(by: translation, in: travel)
            Button(action: action) {
                Image(systemName: "arrow.down.right.and.arrow.up.left").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Show Controls")
            .accessibilityAction(.escape) { action() }
            .buttonStyle(.glass)
            .opacity(dimmed && translation == .zero ? 0.3 : 1)
            .highPriorityGesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .updating($translation) { value, delta, _ in delta = value.translation }
                .onEnded { value in placement = placement.moved(by: value.translation, in: travel) })
            .padding()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { buttonSize = $0 }
            .offset(current.offset(in: travel))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .task(id: [travel, placement.offset(in: travel)]) {
                dimmed = false
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.4)) { dimmed = true }
            }
        }
    }
}

/// 分辨率、帧率、码率三个选择器。设置页直接放进表单；会话菜单里放进「画质」子菜单。
struct VideoQualityPickers: View {
    @Binding var width: Int
    @Binding var fps: Int
    @Binding var kbps: Int
    @AppStorage("desktop.textPriority") private var textPriority = false

    var body: some View {
        Picker("Resolution", selection: $width) {
            Text("Automatic").tag(0)
            ForEach([1024, 1280, 1440, 1680, 1920], id: \.self) { w in
                Text(verbatim: "\(w) × \(w * 5 / 8)").tag(w)
            }
        }
        Toggle("Prioritize Text Clarity", isOn: $textPriority)
        Picker("Frame Rate", selection: Binding(get: { textPriority ? min(fps, 30) : fps }, set: { fps = $0 })) {
            ForEach(textPriority ? [15, 30] : [15, 30, 60], id: \.self) { n in Text("\(n) fps").tag(n) }
        }
        Picker("Bit Rate", selection: $kbps) {
            ForEach([4, 8, 12, 20, 32], id: \.self) { n in Text("\(n) Mbps").tag(n * 1000) }
        }
    }
}

/// Mac 把这台设备当作扩展显示器时，在「显示器」菜单上提示一次镜像的入口。
struct ExtendedDisplayTip: Tip {
    @Parameter static var extended: Bool = false

    var title: Text { Text("Extended Display") }
    var message: Text? { Text("Your Mac is using this device as a second display. To show your Mac’s main display instead, open this menu and choose How to Mirror Your Mac.") }
    var image: Image? { Image(systemName: "rectangle.on.rectangle") }
    var rules: [Rule] { [#Rule(Self.$extended) { $0 }] }
    var options: [any TipOption] { [MaxDisplayCount(1)] }
}

/// 外接键盘菜单栏的「会话」菜单要用到的会话操作。只在桌面画面就绪时提供。
struct DesktopSessionActions {
    let trackpad: Binding<Bool>
    let immersive: Binding<Bool>
    let canFit: Bool
    let disconnect: () -> Void
    let fit: () -> Void
    let details: () -> Void
}

extension FocusedValues {
    @Entry var desktopSession: DesktopSessionActions?
}

/// iPad 菜单栏的「会话」菜单。不配快捷键：会话中外接键盘的按键全部转发给 Mac。
struct SessionCommands: Commands {
    @FocusedValue(\.desktopSession) private var session

    var body: some Commands {
        CommandMenu("Session") {
            Toggle("Use Trackpad", isOn: session?.trackpad ?? .constant(false))
                .disabled(session == nil)
            if let session, session.immersive.wrappedValue {
                Button("Show Controls") { session.immersive.wrappedValue = false }
            } else {
                Button("Hide Controls") { session?.immersive.wrappedValue = true }
                    .disabled(session == nil)
            }
            Button("Fit Desktop") { session?.fit() }
                .disabled(session?.canFit != true)
            Divider()
            Button("Connection Details") { session?.details() }
                .disabled(session == nil)
            Divider()
            Button("Disconnect") { session?.disconnect() }
                .disabled(session == nil)
        }
    }
}

struct PointerOptions: View {
    @AppStorage("desktop.pointerRate") private var pointerRate = MotionRate.normal
    @AppStorage("desktop.scrollRate") private var scrollRate = MotionRate.normal
    @AppStorage("desktop.naturalScroll") private var natural = true

    var body: some View {
        Picker("Tracking Speed", selection: $pointerRate) { rates }
        Picker("Scrolling Speed", selection: $scrollRate) { rates }
        Toggle("Natural Scrolling", isOn: $natural)
    }

    private var rates: some View {
        ForEach(MotionRate.allCases, id: \.self) { rate in
            Text(Double(rate.rawValue) / 100, format: .percent).tag(rate)
        }
    }
}
