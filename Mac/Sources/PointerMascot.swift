import SwiftUI
#if canImport(MascotKit)
import MascotKit
#endif

/// 光标在页面里走一趟：离开这台 Mac 的图，停几处，再回到图上。只有几何与时间，位置由视图量好传入。
struct PointerTrip: Equatable {
    struct Stop: Equatable {
        var center: CGPoint
        var size: CGFloat
        /// 在这里停留的秒数。
        var stay = 0.0
    }

    struct Step: Equatable {
        var center: CGPoint
        var size: CGFloat
        var moving: Bool
    }

    /// 站在图上与走动时的画布边长，图形约占其中六成。
    static let homeSize: CGFloat = 40
    static let roamSize: CGFloat = 76
    /// 开心的动作播完一遍的时长。
    static let cheer = 2.37

    /// 首尾都是图上的位置。
    private(set) var stops: [Stop]
    /// 每段路最多走多久。
    private var limit = 1.3

    /// 停在顶部那组设备图的两侧和共享卡片的上沿，这几处没有文字和按钮。放不下的略过，都放不下就不走。
    /// 奇偶两趟的路线不同。
    init?(home: CGPoint, picture: CGRect?, card: CGFloat?, page: CGSize, round: Int) {
        let size = Self.roamSize, reach = size * 0.36
        func beside(_ side: CGFloat) -> CGPoint? {
            guard let picture else { return nil }
            return CGPoint(x: (side > 0 ? picture.maxX : picture.minX) + side * size * 0.5, y: picture.midY)
        }
        let perch = card.map { CGPoint(x: page.width - 20 - size * 0.5, y: $0 - size * 0.31) }
        let places = (round.isMultiple(of: 2) ? [beside(1), perch] : [perch, beside(-1)]).compactMap(\.self)
            .filter { $0.x - reach >= 0 && $0.x + reach <= page.width && $0.y - reach >= 0 && $0.y + reach <= page.height }
        guard !places.isEmpty else { return nil }
        let start = Stop(center: home, size: Self.homeSize)
        stops = [start] + places.map { Stop(center: $0, size: size, stay: Self.cheer) } + [start]
    }

    /// 终点。显示器接入或窗口变宽时跟着图走。
    var home: CGPoint {
        get { stops[stops.count - 1].center }
        set { stops[stops.count - 1].center = newValue }
    }

    /// 从途中的位置直接回去。窗口失去焦点或改变大小时使用。
    func returning(at time: Double, to home: CGPoint) -> PointerTrip {
        var trip = self
        let now = step(at: time)
        trip.stops = [Stop(center: now.center, size: now.size), Stop(center: home, size: Self.homeSize)]
        trip.limit = 0.6
        return trip
    }

    var duration: Double {
        zip(stops, stops.dropFirst()).reduce(0) { $0 + $1.0.stay + travel($1.0, $1.1) }
    }

    /// 路远走得久一些，但有上下限。
    private func travel(_ from: Stop, _ to: Stop) -> Double {
        min(limit, max(0.6, hypot(to.center.x - from.center.x, to.center.y - from.center.y) / 230))
    }

    func step(at time: Double) -> Step {
        var left = max(0, time)
        for (index, (from, to)) in zip(stops, stops.dropFirst()).enumerated() {
            if left < from.stay { return Step(center: from.center, size: from.size, moving: false) }
            left -= from.stay
            let travel = travel(from, to)
            if left < travel {
                let x = left / travel, p = x * x * x * (x * (x * 6 - 15) + 10)
                // 走浅弧线，相邻两段向不同的一侧弯。
                let bow = sin(.pi * p) * (index.isMultiple(of: 2) ? -0.14 : 0.14)
                let dx = to.center.x - from.center.x, dy = to.center.y - from.center.y
                return Step(center: CGPoint(x: from.center.x + dx * p - dy * bow, y: from.center.y + dy * p + dx * bow),
                            size: from.size + (to.size - from.size) * p, moving: true)
            }
            left -= travel
        }
        let last = stops[stops.count - 1]
        return Step(center: last.center, size: last.size, moving: false)
    }
}

/// 光标要用到的位置，按页面内容的坐标记录，滚动时不变。
@MainActor @Observable final class PointerStage {
    nonisolated static let space = "page"

    /// 整页内容的大小。
    var page: CGRect?
    /// 这台 Mac 的图上沿留给光标的空位。没有设备在控制这台 Mac 时为空，光标也就不出现。
    var home: CGRect?
    /// 顶部的设备图，包括外接的显示器。
    var picture: CGRect?
    /// 共享卡片的第一行。
    var card: CGRect?
}

private struct PointerPlace: ViewModifier {
    let place: ReferenceWritableKeyPath<PointerStage, CGRect?>
    @Environment(PointerStage.self) private var stage: PointerStage?
    @State private var last: CGRect?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PointerStage.space)) } action: {
                last = $0
                stage?[keyPath: place] = $0
            }
            // 共享一栏换位置时，新的一份可能先记下位置，旧的一份才消失。
            .onDisappear { if stage?[keyPath: place] == last { stage?[keyPath: place] = nil } }
    }
}

