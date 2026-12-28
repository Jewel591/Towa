import Foundation

/// Mac 在 `capabilities` 消息中以逗号分隔声明的能力。
/// 手机按名称判断，保留不认识的名称，旧版主机不声明的能力视为不支持。
nonisolated enum HostCapability: String, CaseIterable, Sendable {
    case control, viewOnly, viewerPause
    case textReceipt, navigation, navigationReceipt, selection, caret
    case apps, appLibrary, activationReceipt, appShortcuts, symbolKeys, macShortcuts
    case windows, windowReceiptIDs, livePreviews, restoreWindows
    case fitWindow, followWindow, windowScale
    case sound, micDemand, phoneVoice, weType, phoneDictation
    /// 微信输入法固定使用其他麦克风，需要先在它的设置里改为自动。
    case weTypeMicrophone
    /// 正文写入后由主机按回车，按键与正文落在同一窗口。
    case textSubmit
    /// 当前主机不再声明，手机仍为旧版主机保留判断。
    case gestures, displays

    static func parse(_ list: String?) -> Set<String> {
        Set((list ?? "").split(separator: ",").map(String.init))
    }

    static func list(_ capabilities: [Self]) -> String {
        capabilities.map(\.rawValue).joined(separator: ",")
    }
}

nonisolated extension Set<String> {
    func contains(_ capability: HostCapability) -> Bool { contains(capability.rawValue) }
}
