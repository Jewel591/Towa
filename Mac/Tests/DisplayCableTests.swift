import Foundation
import Testing

// #60 悬停在显示器连线上时显示的线路。数据取自 MacBook Pro 接 Studio Display 时系统登记的内容。
@Suite struct DisplayCableTests {
    private let studio = DisplayCable.Identity(vendor: 1552, model: 44602, serial: 2_779_874_562)
    private let edid = Data([0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0x06, 0x10, 0x3A, 0xAE, 0x02, 0x85, 0xB1, 0xA5, 0x07, 0x20])

    private func transport(_ port: String, _ changes: [String: Any] = [:]) -> [String: Any] {
        ["Active": true, "Tunneled": false, "ParentBuiltInPortNumber": 1, "ParentBuiltInPortTypeDescription": port,
         "LaneCount": 4, "NominalSignalingFrequenciesHz": [5_400_000_000], "EDID": edid].merging(changes) { $1 }
    }

    private func port(_ socket: String, speed: Int, width: Int) -> [String: Any] {
        ["Socket ID": socket, "Current Link Speed": speed, "Current Link Width": width]
    }

    @Test func identityComesFromTheDisplayItself() {
        #expect(DisplayCable.Identity(edid: edid) == studio)
        #expect(DisplayCable.Identity(edid: edid.prefix(12)) == nil)
    }

    // 经雷雳传送时写雷雳端口的速率，不写其中视频通道的速率；另一个插孔上的 Mac 不影响结果。
    @Test func thunderboltUsesTheSpeedOfItsOwnSocket() {
        let ports = [port("2", speed: 8, width: 2), port("1", speed: 4, width: 2), port("1", speed: 4, width: 2), ["Description": "PCIe Adapter"]]
        let cable = DisplayCable.find(studio, transports: [transport("USB-C", ["Tunneled": true])], ports: ports)
        #expect(cable == DisplayCable(kind: .thunderbolt, megabits: 40_000))
        #expect(cable?.speed(locale: Locale(identifier: "en_US")) == "40 Gb/s")
        #expect(DisplayCable.find(studio, transports: [transport("USB-C", ["Tunneled": true, "ParentBuiltInPortNumber": 2])], ports: ports)?.megabits == 20_000)
        #expect(DisplayCable.find(studio, transports: [transport("USB-C", ["Tunneled": true])], ports: []) == DisplayCable(kind: .thunderbolt))
    }

    @Test func otherCablesAreNamedByTheirConnector() {
        #expect(DisplayCable.find(studio, transports: [transport("USB-C")], ports: []) == DisplayCable(kind: .usbC, megabits: 21_600))
        // HDMI 登记的是芯片内部通道的速率。
        #expect(DisplayCable.find(studio, transports: [transport("HDMI")], ports: []) == DisplayCable(kind: .hdmi))
    }

    @Test func onlyAnUnambiguousActiveLinkIsReported() {
        #expect(DisplayCable.find(studio, transports: [transport("USB-C", ["Active": false])], ports: []) == nil)
        #expect(DisplayCable.find(.init(vendor: 1, model: 2, serial: 3), transports: [transport("USB-C")], ports: []) == nil)
        #expect(DisplayCable.find(studio, transports: [transport("USB-C"), transport("HDMI")], ports: []) == nil)
        #expect(DisplayCable.find(studio, transports: [transport("HDMI"), transport("HDMI")], ports: []) == DisplayCable(kind: .hdmi))
    }

    @MainActor @Test func screenFactsLeaveOutWhatIsUnknown() {
        let english = Locale(identifier: "en_US")
        var screen = HostPanelModel.Screen(id: 1, name: "Studio Display", builtIn: false)
        #expect(screen.resolution == nil && screen.refreshRate(locale: english) == nil)
        screen.size = CGSize(width: 2560, height: 1440)
        screen.rate = 60
        #expect(screen.resolution == "2560 × 1440" && screen.refreshRate(locale: english) == "60 Hz")
        screen.rate = 59.94
        #expect(screen.refreshRate(locale: english) == "59.94 Hz")
    }
}
