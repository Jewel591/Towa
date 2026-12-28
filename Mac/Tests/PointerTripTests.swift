import CoreGraphics
import Testing

/// 主窗口里光标的走动（#60）。只测路线与时间，观感由人验收。
@Suite struct PointerTripTests {
    private let home = CGPoint(x: 295, y: 43)
    private let page = CGSize(width: 460, height: 540)
    private let picture = CGRect(x: 84, y: 16, width: 263, height: 100)

    /// 路程按时间逐段相减得出，终点允许有浮点误差。
    private func near(_ a: CGPoint, _ b: CGPoint) -> Bool { hypot(a.x - b.x, a.y - b.y) < 0.001 }

    private func trip(_ round: Int, page: CGSize? = nil) -> PointerTrip? {
        PointerTrip(home: home, picture: picture, card: 230, page: page ?? self.page, round: round)
    }

    @Test func leavesThePictureAndReturnsToExactlyWhereItWas() throws {
        for round in 0...1 {
            let trip = try #require(trip(round))
            let ends = [trip.step(at: 0), trip.step(at: trip.duration), trip.step(at: trip.duration + 60)]
            for end in ends {
                #expect(near(end.center, home) && abs(end.size - PointerTrip.homeSize) < 0.001)
            }
            #expect(ends[0].moving && !ends[2].moving)
        }
    }

    @Test func movesWithoutJumpsAndStaysInsideTheWindow() throws {
        for round in 0...1 {
            let trip = try #require(trip(round))
            var last = trip.step(at: 0)
            for frame in 1...Int(trip.duration * 60) {
                let step = trip.step(at: Double(frame) / 60)
                #expect(hypot(step.center.x - last.center.x, step.center.y - last.center.y) < 12)
                let reach = step.size * 0.31
                #expect(step.center.x - reach >= 0 && step.center.x + reach <= page.width)
                #expect(step.center.y - reach >= 0 && step.center.y + reach <= page.height)
                last = step
            }
        }
    }

    /// 停留的位置不压在设备图和卡片上，两趟的路线不同。
    @Test func restsBesideThePictureAndOnTheCard() throws {
        let stops = try (0...1).map { try #require(trip($0)).stops.dropFirst().dropLast() }
        #expect(stops[0].map(\.center) != stops[1].map(\.center))
        for stop in stops.joined() {
            let shape = CGRect(x: stop.center.x, y: stop.center.y, width: 0, height: 0).insetBy(dx: -stop.size * 0.31, dy: -stop.size * 0.31)
            #expect(!shape.intersects(picture))
            #expect(shape.maxY <= 230.5)
            #expect(!shape.contains(home))
        }
    }

    @Test func skipsPlacesThatDoNotFit() {
        #expect(trip(0, page: CGSize(width: 330, height: 540))?.stops.count == 3)
        #expect(PointerTrip(home: home, picture: nil, card: nil, page: page, round: 0) == nil)
    }

    /// 窗口失去焦点时从当前位置直接回去，不跳动，也不耽搁。
    @Test func returnsFromWhereverItIs() throws {
        let trip = try #require(trip(0))
        for time in [0.4, 1.5, trip.duration - 0.2] {
            let back = trip.returning(at: time, to: home)
            #expect(near(back.step(at: 0).center, trip.step(at: time).center))
            #expect(back.duration <= 0.6)
            #expect(near(back.step(at: back.duration).center, home))
        }
    }

    /// 显示器接入或窗口变宽时终点跟着变，途中不跳。
    @Test func followsThePictureWhileAway() throws {
        var trip = try #require(trip(0))
        let moved = CGPoint(x: home.x + 40, y: home.y)
        trip.home = moved
        #expect(near(trip.step(at: trip.duration).center, moved))
        #expect(near(trip.step(at: 0).center, home))
    }
}
