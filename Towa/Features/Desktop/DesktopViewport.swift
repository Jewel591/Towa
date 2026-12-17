import Foundation
import CoreGraphics

nonisolated struct ReturnSession {
    let host: String
    let left: ContinuousClock.Instant
    let viewport: DesktopViewport

    enum Action: Equatable { case reuse, reconnect, close }

    func action(at now: ContinuousClock.Instant, seconds: Int, live: Bool) -> Action {
        guard canResume(at: now, seconds: seconds) else { return .close }
        return live && now - left < ViewerPause.limit ? .reuse : .reconnect
    }

    func canResume(at now: ContinuousClock.Instant, seconds: Int = 120) -> Bool {
        seconds > 0 && now - left < .seconds(seconds)
    }
}

// 中心点使用远程桌面坐标。旋转屏幕或弹出键盘时保持阅读位置。
nonisolated struct DesktopViewport {
    private(set) var zoom: CGFloat = 1
    private(set) var center = CGPoint(x: 0.5, y: 0.5)

    private(set) var region: CGRect?

    mutating func focus(_ rect: CGRect?) {
        region = rect
        zoom = 1
        center = CGPoint(x: rect?.midX ?? 0.5, y: rect?.midY ?? 0.5)
    }

    var resumable: Self { region == nil ? self : Self() }

    func frame(in bounds: CGRect, aspect: CGFloat) -> CGRect {
        guard bounds.width > 0, bounds.height > 0, aspect > 0 else { return .zero }
        let width = min(bounds.width / (region?.width ?? 1), bounds.height * aspect / (region?.height ?? 1)) * zoom
        let height = width / aspect
        func origin(_ focus: CGFloat, _ length: CGFloat, _ available: CGFloat) -> CGFloat {
            if region != nil && zoom == 1 { return available / 2 - focus * length }
            if length <= available { return (available - length) / 2 }
            return min(0, max(available - length, available / 2 - focus * length))
        }
        return CGRect(x: bounds.minX + origin(center.x, width, bounds.width),
                      y: bounds.minY + origin(center.y, height, bounds.height),
                      width: width, height: height)
    }

    func remote(_ point: CGPoint, in bounds: CGRect, aspect: CGFloat, clamp: Bool = false) -> CGPoint? {
        let rect = frame(in: bounds, aspect: aspect)
        guard !rect.isEmpty, clamp || rect.contains(point) else { return nil }
        return DesktopInput.normalized(CGPoint(x: point.x - rect.minX, y: point.y - rect.minY), in: rect.size)
    }

    mutating func transform(from start: CGPoint, to end: CGPoint, factor: CGFloat,
                            in bounds: CGRect, aspect: CGFloat) {
        guard let anchor = remote(start, in: bounds, aspect: aspect, clamp: true) else { return }
        zoom = max(1, min(6, zoom * factor))
        if zoom == 1 { focus(region); return }
        let size = frame(in: bounds, aspect: aspect).size
        center = CGPoint(x: anchor.x + (bounds.midX - end.x) / size.width,
                         y: anchor.y + (bounds.midY - end.y) / size.height)
        let rect = frame(in: bounds, aspect: aspect)
        center = CGPoint(x: (bounds.midX - rect.minX) / size.width,
                         y: (bounds.midY - rect.minY) / size.height)
    }
}

nonisolated extension DesktopViewport {
    func pointer(from origin: CGPoint, delta: CGPoint, in bounds: CGRect, aspect: CGFloat) -> CGPoint {
        let size = frame(in: bounds, aspect: aspect).size
        guard size.width > 0, size.height > 0 else { return origin }
        return CGPoint(x: max(0, min(1, origin.x + delta.x / size.width)),
                       y: max(0, min(1, origin.y + delta.y / size.height)))
    }

    mutating func reveal(_ p: CGPoint, in bounds: CGRect, aspect: CGFloat) {
        guard zoom > 1 else { return }
        let rect = frame(in: bounds, aspect: aspect)
        let x = rect.minX + p.x * rect.width
        let y = rect.minY + p.y * rect.height
        let safe = bounds.insetBy(dx: min(24, bounds.width / 4), dy: min(24, bounds.height / 4))
        let dx = max(safe.minX, min(safe.maxX, x)) - x
        let dy = max(safe.minY, min(safe.maxY, y)) - y
        guard dx != 0 || dy != 0 else { return }
        let mid = CGPoint(x: bounds.midX, y: bounds.midY)
        transform(from: mid, to: CGPoint(x: mid.x + dx, y: mid.y + dy), factor: 1, in: bounds, aspect: aspect)
    }
}

nonisolated enum MotionRate: Int, CaseIterable {
    case slow = 50, precise = 75, normal = 100, quick = 150, fast = 200
}

nonisolated struct PointerMotion {
    var pointerRate = MotionRate.normal
    var scrollRate = MotionRate.normal
    var natural = true

    func pointer(_ delta: CGPoint) -> CGPoint { scaled(delta, by: pointerRate) }
    func scroll(_ delta: CGPoint) -> CGPoint { scaled(delta, by: scrollRate, inverted: !natural) }

    private func scaled(_ delta: CGPoint, by rate: MotionRate, inverted: Bool = false) -> CGPoint {
        let multiplier = CGFloat(rate.rawValue) / (inverted ? -100 : 100)
        return CGPoint(x: delta.x * multiplier, y: delta.y * multiplier)
    }
}
