import SceneKit
import SwiftUI

nonisolated enum MacShape: Equatable {
    case book, largeBook, air, largeAir, mini, studio, tower, imac, unknown

    var filename: String? {
        switch self {
        case .book: "macbook_pro_m3_pro_14_space_black.usdz"
        case .largeBook: "macbook_pro_m3_pro_16_space_black.usdz"
        case .air: "macbook-air-13in-silver.usdz"
        case .largeAir: "macbook-air-15in-silver.usdz"
        case .mini: "mac-mini-silver.usdz"
        case .studio: "mac-studio-studio.usdz"
        case .imac: "imac-with-accessories-blue.usdz"
        case .tower, .unknown: nil
        }
    }

    var symbol: String {
        switch self {
        case .book, .largeBook, .air, .largeAir: "laptopcomputer"
        case .mini: "macmini"
        case .studio: "macstudio"
        case .tower: "macpro.gen3"
        case .unknown, .imac: "desktopcomputer"
        }
    }

    static func resolve(_ model: String, host: String) -> Self {
        for value in [model, host] {
            let name = value.lowercased().filter { !$0.isWhitespace }
            if name.contains("macbookair") {
                return name.contains("15-inch") || name.contains("15英寸") ? .largeAir : .air
            }
            if name.contains("macbook") { return name.contains("16-inch") || name.contains("16英寸") ? .largeBook : .book }
            if name.contains("macmini") { return .mini }
            if name.contains("macstudio") { return .studio }
            if name.contains("imac") { return .imac }
            if name.contains("macpro") { return .tower }
        }
        return .unknown
    }

    /// 界面上显示的机型家族。Mac 广播的是完整产品名（如 MacBook Pro (16-inch, 2021)），括号里的尺寸和年份
    /// 是未本地化的英文，只用于选图，不显示。
    static func family(_ model: String) -> String {
        model.prefix { $0 != "(" && $0 != "（" }.trimmingCharacters(in: .whitespaces)
    }
}

nonisolated enum MacDiscovery {
    static func ordered(_ hosts: [String], last: String) -> [String] {
        hosts.filter { $0 == last } + hosts.filter { $0 != last }
    }

    /// 主页的两组设备。「我的 Mac」是已配对的，在线与否都列出；「其他 Mac」是此网络上尚未配对的。
    struct Sections: Equatable {
        struct Mine: Equatable, Identifiable {
            let host: String
            let online: Bool
            var id: String { host }
        }
        let mine: [Mine]
        let others: [String]
        var isEmpty: Bool { mine.isEmpty && others.isEmpty }
    }

    /// `paired` 按最近会话排好序传入。最近用过的那台排最前，其次在线的，最后离线的；隐藏的两组都不出现。
    static func sections(paired: [String], online: [String], hidden: [String], last: String) -> Sections {
        let shown = paired.filter { !hidden.contains($0) }
        let mine = shown.map { Sections.Mine(host: $0, online: online.contains($0)) }
        let sorted = mine.filter { $0.host == last } + mine.filter { $0.host != last && $0.online }
            + mine.filter { $0.host != last && !$0.online }
        return Sections(mine: sorted, others: online.filter { !paired.contains($0) && !hidden.contains($0) })
    }

    /// 配对码输入：只留 ASCII 数字，最多六位。
    static func pairingCode(_ typed: String) -> String {
        String(typed.filter { $0.isASCII && $0.isNumber }.prefix(6))
    }

    /// 面板（窄屏的 sheet、宽屏的详情栏）展示哪台 Mac：连接流程中的那台优先，否则是邀请或「查看 Mac」选中的那台。
    static func panel(linking: Bool, current: String?, invited: String?) -> String? {
        linking ? current : invited
    }

    static func invitation(_ hosts: [String], last: String, presented: Bool) -> String? {
        guard !presented, last.isEmpty, hosts.count == 1 else { return nil }
        return hosts.first
    }
}

