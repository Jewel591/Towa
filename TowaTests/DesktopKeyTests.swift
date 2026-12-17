import Testing
@testable import Towa

struct DesktopKeyTests {
    // #14 F10 长按只重复退格，排队和发送都不可因长按重复提交。
    @Test func onlyPlainDeleteRepeats() {
        let repeating = DesktopShortcut.builtIn.filter(\.repeatsWhileHeld)
        #expect(repeating == [DesktopShortcut(code: 42, mods: 0)])
        #expect(!DesktopShortcut(code: 42, mods: 8).repeatsWhileHeld)
        #expect(!DesktopShortcut(code: 42, mods: 4).repeatsWhileHeld)
        let strokes = repeating.flatMap { $0.events + $0.events }
        #expect(strokes.map(\.down) == [true, false, true, false])
        #expect(strokes.allSatisfy { $0.code == 42 && $0.mods == 0 })
    }

    @Test func queueShortcutUsesCommandReturnWithoutSeparateReturn() {
        let queue = DesktopShortcut.commandReturn
        #expect(DesktopShortcut.builtIn.filter { $0 == queue }.count == 1)
        #expect(queue.events.map(\.down) == [true, false])
        #expect(queue.events.allSatisfy { $0.t == "key" && $0.code == 40 && $0.mods == 8 })
    }
}
