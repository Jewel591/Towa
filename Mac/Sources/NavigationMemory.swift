import AppKit
import ApplicationServices

extension SidebarToggle {
    /// 名称写的是点按后的效果，写「展开」表示现在是折叠状态。两类词都没有或都有时不作判断。
    var collapsed: Bool {
        let name = label.lowercased()
        let hide = ["hide", "close", "collapse", "隐藏", "隱藏", "收起", "折叠", "摺疊", "关闭", "關閉", "非表示", "閉じ", "숨기", "닫",
                    "ausblenden", "schließen", "masquer", "fermer", "ocultar", "cerrar", "fechar"]
        let show = ["show", "open", "expand", "显示", "顯示", "展开", "展開", "打开", "打開", "表示", "開く", "표시", "보기", "열기",
                    "einblenden", "öffnen", "afficher", "ouvrir", "mostrar", "abrir"]
        return !hide.contains(where: name.contains) && show.contains(where: name.contains)
    }
}

/// 应用折叠侧边栏后会把其中的按钮一并移除。这里记住每个应用最近一次展开时的按钮，折叠时继续提供给手机。
@MainActor final class NavigationMemory {
    struct Entry: Codable, Equatable {
        var items: [NavigationItem]
        var glyphs: [String: Data]
    }

    private var entries: [String: Entry]
    private let save: (Data) -> Void

    init(load: () -> Data? = { nil }, save: @escaping (Data) -> Void = { _ in }) {
        entries = load().flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        self.save = save
    }

    static func local(_ preferences: UserDefaults) -> NavigationMemory {
        let key = "navigationMemory"
        return NavigationMemory(load: { preferences.data(forKey: key) }, save: { preferences.set($0, forKey: key) })
    }

    func remember(_ controls: Controls, glyphs: [String: Data] = [:]) {
        guard let app = controls.app, !controls.recalled, !controls.items.isEmpty else { return }
        // 图标取自画面，本次没取到时沿用上次的。
        let known = (entries[app]?.glyphs ?? [:]).merging(glyphs) { $1 }
        let entry = Entry(items: controls.items, glyphs: known.filter { id, _ in controls.items.contains { $0.id == id } })
        guard entries[app] != entry else { return }
        entries[app] = entry
        if let data = try? JSONEncoder().encode(entries) { save(data) }
    }

    func recall(_ controls: Controls) -> Controls {
        guard controls.items.isEmpty, controls.reason == .noMatches, controls.sidebar?.collapsed == true,
              let app = controls.app, let entry = entries[app] else { return controls }
        var result = controls
        result.items = entry.items
        result.reason = nil
        result.recalled = true
        return result
    }

    func glyphs(for controls: Controls) -> [String: Data] { controls.app.flatMap { entries[$0]?.glyphs } ?? [:] }
}

/// 点按侧边栏折叠后仍保留在手机上的按钮：展开侧边栏，点按，再恢复折叠。
@MainActor struct RecalledPress {
    let id: String
    let window: AXUIElement?
    let scan: () async -> Controls?
    let press: (AXUIElement) -> Bool
    let pause: () async throws -> Void
    /// 点按有结果后立即调用，不等侧边栏恢复折叠。
    let report: (NavigationResult) -> Void

    /// 返回点按之后稳定下来的按钮，供下次折叠时使用。
    func run() async -> Controls? {
        func next() async -> Controls? {
            guard let controls = await scan(), controls.window == window else { return nil }
            return controls
        }
        guard var latest = await next() else { report(.stale); return nil }
        let opened = latest.sidebar?.collapsed == true
        if opened, latest.buttons[id] == nil {
            guard let toggle = latest.buttons[SidebarToggle.id], press(toggle) else { report(.failed); return nil }
            for _ in 0..<12 where latest.buttons[id] == nil {
                guard (try? await pause()) != nil else { report(.stale); return nil }
                guard let controls = await next() else { report(.stale); return nil }
                latest = controls
            }
        }
        let result = latest.buttons[id].map { press($0) ? NavigationResult.performed : .failed } ?? .stale
        report(result)
        guard opened else { return nil }

        // 切换模式会更换整组按钮，连续两次读取一致后才记录。
        let mode = result == .performed && ["chat", "code", "cowork"].contains(id)
        var settled: Controls?
        for _ in 0..<12 {
            guard (try? await pause()) != nil else { return nil }
            guard let controls = await next() else { return settled }
            let same = controls.matches(latest)
            latest = controls
            if same, !controls.items.isEmpty, !mode || controls.items.contains(where: { $0.id == id && $0.selected }) {
                settled = controls
                break
            }
        }
        if let toggle = latest.sidebar, !toggle.collapsed, let button = latest.buttons[SidebarToggle.id] {
            _ = press(button)
            try? await pause()
        }
        return settled
    }
}