/// 产品图的取景。展示页给模型四周留白；列表图槽把相机收紧到模型的投影外框，模型才撑得满几十个像素的槽位。
nonisolated enum MacFraming {
    /// 模型静止时绕竖轴的朝向（弧度）。
    static let rest: Float = -0.26
    /// 展示页正交相机的半高；模型最长边缩放到 3.55，四周留白。
    static let showcase: Double = 4.15

    /// 图槽用的正交相机半高。`half` 是模型外框的半边长，`right`、`up` 是相机平面的两条轴，`aspect` 是槽位宽高比。
    static func slot(half: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>, aspect: Float) -> Double {
        let turn = simd_quatf(angle: rest, axis: SIMD3(0, 1, 0))
        let axes = [SIMD3<Float>(half.x, 0, 0), SIMD3(0, half.y, 0), SIMD3(0, 0, half.z)].map { turn.act($0) }
        let width = axes.reduce(0) { $0 + abs(simd_dot($1, right)) }
        let height = axes.reduce(0) { $0 + abs(simd_dot($1, up)) }
        return Double(max(height, width / aspect)) * 1.02
    }
}

/// 局域网里发现的 Mac 的机型文字（来自 Bonjour），按设备名索引。设备列表写入，设置里的「已配对的 Mac」读取。
@MainActor @Observable final class MacCatalog {
    var models: [String: String] = [:]
}

// Apple 原始资产由自用设备本地提供，不随源码或安装包分发。
enum AppleModelStore {
    private static let cache: NSCache<NSString, SCNNode> = {
        let result = NSCache<NSString, SCNNode>()
        result.countLimit = 3
        return result
    }()

    /// 模型是可选的本地资源，多数安装里没有。SceneKit 读不存在的文件不报错，只给出一个空场景，
    /// 画出来是全透明的图，会盖掉系统图标（#3）。文件不在、或解码后没有任何可见内容，都返回 nil。
    /// 文件检查和解码一起在后台执行，列表滚动时不占主线程。
    @concurrent private static func decode(_ url: URL) async throws -> sending SCNNode? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let scene = try SCNScene(url: url, options: nil)
        let group = SCNNode()
        for child in scene.rootNode.childNodes { group.addChildNode(child) }
        let bounds = group.boundingBox
        guard SIMD3<Float>(bounds.min) != SIMD3<Float>(bounds.max) else { return nil }
        return group
    }

    static func load(_ shape: MacShape, directory: URL = URL.applicationSupportDirectory.appending(path: "AppleModels")) async throws -> SCNNode? {
        guard let file = shape.filename else { return nil }
        let url = directory.appending(path: file)
        let key = url.path as NSString
        if let cached = cache.object(forKey: key) { return cached.clone() }
        // 没有可用模型时不进缓存，调用方继续显示系统图标。
        guard let root = try await decode(url) else { return nil }
        try Task.checkCancellation()
        cache.setObject(root, forKey: key)
        return root.clone()
    }
}

struct MacArtwork: View {
    let host: String
    let model: String
    let animated: Bool
    var lit = false
    /// 列表行图槽（IS-C31 设备行）：产品图按比例撑满槽位，不画地面阴影。
    var slot = false
    @State private var asset: SCNNode?
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let shape = MacShape.resolve(model, host: host)
        GeometryReader { area in
            let height = slot ? area.size.height : min(area.size.height, area.size.width / 1.15)
            ZStack {
                if let asset {
                    if !slot {
                        Ellipse().fill(.black.opacity(0.16))
                            .frame(width: height * 0.85, height: height * 0.05)
                            .blur(radius: height * 0.035).offset(y: height * 0.36)
                    }
                    if slot {
                        ProductStill(shape: shape, asset: asset, size: area.size)
                            .id(ObjectIdentifier(asset))
                    } else {
                        ProductScene(shape: shape, asset: asset, motion: animated && !reduce && phase == .active, lit: lit)
                            .id(ObjectIdentifier(asset))
                            .allowsHitTesting(false)
                    }
                } else if slot {
                    Image(systemName: shape.symbol)
                        .resizable()
                        .scaledToFit()
                        .fontWeight(.light)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: shape.symbol)
                        .font(.system(size: height * 0.45, weight: .light))
                        .foregroundStyle(.secondary)
                }
            }
            .task(id: shape) {
                asset = nil
                do {
                    let node = try await AppleModelStore.load(shape)
                    try Task.checkCancellation()
                    asset = node
                    #if DEBUG
                    if node != nil { LinkTrace.shared.record("Apple USDZ loaded \(shape)") }
                    #endif
                } catch {
                    #if DEBUG
                    if !Task.isCancelled { LinkTrace.shared.record("Apple USDZ unavailable \(shape)") }
                    #endif
                }
            }
            .frame(width: area.size.width, height: height)
            .position(x: area.size.width / 2, y: area.size.height / 2)
        }.accessibilityHidden(true)
    }
}

