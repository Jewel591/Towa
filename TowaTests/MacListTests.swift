import Testing
@testable import Towa

/// #15：主页设备列表的分组、排序，以及快捷键栏显示哪些按键。
@Suite struct MacListTests {
    @Test func pairedMacsStayListedWhenOfflineAndUnpairedOnesGoToOthers() {
        let sections = MacDiscovery.sections(paired: ["Studio", "Air"], online: ["Air", "Guest"], hidden: [], last: "")
        #expect(sections.mine == [.init(host: "Air", online: true), .init(host: "Studio", online: false)])
        #expect(sections.others == ["Guest"])
        #expect(!sections.isEmpty)
    }

    @Test func lastUsedMacLeadsEvenWhenOffline() {
        let sections = MacDiscovery.sections(paired: ["Air", "Studio", "Mini"], online: ["Air"], hidden: [], last: "Studio")
        #expect(sections.mine.map(\.host) == ["Studio", "Air", "Mini"])
        #expect(sections.mine.map(\.online) == [false, true, false])
    }

    @Test func hiddenMacsLeaveBothSections() {
        let sections = MacDiscovery.sections(paired: ["Air"], online: ["Air", "Guest"], hidden: ["Air", "Guest"], last: "Air")
        #expect(sections.isEmpty)
    }

    @Test func shortcutBarListsSavedShortcutsBeforeBuiltInKeysWithoutDuplicates() {
        let palette = DesktopShortcut(code: 19, mods: 9)
        let copy = DesktopShortcut(code: 6, mods: 8)
        let bar = DesktopShortcut.bar(saved: DesktopShortcut.encode([palette, copy]), hidden: "")
        #expect(bar.first == palette && bar[1] == copy)
        #expect(bar.count == DesktopShortcut.builtIn.count + 1)
        #expect(bar.filter { $0 == copy }.count == 1)
    }

    // #14 F10 同一组合只能出现一次，应用键携带目标标识，普通键仍走通用按下与松开。
    @Test func appShortcutsRespectGlobalAndHiddenKeysAndTargetTheBundle() throws {
        let palette = DesktopShortcut(code: 19, mods: 9)
        let global = DesktopShortcut(code: 5, mods: 8)
        let local = DesktopShortcut(code: 18, mods: 9)
        let copy = DesktopShortcut(code: 6, mods: 8)
        let values = DesktopShortcut.encode([palette, global, local, copy, palette])
        let specific = DesktopShortcut.scoped(saved: values, hidden: DesktopShortcut.encode([local]),
                                              global: DesktopShortcut.encode([global]))
        #expect(specific == [palette])
        let command = try #require(specific.first).scopedEvent(bundle: "editor")
        #expect(command.t == "appShortcut" && command.msg == "editor")
        #expect(command.code == palette.code && command.mods == palette.mods)
        #expect(palette.title == "⇧⌘P")
        #expect(global.events.map(\.down) == [true, false])
        #expect(global.events.allSatisfy { $0.msg == nil })
    }

    @Test func shortcutBarKeepsArrowsAfterReturnAndEscapeAfterArrows() {
        let bar = DesktopShortcut.bar(saved: "", hidden: "")
        #expect(bar.prefix(8).map(\.id) == [43, 42, 40, 80, 82, 81, 79, 41])
        let withoutReturn = DesktopShortcut.bar(saved: "", hidden: "40")
        #expect(withoutReturn.prefix(7).map(\.id) == [43, 42, 80, 82, 81, 79, 41])
    }

    @Test func symbolRowFollowsTabEvenWhenNeighboringKeysAreHidden() {
        let groups = DesktopShortcut.groups(saved: "", hidden: "")
        #expect(groups.leading.map(\.code) == [43])
        #expect(groups.trailing.prefix(6).map(\.code) == [42, 40, 80, 82, 81, 79])
        let custom = DesktopShortcut(code: 19, mods: 9)
        let hidden = DesktopShortcut.groups(saved: DesktopShortcut.encode([custom]), hidden: "43,42,40")
        #expect(hidden.leading == [custom])
        #expect(hidden.trailing.first?.code == 80)
    }

    @Test func symbolDefaultsAndAppOverridesSurviveSwitches() throws {
        let codex = "com.openai.codex", claude = "com.anthropic.claudefordesktop"
        var keys = DesktopSymbols()
        #expect(DesktopSymbol.allCases.filter { keys.shown($0, in: codex) } == [.slash, .dollar, .at])
        #expect(DesktopSymbol.allCases.filter { keys.shown($0, in: claude) } == [.slash])
        #expect(!keys.shown(.dollar, in: "com.google.Chrome"))
        #expect(!keys.shown(.at, in: "com.google.Chrome"))
        keys.set(.at, visible: true, in: nil)
        keys.set(.at, visible: false, in: claude)
        keys.set(.slash, visible: false, in: codex)
        keys.set(.dollar, visible: true, in: claude)
        let restored = try #require(DesktopSymbols(rawValue: keys.rawValue))
        #expect(restored.shown(.at, in: codex) && !restored.shown(.at, in: claude))
        #expect(!restored.shown(.slash, in: codex.uppercased()) && restored.shown(.slash, in: claude))
        #expect(restored.shown(.dollar, in: claude))
        keys.reset(in: claude)
        #expect(!keys.shown(.dollar, in: claude) && keys.shown(.at, in: claude))
        #expect(!keys.shown(.slash, in: codex))
    }

    @Test func turningOffABuiltInKeyRemovesItIncludingKeysWithoutModifiers() {
        let escape = DesktopShortcut(code: 41, mods: 0)
        let left = DesktopShortcut(code: 80, mods: 0)
        let hidden = DesktopShortcut.encode([escape, left])
        #expect(DesktopShortcut.decodeAny(hidden) == [escape, left])
        let bar = DesktopShortcut.bar(saved: "", hidden: hidden)
        #expect(!bar.contains(escape) && !bar.contains(left))
        #expect(bar.count == DesktopShortcut.builtIn.count - 2)
        #expect(DesktopShortcut.bar(saved: "", hidden: "") == DesktopShortcut.builtIn)
    }
}
