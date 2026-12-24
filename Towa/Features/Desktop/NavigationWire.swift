import Foundation

// Mac 主机和手机共用此文件。只允许导航按钮，不传窗口标题或正文。
nonisolated struct NavigationItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let selected: Bool

    // 只传正方形的单通道透明度，来源为本次共享画面中的按钮。
    var glyph: Data?

    var glyphSide: Int? {
        guard let glyph, (16 * 16...80 * 80).contains(glyph.count) else { return nil }
        let side = Int(Double(glyph.count).squareRoot())
        return side * side == glyph.count ? side : nil
    }

    static func identify(_ label: String, codex: Bool) -> String? {
        let name = label.lowercased()
        if codex {
            switch name {
            case "首页", "主页", "home": return "home"
            case "资料空间", "资源库", "library", "spaces", "files": return "library"
            case "定时任务", "定期任务", "automations", "scheduled tasks": return "schedule"
            case "插件", "plugins": return "plugins"
            case "代码审查", "code review": return "review"
            case "站点", "sites": return "sites"
            default: return nil
            }
        }
        switch name {
        case "claude", "chat", "聊天": return "chat"
        case "cowork", "协作": return "cowork"
        case "code", "编程", "代码": return "code"
        case "new", "new chat", "new session", "新建", "新建聊天", "新建会话", "新对话": return "new"
        case "search", "搜索": return "search"
        case "projects beta", "projects", "项目": return "projects"
        case "artifacts", "创作物", "作品": return "artifacts"
        case "scheduled", "定时任务", "定期任务": return "schedule"
        case "plugins", "插件": return "plugins"
        default: return nil
        }
    }
}

nonisolated enum NavigationEmptyReason: String, Codable, Sendable {
    case permission, unsupportedApp, noFocusedWindow, noGeometry, scanLimit, noMatches
}

/// performed 只表示辅助功能操作已执行，选中状态仍以新的控件快照为准。
nonisolated enum NavigationResult: String, Sendable {
    case performed, stale, failed, unavailable
}

nonisolated struct NavigationSnapshot: Codable, Equatable, Sendable {
    let token: UUID
    let items: [NavigationItem]
    var reason: NavigationEmptyReason?
    func fitsLeft(height: CGFloat) -> Bool {
        // 侧栏已有七个固定入口，中段需要为摄像头留出空间。
        height >= CGFloat(7 + items.count) * 44 + 160
    }
}

nonisolated struct NavigationPress: Codable, Sendable {
    let token: UUID
    let id: String
}
