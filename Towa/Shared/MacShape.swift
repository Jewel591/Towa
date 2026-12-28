import Foundation

/// 按机型文字选择设备图，移动端与 Mac 端共用。
nonisolated enum MacShape: Equatable {
    case book, largeBook, air, largeAir, neo, mini, studio, tower, imac, unknown

    var filename: String? {
        switch self {
        case .book: "macbook_pro_m3_pro_14_space_black.usdz"
        case .largeBook: "macbook_pro_m3_pro_16_space_black.usdz"
        case .air: "macbook-air-13in-silver.usdz"
        case .largeAir: "macbook-air-15in-silver.usdz"
        case .mini: "mac-mini-silver.usdz"
        case .studio: "mac-studio-studio.usdz"
        case .imac: "imac-with-accessories-blue.usdz"
        case .neo, .tower, .unknown: nil
        }
    }

    /// 列表图槽用的打包图（`DeviceArtwork.xcassets`，取自 Apple 设备图册，按系列取代表图，颜色与年份不保证相同）。
    /// 资源不在源码导出范围内；社区版找不到图时回退到 3D 模型或系统符号。
    var thumbnail: String? {
        switch self {
        case .book: "macbookpro-14-2021-silver"
        case .largeBook: "macbookpro-16-2021-silver"
        case .air: "macbookair-13-2022-silver"
        case .largeAir: "macbookair-15-2023-silver"
        case .neo: "macbookneo-silver"
        case .mini: "macmini-2024"
        case .studio: "macstudio"
        case .imac: "imac-2021-silver"
        case .tower: "macpro-2019"
        case .unknown: nil
        }
    }

    var symbol: String {
        switch self {
        case .book, .largeBook, .air, .largeAir, .neo: "laptopcomputer"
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
            if name.contains("macbookneo") { return .neo }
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
