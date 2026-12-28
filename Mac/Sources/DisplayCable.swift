import CoreGraphics
import Foundation
import IOKit

/// 显示器接到这台 Mac 的线路。速率是协商的上限，不是画面实际占用的带宽。
struct DisplayCable: Equatable, Sendable {
    enum Kind: Sendable { case thunderbolt, usbC, hdmi }
    let kind: Kind
    var megabits: Double?

    func speed(locale: Locale = .current) -> String? {
        DesktopLink(kind: .other, megabits: megabits).speed(locale: locale)
    }

    /// 显示器自报的身份，与 CoreGraphics 给出的一致。
    struct Identity: Equatable, Sendable {
        let vendor, model, serial: UInt32

        init(vendor: UInt32, model: UInt32, serial: UInt32) {
            (self.vendor, self.model, self.serial) = (vendor, model, serial)
        }

        init(display: CGDirectDisplayID) {
            self.init(vendor: CGDisplayVendorNumber(display), model: CGDisplayModelNumber(display), serial: CGDisplaySerialNumber(display))
        }

        init?(edid: Data) {
            guard edid.count >= 16 else { return nil }
            let bytes = edid.prefix(16).map(UInt32.init)
            self.init(vendor: bytes[8] << 8 | bytes[9], model: bytes[11] << 8 | bytes[10],
                      serial: bytes[15] << 24 | bytes[14] << 16 | bytes[13] << 8 | bytes[12])
        }
    }

    /// 从系统登记的视频通道与雷雳端口中找出一块显示器的线路。两台同款显示器分不清且线路不同时返回空。
    static func find(_ display: Identity, transports: [[String: Any]], ports: [[String: Any]]) -> Self? {
        let found = transports.filter {
            $0["Active"] as? Bool == true && ($0["EDID"] as? Data).flatMap(Identity.init(edid:)) == display
        }.map { cable($0, ports: ports) }
        guard let first = found.first, found.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    private static func cable(_ transport: [String: Any], ports: [[String: Any]]) -> Self? {
        // 画面经雷雳传送时，视频通道的速率不是这条线的速率，改读同一个插孔的雷雳端口。
        if transport["Tunneled"] as? Bool == true {
            let socket = (transport["ParentBuiltInPortNumber"] as? Int).map(String.init)
            return Self(kind: .thunderbolt, megabits: ports.filter { $0["Socket ID"] as? String == socket }.compactMap(thunderbolt).max())
        }
        // HDMI 读到的是芯片内部的通道，不写速率。
        if transport["ParentBuiltInPortTypeDescription"] as? String == "HDMI" { return Self(kind: .hdmi) }
        guard transport["ParentBuiltInPortTypeDescription"] as? String == "USB-C" else { return nil }
        guard let lanes = transport["LaneCount"] as? Int, lanes > 0,
              let signal = (transport["NominalSignalingFrequenciesHz"] as? [Int])?.first else { return Self(kind: .usbC) }
        return Self(kind: .usbC, megabits: Double(lanes * signal) / 1_000_000)
    }

    /// 雷雳端口登记的是每条通道的代号与通道数，取值见 USB4 规范。
    private static func thunderbolt(_ port: [String: Any]) -> Double? {
        guard let speed = port["Current Link Speed"] as? Int, let width = port["Current Link Width"] as? Int,
              let lane = [8: 10_000.0, 4: 20_000, 2: 40_000][speed], let lanes = [1: 1.0, 2: 2, 4: 3, 8: 1][width] else { return nil }
        return lane * lanes
    }

    @concurrent static func current(_ displays: [UInt32]) async -> [UInt32: Self] {
        let transports = services("IOPortTransportStateDisplayPort"), ports = services("IOThunderboltPort")
        return displays.reduce(into: [:]) { $0[$1] = find(Identity(display: $1), transports: transports, ports: ports) }
    }

    private static func services(_ name: String) -> [[String: Any]] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found = [[String: Any]]()
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var properties: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let values = properties?.takeRetainedValue() as? [String: Any] { found.append(values) }
        }
        return found
    }
}