private struct ProductStill: View {
    let shape: MacShape
    let asset: SCNNode
    let size: CGSize
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image { Image(uiImage: image) }
        }
        .task(id: [size.width, size.height, scale]) {
            image = ProductScene.still(shape: shape, asset: asset, size: size, scale: scale)
        }
    }
}

struct ProductScene: UIViewRepresentable {
    let shape: MacShape
    let asset: SCNNode
    let motion: Bool
    let lit: Bool

    private static let rest = MacFraming.rest

    private static func fitted(_ body: SCNNode, camera: SCNNode, aspect: Float) -> Double {
        let bounds = body.boundingBox
        let half = (SIMD3<Float>(bounds.max) - SIMD3<Float>(bounds.min)) / 2 * body.simdScale
        return MacFraming.slot(half: half, right: camera.simdWorldRight, up: camera.simdWorldUp, aspect: aspect)
    }

    /// 列表行图槽用的静态图：相机收紧到模型的投影外框，按三倍像素渲染后缩回槽位大小。
    /// 槽位只有几十个像素高，实时视图的 4× 多重采样压不住模型细节的锯齿。
    static func still(shape: MacShape, asset: SCNNode, size: CGSize, scale: CGFloat) -> UIImage? {
        guard size.width > 0, size.height > 0 else { return nil }
        let (scene, camera) = stage(shape: shape, asset: asset, slot: Float(size.width / size.height))
        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        let pixels = CGSize(width: size.width * scale * 3, height: size.height * scale * 3)
        let raw = renderer.snapshot(atTime: 0, with: pixels, antialiasingMode: .multisampling4X)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.interpolationQuality = .high
            raw.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.antialiasingMode = .multisampling4X
        view.preferredFramesPerSecond = 30
        let (scene, camera) = Self.stage(shape: shape, asset: asset)
        view.scene = scene
        view.pointOfView = camera
        return view
    }

    /// `slot` 传入槽位宽高比时，相机收紧到模型的投影外框；不传则保留展示页的留白。
    static func stage(shape: MacShape, asset: SCNNode, slot: Float? = nil) -> (SCNScene, SCNNode) {
        let scene = SCNScene()
        let body = SCNNode()
        body.name = "body"
        scene.rootNode.addChildNode(body)
        body.addChildNode(asset)
        let bounds = body.boundingBox
        let lo = SIMD3<Float>(bounds.min)
        let hi = SIMD3<Float>(bounds.max)
        let span = hi - lo
        body.pivot = SCNMatrix4MakeTranslation(
            (lo.x + hi.x) / 2, (lo.y + hi.y) / 2, (lo.z + hi.z) / 2)
        let scale = 3.55 / max(span.x, span.y, span.z)
        body.simdScale = SIMD3(repeating: scale)
        body.eulerAngles.y = Self.rest
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = MacFraming.showcase
        camera.position = SCNVector3(0,shape == .mini || shape == .studio ? 5 : 2.8,10)
        camera.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(camera)
        if let slot { camera.camera?.orthographicScale = fitted(body, camera: camera, aspect: slot) }
        for (kind, intensity, x) in [(SCNLight.LightType.ambient, 520, 0),(.directional, 870, -4),(.directional, 340, 5)] {
            let light = SCNNode()
            light.light = SCNLight()
            light.light?.type = kind
            light.light?.intensity = CGFloat(intensity)
            light.position = SCNVector3(Float(x),5,5)
            light.look(at: SCNVector3Zero)
            scene.rootNode.addChildNode(light)
        }
        return (scene, camera)
    }

    func updateUIView(_ view: SCNView, context: Context) {
        guard let body = view.scene?.rootNode.childNode(withName: "body", recursively: false) else { return }
        view.pointOfView?.camera?.exposureOffset = lit ? 0.35 : 0
        if motion && body.action(forKey: "turn") == nil {
            let swing = SCNAction.rotateBy(x: 0, y: 0.49, z: 0, duration: 3.6)
            swing.timingMode = .easeInEaseOut
            body.runAction(.repeatForever(.sequence([swing,swing.reversed()])), forKey: "turn")
        } else if !motion {
            body.removeAllActions()
            body.eulerAngles.y = Self.rest
        }
        view.isPlaying = motion
        view.setNeedsDisplay()
    }
}
