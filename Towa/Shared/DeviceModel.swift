import Foundation

/// 本机的机型代号，如 iPhone18,2。连接时报给主机，用于在主机上显示具体机型。
nonisolated enum DeviceModel {
    static let identifier: String? = {
        #if os(macOS)
        let key = "hw.model"
        #else
        let key = "hw.machine"
        #endif
        var bytes = [UInt8](repeating: 0, count: 64)
        var size = bytes.count
        guard sysctlbyname(key, &bytes, &size, nil, 0) == 0 else { return nil }
        return valid(String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self))
    }()

    /// 代号来自对方设备，保存前先核对格式。模拟器报告的处理器架构也在这里排除。
    static func valid(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 32,
              value.wholeMatch(of: /(iPhone|iPad|iMac|Mac)[A-Za-z]*[0-9]+,[0-9]+/) != nil else { return nil }
        return value
    }
}