extension View {
    func pointerPlace(_ place: ReferenceWritableKeyPath<PointerStage, CGRect?>) -> some View {
        modifier(PointerPlace(place: place))
    }
}

/// 站在这台 Mac 图上的光标。官方版在这里留出空位，由 `PointerMascot` 画；社区版不含品牌角色，用系统指针。
struct PointerMark: View {
    var body: some View {
        #if canImport(MascotKit)
        Color.clear.frame(width: 24, height: 24)
            .pointerPlace(\.home)
        #else
        Image(systemName: "cursorarrow").foregroundStyle(.tint).frame(width: 24, height: 24)
        #endif
    }
}

#if canImport(MascotKit)
/// 品牌光标，覆盖在整页内容上，随页面滚动。有设备开始控制这台 Mac 时打个招呼，在页面里走一圈后回到这台 Mac 的图上；
/// 之后隔一阵再走一趟，点按它会马上出发，指针移到它身上会开心一下。
///
/// 动作之间停在静态姿势，窗口不在前台时完全不动。会话往往持续几个小时，远程设备看到的正是这块屏幕：
/// 一直动会持续占用处理器，也会让本来静止的画面不断有新帧要编码。
struct PointerMascot: View {
    /// 两趟之间静止的秒数。
    private static let interval = 45.0

    /// 改变安排的几件事。任何一项变化都会打断当前的安排。
    private struct Cue: Equatable {
        var active = false
        var hovers = 0
        var taps = 0
    }

    @Environment(PointerStage.self) private var stage
    @State private var trip: (path: PointerTrip, start: Date)?
    @State private var mood = MascotState.greeting
    @State private var awake = false
    @State private var cue = Cue()
    @State private var handled = Cue()
    @State private var round = 0
    @State private var landed: Date?
    @Environment(\.appearsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .pointerPlace(\.page)
            .overlay {
                if let home {
                    TimelineView(.animation(paused: trip == nil)) { timeline in
                        let step = step(at: timeline.date, home: home)
                        MascotView(.towa, state: trip == nil ? mood : step.moving ? .moving : .happy)
                            .frame(width: step.size, height: step.size)
                            .contentShape(.circle.inset(by: step.size * 0.2))
                            .onHover { if $0 { cue.hovers += 1 } }
                            .onTapGesture { cue.taps += 1 }
                            .allowsHitTesting(trip == nil)
                            .position(step.center)
                    }
                    // AppKit 窗口没有场景阶段，由这里告诉角色何时停下。
                    .environment(\.scenePhase, awake ? .active : .inactive)
                    .onChange(of: active, initial: true) { cue.active = active }
                    .onChange(of: stage.page?.size) { headHome() }
                    .task(id: cue) { try? await perform() }
                }
            }
            .accessibilityHidden(true)
    }

    private var home: CGPoint? { stage.home.map { CGPoint(x: $0.midX, y: $0.midY) } }

    private func step(at date: Date, home: CGPoint) -> PointerTrip.Step {
        guard var trip else { return .init(center: home, size: PointerTrip.homeSize, moving: false) }
        trip.path.home = home
        return trip.path.step(at: date.timeIntervalSince(trip.start))
    }

    private func nextTrip() -> PointerTrip? {
        guard let home, let page = stage.page else { return nil }
        return PointerTrip(home: home, picture: stage.picture, card: stage.card.map { $0.minY - 10 },
                           page: page.size, round: round)
    }

    private func perform() async throws {
        let last = handled
        handled = cue
        if trip != nil {
            headHome()
            try await land()
        }
        guard cue.active, !reduceMotion else {
            awake = false
            return
        }
        awake = true
        var departs = true
        if cue.taps != last.taps {
            // 点按后立即出发。
        } else if cue.hovers != last.hovers {
            mood = .happy
            try await pause(PointerTrip.cheer)
            departs = false
        } else if let landed, landed.timeIntervalSinceNow > -Self.interval {
            // 在窗口之间来回切换时不反复出发。
            departs = false
        } else {
            mood = .greeting
            try await pause(1.6)
        }
        while true {
            if departs, let path = nextTrip() {
                round += 1
                trip = (path, .now)
                try await land()
                try await pause(2)
            }
            mood = .idle
            try await pause(4)
            awake = false
            try await pause(Self.interval)
            awake = true
            departs = true
        }
    }

    /// 等这一趟走完。
    private func land() async throws {
        while let trip {
            let left = trip.path.duration + trip.start.timeIntervalSinceNow
            guard left > 0 else { break }
            try await pause(left)
        }
        mood = .greeting
        trip = nil
        landed = .now
    }

    private func headHome() {
        guard let trip, let home else { return }
        self.trip = (trip.path.returning(at: Date.now.timeIntervalSince(trip.start), to: home), .now)
    }

    private func pause(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }
}
#endif
