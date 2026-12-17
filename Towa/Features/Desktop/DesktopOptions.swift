import SwiftUI

nonisolated struct DesktopResolution: Equatable, Sendable {
    let width: Int
    let height: Int
    let scale: Int

    // 固定档沿用既有的像素尺寸。自动档按实际画布比例请求 Retina 逻辑尺寸。
    static func resolve(width: Int, available: CGSize, phone: Bool = true) -> Self? {
        if width > 0 { return Self(width: width, height: width * 5 / 8, scale: 1) }
        guard available.width > 0, available.height > 0 else { return nil }
        let short = min(available.width, available.height)
        let long = max(available.width, available.height)
        let factor: CGFloat
        if phone && short < 600 {
            // 手机自动分辨率以 600 × 800 pt 为下限，放大 7/6，长边最多 1548 pt。
            factor = min(1548 / long, max(600 / short, 800 / long) * 7 / 6)
        } else {
            factor = min(1920 / long, max(1, 700 / short))
        }
        func even(_ length: CGFloat) -> Int { max(2, Int((length * factor).rounded()) & ~1) }
        return Self(width: even(available.width), height: even(available.height), scale: 2)
    }

    func resize(from previous: Self, mode: DisplayMode) -> DesktopInput? {
        guard self != previous, mode != .mirrored else { return nil }
        return DesktopInput(t: "canvas", w: width, h: height, scale: scale, hz: 60)
    }
}

// 只接受 UIWindow 的真实边界。键盘、候选词和草稿改变的是本地视口。
nonisolated struct DesktopWindowGeometry: Equatable {
    let size: CGSize
    let insets: UIEdgeInsets
    var compactHeight: Bool?

    static func railWidth(_ left: CGFloat, _ right: CGFloat) -> CGFloat {
        max(56, left, right)
    }

    func resolution(width: Int, phone: Bool) -> DesktopResolution? {
        guard size.width > 0, size.height > 0 else { return nil }
        let reference: CGSize
        if compactHeight ?? (phone && size.width > size.height) {
            let rail = Self.railWidth(insets.left, insets.right)
            reference = CGSize(width: size.width - rail * 2, height: size.height)
        } else {
            // 系统工具栏浮在画布上。仅预留单行输入区，键盘和沉浸模式沿用同一比例。
            let controls: CGFloat = 100
            reference = CGSize(width: size.width - insets.left - insets.right,
                               height: size.height - insets.top - insets.bottom - controls)
        }
        return DesktopResolution.resolve(width: width, available: reference, phone: phone)
    }
}

nonisolated struct StreamOptions: Sendable {
    let resolution: DesktopResolution
    var fps = 30
    var kbps = 12000
    var device: String?
    var textPriority = false
    var layoutID: String?

    func packets(version: Int = DesktopVersions.supported.maximum) throws -> [Data] {
        let hello = DesktopInput(t: "hello", kind: "physicalDisplays", msg: device, w: resolution.width, h: resolution.height,
                                 scale: resolution.scale, hz: 60, fps: fps, kbps: kbps, v: version, textPriority: textPriority ? true : nil, usageSubtitle: true, layoutID: layoutID)
        return [try hello.packet()]
    }
}

nonisolated enum WindowFitMode: Equatable {
    case selected, follow

    static func resolve(phone: Bool, automatic: Bool?, width: Int, manual: Bool,
                        capabilities: Set<String>) -> Self? {
        guard capabilities.contains("fitWindow"), !capabilities.contains("viewOnly") else { return nil }
        if manual { return .selected }
        return (automatic ?? phone) && width == 0 && capabilities.contains("followWindow") ? .follow : nil
    }

    func event(for size: DesktopResolution, scale: WindowContentScale = .standard) -> DesktopInput {
        DesktopInput(t: "fitWindow", kind: self == .follow ? "follow" : nil,
                     down: true, w: size.width, h: size.height, windowScale: scale == .standard ? nil : scale.rawValue)
    }
}
