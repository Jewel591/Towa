import CoreGraphics
import Foundation

// Mac 主机和手机共用此文件。只允许导航按钮，不传窗口标题或正文。
nonisolated struct NavigationItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let selected: Bool

    // 只传正方形的单通道透明度，来源为本次共享画面中的按钮。
    var glyph: Data?

    // Claude 会把 Beta 标记并入按钮名称，手机上只显示名称本身。
    var title: String {
        label.lowercased().hasSuffix(" beta") ? String(label.dropLast(5)) : label
    }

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

/// Claude 或 Codex 窗口标题栏中展开或折叠侧边栏的按钮。旧版手机忽略此字段。
nonisolated struct SidebarToggle: Codable, Equatable, Sendable {
    static let id = "sidebar"
    let label: String
    /// 主机内为全局屏幕坐标，发给手机时换算为占屏幕的比例。
    let frame: CGRect

    static func identify(_ label: String) -> Bool {
        let name = label.lowercased()
        return ["sidebar", "侧边栏", "側邊欄", "サイドバー", "사이드바", "seitenleiste", "barra lateral", "barre latérale"]
            .contains { name.contains($0) }
    }
}

nonisolated extension CGRect {
    /// 露在屏幕内的部分占屏幕的比例，完全在屏幕外时为 nil。
    func portion(of screen: CGRect) -> CGRect? {
        let shown = intersection(screen)
        guard !screen.isEmpty, !shown.isEmpty else { return nil }
        return CGRect(x: (shown.minX - screen.minX) / screen.width, y: (shown.minY - screen.minY) / screen.height,
                      width: shown.width / screen.width, height: shown.height / screen.height)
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
    var sidebar: SidebarToggle?
    func fitsLeft(height: CGFloat) -> Bool {
        // 侧栏已有七个固定入口，中段需要为摄像头留出空间。
        height >= CGFloat(7 + items.count) * 44 + 160
    }
}

nonisolated struct NavigationPress: Codable, Sendable {
    let token: UUID
    let id: String
}
