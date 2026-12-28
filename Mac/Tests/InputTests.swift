import Testing
import AppKit
import CoreVideo
import Synchronization

@Suite struct InputTests {
    // #81 重现系统已经按住 Command，但会话自身没有对应按键记录的情况。
    @MainActor @Test func explicitSnapshotOverridesInheritedFlagsOnlyWhenPresent() throws {
        var sent: [CGEventFlags] = []
        let input = RemoteInput(post: { sent.append($0.flags) }, now: { 0 })
        let click = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                         mouseCursorPosition: .zero, mouseButton: .left))
        click.flags = [.maskCommand, .maskAlphaShift]
        input.postPointer(click, modifiers: nil)
        input.postPointer(click, modifiers: 0)
        #expect(sent == [[.maskCommand, .maskAlphaShift], .maskAlphaShift])
    }

    // #81 远端漏掉松键后，普通点击应当释放残留的修饰键，仍按住的右侧键不受影响。
    @MainActor @Test func pointerReconcilesHeldModifiers() {
        var sent: [CGEvent] = []
        let input = RemoteInput(post: { sent.append($0) }, now: { 0 })
        let area = CGRect(x: 0, y: 0, width: 100, height: 100)
        for usage in [227, 229, 226, 228] {
            input.handle(DesktopInput(t: "key", code: usage, down: true), in: area)
        }
        sent.removeAll()
        var click = DesktopInput.pointer("down", .zero)
        click.mods = 3
        input.handle(click, in: area)
        #expect(sent.map(\.type) == [.flagsChanged, .flagsChanged, .leftMouseDown])
        #expect(Set(sent.dropLast().map { $0.getIntegerValueField(.keyboardEventKeycode) }) == [55, 58])
        #expect(sent.last?.flags.intersection(InputMapping.modifiers(15)) == [.maskShift, .maskControl])
        var up = DesktopInput.pointer("up", .zero)
        up.mods = 0
        input.handle(up, in: area)
        #expect(sent.suffix(3).map(\.type) == [.flagsChanged, .flagsChanged, .leftMouseUp])
        #expect(sent.last?.flags.intersection(InputMapping.modifiers(15)) == [])
        #expect(input.release().keys == 0)
    }

    // #81 即使远端没有收到独立按键，鼠标和滚轮也应使用各自的修饰键快照。
    @MainActor @Test func pointerAndScrollRespectEachSnapshot() {
        var sent: [CGEvent] = []
        let input = RemoteInput(post: { sent.append($0) }, now: { 0 })
        let area = CGRect(x: 0, y: 0, width: 100, height: 100)
        for (phase, mask) in [("move", 8), ("down", 9), ("drag", 4), ("up", 0)] {
            var event = DesktopInput.pointer(phase, .zero, button: 1)
            event.mods = mask
            input.handle(event, in: area)
        }
        input.handle(DesktopInput(t: "scroll", x: 0, y: 0, dy: 1, mods: 6), in: area)
        #expect(sent.map(\.type) == [.mouseMoved, .rightMouseDown, .rightMouseDragged, .rightMouseUp, .scrollWheel])
        #expect(sent.map { $0.flags.intersection(InputMapping.modifiers(15)) } ==
                [.maskCommand, [.maskCommand, .maskShift], .maskAlternate, [], [.maskControl, .maskAlternate]])
        #expect(input.release().keys == 0)
    }

    // #14 D15 辅助功能已更新焦点时，原空间仍可能显示另一个同尺寸窗口。
    @MainActor @Test func windowActivationWaitsForVisibleTarget() async {
        typealias Geometry = PreviewBinding.Geometry
        let area = CGRect(x: -1024, y: 0, width: 1024, height: 800)
        let target = Geometry(title: "Editor", frame: area)
        let other = Geometry(title: "Notes", frame: area)
        var binding = PreviewBinding()
        #expect(!binding.visible(1, target: target, onScreen: [:]))
        #expect(!binding.visible(1, target: target, onScreen: [5: other]))
        #expect(binding.visible(1, target: target, onScreen: [5: other, 6: target]))
        #expect(!binding.visible(1, target: target, onScreen: [5: target, 6: target]))
        #expect(binding.visible(1, target: target, onScreen: [6: .init(title: "", frame: area)]))
        let pinned = binding.resolve(1, rows: [1: target], sources: [6: target])
        #expect(pinned == 6)
        #expect(!binding.visible(1, target: target, onScreen: [5: target]))
        #expect(!binding.visible(1, target: target, onScreen: [6: .init(title: "Editor", frame: area.offsetBy(dx: 1024, dy: 0))]))
        var ticks = 0
        let confirmed = await ActivationCheck.confirm(matches: {
            binding.visible(1, target: target, onScreen: ticks >= 4 ? [6: other] : [5: target])
        }, pause: { ticks += 1 })
        #expect(confirmed && ticks == 4)
    }

    // #14 F11、F15 在内存编辑器解释真实按键，不能只统计事件数。
    @MainActor @Test func multilineDraftSurvivesAppKitKeyBindings() throws {
        _ = NSApplication.shared
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 720, height: 400))
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.allowsUndo = false
        var commands = 0
        let input = RemoteInput(post: { event in
            guard event.type == .keyDown, let key = NSEvent(cgEvent: event) else { return }
            if let head = key.characters?.utf8.first, head < 32 { commands += 1 }
            editor.interpretKeyEvents([key])
        }, now: { 0 })
        let unit = "路径/test.swift\n  e\u{301}𠮷\t中文"
        for count in [53, 65_535, 65_536, 65_537] {
            let text = String(repeating: unit, count: count / unit.utf8.count)
                + String(repeating: "a", count: count % unit.utf8.count)
            editor.string = ""
            let accepted = input.insert(text)
            let expected = count <= DesktopInput.textByteLimit
            #expect(accepted == expected)
            let exact = editor.string.utf8.elementsEqual((expected ? text : "").utf8)
            #expect(exact, "字节数 \(count)，实际写入 \(editor.string.utf8.count)")
        }
        #expect(commands == 0)
    }

    // #14 F11 覆盖连续分段以及跨 UTF-16 边界的组合字符，逐字节比对，避免规范等价掩盖误差。
    @MainActor @Test func draftBoundariesPreserveCodeAndComposedCharacters() {
        _ = NSApplication.shared
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 720, height: 400))
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.allowsUndo = false
        let input = RemoteInput(post: { event in
            guard event.type == .keyDown, let key = NSEvent(cgEvent: event) else { return }
            editor.interpretKeyEvents([key])
        }, now: { 0 }, replaceSelection: { text in
            editor.setAccessibilitySelectedText(text)
            return true
        })
        let samples = ["\r", "\r\n", "\n", "\t", "\n\n", "\n\t", "𠮷", "e\u{301}", "中",
                       "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}",
                       "\u{1F1E8}\u{1F1F3}", "a\u{FE0F}", "  ", String(repeating: "\n", count: 20)]
        for offset in 0...63 {
            for (index, sample) in samples.enumerated() {
                let text = String(repeating: "x", count: offset) + sample + "测试路径/Hello.swift\n\tlet a = 1\n"
                editor.string = ""
                editor.setSelectedRange(NSRange(location: 0, length: 0))
                let exact = input.insert(text) && editor.string.utf8.elementsEqual(text.utf8)
                #expect(exact, "偏移 \(offset)，样本 \(index)")
            }
        }
    }

    // #14 F12 不能把开头的换行或制表解释成提交或切换焦点，也不能先投递一部分。
    @MainActor @Test func unrepresentableControlRunRejectsBeforePosting() {
        var events = 0
        let input = RemoteInput(post: { _ in events += 1 }, now: { 0 })
        for text in ["\n正文", "\tlet x", "\r\nline", "prefix" + String(repeating: "\t", count: 21) + "text"] {
            #expect(!input.insert(text))
        }
        #expect(events == 0)
    }

    // #14 F11。长提示词不占用主线程投递按键。收到回执前必须完整送出所有按下和抬起。
    @MainActor @Test func longDraftPostsOffMainInOrder() async {
        let text = String(repeating: "let line = \"中文 /tmp/path\\(index)\"\n", count: 1_724)
        let events = Mutex((text: [UniChar](), downs: 0, ups: 0, onMain: false, ordered: true))
        let sink: @Sendable (CGEvent) -> Void = { event in
            events.withLock { log in
                log.onMain = log.onMain || Thread.isMainThread
                if event.type == .keyDown {
                    log.ordered = log.ordered && log.downs == log.ups
                    log.downs += 1
                    var units = [UniChar](repeating: 0, count: 20)
                    var count = 0
                    event.keyboardGetUnicodeString(maxStringLength: 20, actualStringLength: &count, unicodeString: &units)
                    log.text.append(contentsOf: units.prefix(count))
                } else if event.type == .keyUp {
                    log.ups += 1
                }
            }
        }
        let input = RemoteInput(post: sink, now: { 0 }, draftKeyboard: .init(post: sink, captureFocus: { { true } }))
        let accepted = await input.insertDraft(text) { true }
        let log = events.withLock { $0 }
        #expect(accepted && log.ordered && log.downs == log.ups && log.downs > 1)
        #expect(!log.onMain)
        let exact = log.text.elementsEqual(text.utf16)
        #expect(exact)
    }

    // #14 F11、A14。失焦、撤权或释放后拒绝剩余部分，不拆开按键，也不把失败的原文再次写入。
    @MainActor @Test func longDraftStopsBetweenBatches() async {
        for reason in ["focus", "permission", "release"] {
            let count = Mutex(0)
            let sink: @Sendable (CGEvent) -> Void = { _ in count.withLock { $0 += 1 } }
            let input = RemoteInput(post: sink, now: { 0 }, replaceSelection: { _ in
                Issue.record("中断后不应回退到选区写入")
                return false
            }, draftKeyboard: .init(post: sink, captureFocus: {
                { reason != "focus" || count.withLock { $0 == 0 } }
            }))
            var completed: Int?
            let accepted = await input.insertDraft(String(repeating: "a", count: 4096), interrupted: { completed = $0 }) {
                guard count.withLock({ $0 > 0 }) else { return true }
                if reason == "release" { input.release() }
                return reason != "permission"
            }
            let sent = count.withLock { $0 }
            #expect(!accepted && completed == 1)
            #expect(sent > 0 && sent <= 64 && sent.isMultiple(of: 2))
        }
    }

    // #14 F11、C11。真机投递到 3465 毫秒时触发上行静默保护，仍需松开旧按键并完成正文。
    @MainActor @Test func silenceReleasesHeldKeyWithoutTruncatingReceivedDraft() async {
        let events = Mutex(0)
        var released = 0
        let input = RemoteInput(post: { _ in }, now: { 0 }, draftKeyboard: .init(post: { _ in
            events.withLock { $0 += 1 }
        }, captureFocus: { { true } }))
        input.handle(DesktopInput(t: "key", code: 43, down: true), in: .zero)
        let accepted = await input.insertDraft(String(repeating: "a", count: 2_000)) {
            if released == 0 && events.withLock({ $0 > 0 }) {
                released = input.release(cancelDraft: false).keys
            }
            return true
        }
        #expect(accepted && released == 1)
        #expect(events.withLock { $0 } == 200)
        #expect(input.release().keys == 0)
    }

    // #14 F11 不安全的首字符走一次选区替换。写入超时不能再发一遍键盘事件。
    @MainActor @Test func leadingIndentUsesOnlyTheEditableSelection() {
        _ = NSApplication.shared
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        editor.string = "prefix-suffix"
        editor.setSelectedRange(NSRange(location: 6, length: 1))
        let message = "\tlet value = 1\n\n"
        var count = 0
        let input = RemoteInput(post: { _ in Issue.record("不应再发送按键") }, now: { 0 }, replaceSelection: { text in
            count += 1
            editor.setAccessibilitySelectedText(text)
            return true
        })
        #expect(input.insert(message))
        #expect(editor.string == "prefix" + message + "suffix")
        #expect(!input.insert("\n" + String(repeating: "x", count: DesktopInput.textByteLimit)))
        #expect(count == 1)
        let unavailable = RemoteInput(post: { _ in Issue.record("写入失败后不得重发") }, now: { 0 },
                                      replaceSelection: { _ in count += 1; return false })
        #expect(!unavailable.insert(message))
        #expect(count == 2)
    }

    @MainActor @Test func macMenuPostsOnlyNamedChordsAndRejectsAChangedApp() throws {
        var events: [CGEvent] = []
        let input = RemoteInput(post: { events.append($0) }, now: { 0 })
        let codes: [MacShortcut: Int64] = [.switchApps: 48, .spotlight: 49, .focusDock: 99,
                                          .nextWindow: 50, .minimizeWindow: 46, .closeWindow: 13]
        for action in MacShortcut.allCases {
            events.removeAll()
            let event = try #require(action.request(front: "editor"))
            if action.targetsApp {
                #expect(!input.performMacShortcut(event, front: "other"))
                #expect(events.isEmpty)
            }
            #expect(input.performMacShortcut(event, front: "editor"))
            let modifier: Int64 = action == .focusDock ? 59 : 55
            let flag: CGEventFlags = action == .focusDock ? .maskControl : .maskCommand
            let code = try #require(codes[action])
            #expect(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [modifier, code, code, modifier])
            #expect(events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
            #expect(events.map(\.flags) == [flag, flag, flag, []])
        }
        events.removeAll()
        #expect(!input.performMacShortcut(DesktopInput(t: "macShortcut", kind: "unknown"), front: nil))
        #expect(events.isEmpty)
    }

    @MainActor @Test func heldRightCommandSurvivesMenuAndReleasingLeftCommand() throws {
        var events: [CGEvent] = []
        let input = RemoteInput(post: { events.append($0) }, now: { 0 })
        for code in [227, 231] {
            input.handle(DesktopInput(t: "key", code: code, down: true), in: .zero)
        }
        input.handle(DesktopInput(t: "key", code: 227, down: false), in: .zero)
        #expect(events.last?.flags == .maskCommand)
        events.removeAll()
        let search = try #require(MacShortcut.spotlight.request(front: nil))
        #expect(input.performMacShortcut(search, front: nil))
        #expect(events.map(\.type) == [.keyDown, .keyUp])
        #expect(input.release().keys == 1)
        #expect(events.last?.flags == [])
    }

    // #14 F09、F16 外接键盘抬起修饰键时，按下阶段的掩码不能让它继续保持按下。
    @MainActor @Test func modifierReleasesReflectTheRemainingKeys() {
        var events: [CGEvent] = []
        let input = RemoteInput(post: { events.append($0) }, now: { 0 })
        func press(_ code: Int, _ down: Bool, _ mods: Int) {
            input.handle(DesktopInput(t: "key", code: code, down: down, mods: mods), in: .zero)
        }
        press(227, true, 8)
        press(225, true, 9)
        press(227, false, 8)
        press(225, false, 9)
        #expect(events.map(\.type) == Array(repeating: CGEventType.flagsChanged, count: 4))
        #expect(events.map(\.flags) == [.maskCommand, [.maskCommand, .maskShift], .maskShift, []])
        #expect(input.release().keys == 0)
    }

    // #14 G05 远程启动只能引用本轮枚举到的普通应用，客户端不能传路径。
    @Test func appLibraryResolvesOnlyCurrentCatalogAndNeverSendsPaths() throws {
        func entry(_ id: String, _ path: String) -> ApplicationLibrary.Entry {
            .init(app: .init(bundle: id, name: "Editor", alias: "Edit"), url: URL(fileURLWithPath: path))
        }
        let a = entry("a", "/Applications/A.app")
        let other = entry("a", "/Users/test/Applications/A.app")
        let b = entry("b", "/System/Applications/B.app")
        var index = ApplicationIndex()
        let items = index.replace([b, a, other], request: 7)
        #expect(items.map(\.bundle) == ["a", "b"])
        #expect(index.resolve("a", request: 7)?.url == a.url)
        #expect(index.resolve(a.url.path, request: 7) == nil)
        #expect(index.resolve("b", request: 6) == nil)
        let text = String(decoding: try JSONEncoder().encode(items), as: UTF8.self)
        #expect(!text.contains("Applications"))
        _ = index.replace([other], request: 8)
        #expect(index.resolve("a", request: 7) == nil)
        #expect(index.resolve("a", request: 8)?.url == other.url)
        #expect(index.resolve("b", request: 8) == nil)
    }

    @Test func appLibrarySkipsAgentsHelpersAndTheHost() {
        let app: [String: Any] = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": "editor"]
        #expect(ApplicationLibrary.identifier(app, excluding: "host") == "editor")
        #expect(ApplicationLibrary.identifier(app, excluding: "editor") == nil)
        for flag in ["LSUIElement", "LSBackgroundOnly"] {
            for value in [true, "YES", 1] as [Any] {
                var helper = app
                helper[flag] = value
                #expect(ApplicationLibrary.identifier(helper, excluding: "host") == nil)
            }
        }
        #expect(ApplicationLibrary.identifier(["CFBundleIdentifier": "plugin"], excluding: "host") == nil)
    }

    // #14 G06、G08 同一窗口可以收到多轮操作，须回显本次请求编号。
    @Test func windowReceiptsMatchTheOperationAndRequest() throws {
        let move = DesktopInput(t: "appWindows", kind: "moveHere", code: 3, msg: "editor", t0: 49, windowIDs: [3, 4])
        let raise = DesktopInput(t: "appWindows", kind: "raise", code: 3, msg: "editor", t0: 50)
        for (event, success, kind) in [(move, true, "moved"), (move, false, "moveFailed"), (raise, false, "raiseFailed")] {
            let result = try #require(WorkspaceReceipt.message(for: event, success: success)).record
            #expect(result.t == "appWindows" && result.kind == kind)
            #expect(result.code == event.code && result.msg == event.msg)
            #expect(result.t0 == event.t0)
        }
        #expect(WorkspaceReceipt.message(for: raise, success: true) == nil)
        #expect(WorkspaceReceipt.message(for: DesktopInput(t: "appWindows", kind: "watch"), success: false) == nil)
    }

    // #14 A14 只看或显示器切换时，切换和启动应用必须结束对应的等待，不能泄露应用列表。
    @Test func refusedAppOperationsEchoOnlyTheRequestedTargetAndSequence() throws {
        for kind in ["activate", "launch"] {
            let event = DesktopInput(t: "apps", kind: kind, code: 5, msg: "editor", t0: 73)
            let reply = try #require(WorkspaceReceipt.message(for: event, success: false))
            #expect(reply == .activation("editor", 73, false))
            let record = try JSONSerialization.jsonObject(with: try reply.record.packet().dropFirst()) as? [String: Any]
            #expect(Set(try #require(record).keys) == ["t", "kind", "msg", "t0"])
        }
        for kind in ["list", "installed", "icon", "dismiss"] {
            let event = DesktopInput(t: "apps", kind: kind, msg: "editor", t0: 73)
            #expect(WorkspaceReceipt.message(for: event, success: false) == nil)
        }
    }

    // #14 G07。已适配窗口可复用旧身份，首次就有歧义、离屏、换号或边界不符时不可猜配。
    @Test func overlappingPreviewUsesOnlyProvenWindowNumbers() {
        let row = PreviewBinding.Geometry(title: "Draft", frame: CGRect(x: 90, y: 80, width: 440, height: 310))
        let sources: [CGWindowID: PreviewBinding.Geometry] = [80: row, 81: row]
        #expect(PreviewBinding.uniqueSource(for: row, in: sources) == nil)
        var binding = PreviewBinding()
        binding.restore(9, captureID: 81)
        binding.restore(10, captureID: 81)
        #expect(!binding.visible(10, target: row, onScreen: sources))
        binding.restore(10, captureID: 80)
        let rows = [9: row, 10: row]
        let first = binding.resolve(9, rows: rows, sources: sources)
        let second = binding.resolve(10, rows: rows, sources: sources)
        #expect(first == 81 && second == 80)
        #expect(binding.visible(9, target: row, onScreen: sources))
        #expect(!binding.visible(9, target: row, onScreen: [80: row]))
        let stale = binding.resolve(9, rows: rows, sources: [80: row, 82: row])
        let shifted = binding.resolve(9, rows: rows, sources: [81: .init(title: "Draft", frame: .zero)])
        #expect(stale == nil && shifted == nil)
    }

    // #14 G07 同名窗口只依赖双向唯一的匹配，滚动和重排不能转绑。
    @Test func windowPreviewPinsTheOriginalCaptureEvenWhenTitlesMatch() {
        typealias Geometry = PreviewBinding.Geometry
        let a = Geometry(title: "Untitled", frame: CGRect(x: 0, y: 40, width: 400, height: 300))
        let b = Geometry(title: "Untitled", frame: a.frame.offsetBy(dx: 200, dy: 0))
        var binding = PreviewBinding()
        let ambiguousSource = binding.resolve(1, rows: [1: a], sources: [80: a, 81: a])
        let ambiguousRow = binding.resolve(1, rows: [1: a, 2: a], sources: [80: a])
        #expect(ambiguousSource == nil && ambiguousRow == nil)
        let first = binding.resolve(1, rows: [1: a, 2: b], sources: [80: b, 81: a])
        let second = binding.resolve(2, rows: [1: a, 2: b], sources: [80: b, 81: a])
        #expect(first == 81 && second == 80)
        let moved = binding.resolve(1, rows: [1: b], sources: [81: b, 80: a])
        let replaced = binding.resolve(1, rows: [1: b], sources: [82: b])
        let stale = binding.resolve(1, rows: [1: b], sources: [81: a])
        #expect(moved == 81 && replaced == nil && stale == nil)
        let hidden = binding.resolve(1, rows: [:], sources: [81: b])
        #expect(hidden == nil)
    }

    @Test func untitledPreviewNeedsMatchingGeometryAndCannotReuseAnotherRowsSource() {
        var binding = PreviewBinding()
        let row = PreviewBinding.Geometry(title: "", frame: CGRect(x: -800, y: 5, width: 500, height: 400))
        let candidate = PreviewBinding.Geometry(title: "", frame: row.frame.offsetBy(dx: 0.5, dy: 0))
        let first = binding.resolve(1, rows: [1: row], sources: [15: candidate])
        let reused = binding.resolve(2, rows: [2: row], sources: [15: candidate])
        #expect(first == 15 && reused == nil)
    }

    @MainActor @Test func previewLoopStopsAfterCancellationAndLimitsRefreshes() async {
        var cycles = 0
        var waits = [Int]()
        let task = Task { @MainActor in
            await PreviewLoop.run(live: true, pause: { waits.append($0) }) {
                cycles += 1
                if cycles == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                return true
            }
        }
        await task.value
        #expect(cycles == 2 && waits == [100, 700])
        await PreviewLoop.run(live: false, pause: { waits.append($0) }) {
            cycles += 1
            return true
        }
        #expect(cycles == 3 && waits == [100, 700])
        await PreviewLoop.run(live: true, pause: { _ in throw CancellationError() }) {
            cycles += 1
            return true
        }
        #expect(cycles == 3)
    }

    // #14 F10 专属快捷键在投递前核对前台应用，并成对投递同一组合。
    @MainActor @Test func scopedShortcutCannotFollowFocusIntoAnotherApp() {
        var events = [CGEvent]()
        let input = RemoteInput(post: { events.append($0) }, now: { 0 })
        let shortcut = DesktopInput(t: "appShortcut", code: 19, mods: 9, msg: "editor")
        for front in [nil, "chat"] {
            #expect(!input.performShortcut(shortcut, front: front, bounds: .zero))
        }
        #expect(events.isEmpty)
        #expect(input.performShortcut(shortcut, front: "editor", bounds: .zero))
        input.release()
        #expect(events.map(\.type) == [.keyDown, .keyUp])
        #expect(events.allSatisfy { $0.getIntegerValueField(.keyboardEventKeycode) == 35 && $0.flags == [.maskCommand, .maskShift] })
    }

    // #14 F10 单个符号必须是原始字符，焦点切走后不投递，也不接受任意文本。
    @MainActor @Test func symbolKeysPostLiteralCharactersOnlyToTheirTarget() throws {
        var events = [CGEvent]()
        let input = RemoteInput(post: { events.append($0) }, now: { 0 })
        let app = "com.openai.codex"
        for symbol in DesktopSymbol.allCases {
            events.removeAll()
            let request = symbol.event(bundle: app)
            #expect(!input.performShortcut(request, front: "other", bounds: .zero))
            #expect(events.isEmpty)
            #expect(input.performShortcut(request, front: app, bounds: .zero))
            #expect(events.map(\.type) == [.keyDown, .keyUp])
            let down = try #require(events.first)
            var length = 0
            var unit: UniChar = 0
            down.keyboardGetUnicodeString(maxStringLength: 1, actualStringLength: &length, unicodeString: &unit)
            #expect(length == 1 && unit == symbol.rawValue.utf16.first && down.flags.isEmpty)
        }
        let invalid = DesktopInput(t: "appShortcut", kind: "send text", msg: app)
        #expect(!input.performShortcut(invalid, front: app, bounds: .zero))
    }

    @Test func appMetadataChangesOnlyResendIconsForNewProcesses() throws {
        var roster = RunningApps()
        let a = RunningApps.Entry(bundle: "a", name: "Editor", pid: 1, front: false)
        let front = RunningApps.Entry(bundle: "a", name: "Editor", pid: 1, front: true)
        let b = RunningApps.Entry(bundle: "b", name: "Editor", pid: 2, front: false)
        let first = roster.update([a, b, front], requested: true, full: true)
        #expect(first?.entries == [front, b])
        #expect(first?.needsIcon == ["a", "b"])
        let unchanged = roster.update([front, b], requested: false, full: false)
        #expect(unchanged == nil)
        let switched = roster.update([a, b], requested: false, full: false)
        #expect(switched?.needsIcon == [])
        let restarted = RunningApps.Entry(bundle: "b", name: "Editor", pid: 3, front: true)
        let next = roster.update([restarted], requested: false, full: false)
        #expect(next?.entries == [restarted] && next?.needsIcon == ["b"])
        let refreshed = roster.update([restarted], requested: true, full: false)
        #expect(refreshed?.entries == [restarted] && refreshed?.needsIcon == [])
    }

    // 读取超时不能让手机上的回车按钮消失再出现，位置未变时不重复发送。
    @Test func textFocusIsSentOnlyWhenItChanges() {
        var feed = TextFocusFeed()
        let screen = CGRect(x: 1000, y: 0, width: 1000, height: 500)
        let shared = DesktopDisplay(id: 1, name: "Shared", bounds: screen, scale: 1, main: true)
        let access = SharedWindowAccess(inventory: DisplayCatalog(items: [shared], selected: 1, generation: 1), permitted: [1])
        let field = TextFocus.field(CGRect(x: 1250, y: 250, width: 500, height: 100), window: screen)
        let sent = HostMessage.textFocus(CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.2))
        #expect(feed.change(TextFocus.none, in: screen, access: access) == nil)
        #expect(feed.change(field, in: screen, access: access) == sent)
        #expect(feed.change(nil, in: screen, access: access) == nil && feed.change(field, in: screen, access: access) == nil)
        // 文本框变高或移动后更新位置，只露出一部分时按露出的部分计算。
        #expect(feed.change(.field(CGRect(x: 900, y: 400, width: 600, height: 300), window: screen), in: screen, access: access)
                == .textFocus(CGRect(x: 0, y: 0.8, width: 0.5, height: 0.2)))
        // 文本框在另一块显示器上，当前画面里没有可贴的位置。
        #expect(feed.change(.field(CGRect(x: 0, y: 0, width: 500, height: 100), window: screen), in: screen, access: access) == .textFocus(nil))
        #expect(feed.change(TextFocus.none, in: screen, access: access) == nil)
    }

    // #47 窗口主体在未共享的副屏时，跨入主屏的文本框不能上报，已显示的按钮随之消失。
    @Test func textFocusFollowsWindowSharingPermission() {
        let main = DesktopDisplay(id: 1, name: "Main", bounds: CGRect(x: 0, y: 0, width: 1000, height: 500), scale: 1, main: true)
        let side = DesktopDisplay(id: 2, name: "Side", bounds: CGRect(x: 1000, y: 0, width: 1000, height: 500), scale: 1, main: false)
        var access = SharedWindowAccess(inventory: DisplayCatalog(items: [main, side], selected: 1, generation: 1), permitted: [1])
        let text = CGRect(x: 900, y: 100, width: 800, height: 100)
        let mostlySide = TextFocus.field(text, window: CGRect(x: 900, y: 0, width: 900, height: 400))
        let mostlyMain = TextFocus.field(text, window: CGRect(x: 100, y: 0, width: 1600, height: 400))
        let sent = HostMessage.textFocus(CGRect(x: 0.9, y: 0.2, width: 0.1, height: 0.2))
        var feed = TextFocusFeed()
        #expect(feed.change(mostlySide, in: main.bounds, access: access) == nil)
        #expect(feed.change(.field(text, window: nil), in: main.bounds, access: access) == nil)
        #expect(feed.change(mostlyMain, in: main.bounds, access: access) == sent)
        #expect(feed.change(mostlySide, in: main.bounds, access: access) == .textFocus(nil))
        access.permitted = [1, 2]
        #expect(feed.change(mostlySide, in: main.bounds, access: access) == sent)
    }

    // #47 发送后自动回车只落在写入正文的窗口。期间切换窗口、焦点在按钮上或失去授权时放弃。
    @MainActor @Test func automaticReturnStaysInTheWindowThatReceivedTheText() async {
        let first = AXUIElementCreateApplication(1), second = AXUIElementCreateApplication(2)
        let written = ReturnTarget(app: 1, window: first)
        func result(_ current: ReturnTarget, permitted: Bool = true) async -> [Bool] {
            let automatic = AutoReturn(delay: .milliseconds(20))
            var pressed: [Bool] = []
            automatic.schedule(for: written, current: { current }, permitted: { permitted }) { pressed.append($0) }
            #expect(pressed.isEmpty)
            await automatic.settled()
            return pressed
        }
        #expect(await result(written) == [true])
        #expect(await result(ReturnTarget(app: 1, window: second)) == [false])
        #expect(await result(ReturnTarget(app: 2, window: first)) == [false])
        #expect(await result(ReturnTarget(app: 1, window: first, confirms: true)) == [false])
        #expect(await result(written, permitted: false) == [false])
        // 读不到窗口时无法确认落点。
        #expect(!ReturnTarget(app: 1).accepts(ReturnTarget(app: 1)) && !ReturnTarget().accepts(ReturnTarget()))
        // 切换应用、点按与断开都排在回车之后，画面反馈不等待。
        for (type, waits) in [("apps", true), ("appWindows", true), ("pointer", true), ("key", true), ("text", true), ("navigation", true),
                              ("selectDisplay", true), ("viewerActive", true), ("bye", true), ("ping", false), ("keyframe", false)] {
            let automatic = AutoReturn(delay: .milliseconds(20))
            var done = false
            automatic.schedule(for: written, current: { written }, permitted: { true }) { done = $0 }
            _ = await automatic.admit(DesktopInput(t: type))
            #expect(done == waits, "\(type)")
            await automatic.settled()
        }
    }

    @Test func returnIsWithheldFromButtonsAndDialogs() {
        let window: (String?, String?) = ("AXWindow", "AXStandardWindow")
        #expect(Controls.confirms([("AXButton", nil), window]))
        // 存储面板等确认框内的文本框，回车会执行默认按钮。
        #expect(Controls.confirms([("AXTextField", nil), ("AXSheet", nil), window]))
        #expect(Controls.confirms([("AXTextField", nil), ("AXWindow", "AXDialog")]))
        #expect(Controls.confirms([("AXWindow", "AXDialog")]))
        #expect(!Controls.confirms([]))
        for role in ["AXTextArea", "AXTextField", "AXWebArea", "AXGroup", "AXWindow", nil] {
            #expect(!Controls.confirms([(role, nil), window]))
        }
    }

    // 手机应用栏与 Mac 的 Dock 顺序一致，Dock 中没有的应用排在最后并保持原有先后。
    @Test func runningAppsFollowDockOrder() {
        func entry(_ bundle: String, _ pid: pid_t) -> RunningApps.Entry {
            .init(bundle: bundle, name: bundle, pid: pid, front: false)
        }
        let running = [entry("helper", 1), entry("chrome", 2), entry("finder", 3), entry("other", 4), entry("xcode", 5)]
        let dock = ["finder", "mail", "xcode", "chrome", "xcode"]
        #expect(DockOrder.sort(running, by: dock).map(\.bundle) == ["finder", "xcode", "chrome", "helper", "other"])
        #expect(DockOrder.sort(running, by: []) == running)
    }

    // #14 G04 后台主机发出激活请求后，系统仍可能把焦点留在原应用。
    @MainActor @Test func backgroundActivationRecoversOnlyWhileUnconfirmed() async {
        var attempts = 0
        var waits = 0
        let switched = await ActivationCheck.confirm(matches: { attempts == 1 && waits >= 5 },
            recover: { attempts += 1 }, pause: { waits += 1 })
        #expect(switched && attempts == 1)
        let active = await ActivationCheck.confirm(matches: { true },
            recover: { attempts += 1 }, pause: {})
        #expect(active && attempts == 1)
        let cancelled = await ActivationCheck.confirm(matches: { false },
            recover: { attempts += 1 }, pause: { throw CancellationError() })
        #expect(!cancelled && attempts == 1)
        let refused = await ActivationCheck.confirm(matches: { false },
            recover: { attempts += 1 }, pause: {})
        #expect(!refused && attempts == 2)
    }

    // #14 G04 激活请求被接受后仍需等目标窗口成为焦点，取消和超时不得报成功。
    @MainActor @Test func activationNeedsConfirmedFocus() async {
        var waits = 0
        let delayed = await ActivationCheck.confirm(matches: { waits == 3 }, pause: { waits += 1 })
        #expect(delayed && waits == 3)
        let failed = await ActivationCheck.confirm(matches: { false }, pause: { waits += 1 })
        #expect(!failed)
        let cancelled = await ActivationCheck.confirm(matches: { false }, pause: { throw CancellationError() })
        #expect(!cancelled)
    }

    @Test func navigationFramesExcludeLabelsAndClippedRows() throws {
        let square = CGRect(x: 8, y: 51, width: 36, height: 36)
        #expect(Controls.iconFrame(square, labelX: nil) == square)
        let tab = CGRect(x: 212, y: 11, width: 42, height: 31)
        #expect(Controls.iconFrame(tab, labelX: nil)?.midX == tab.midX)
        var row = CGRect(x: 10, y: 61, width: 285, height: 39)
        let icon = try #require(Controls.iconFrame(row, labelX: 53))
        #expect(icon.maxX < 53 && icon.midY == row.midY && row.contains(icon))
        #expect(Controls.iconFrame(row, labelX: nil) == nil)
        row.size.height = 1
        #expect(Controls.iconFrame(row, labelX: 53) == nil)
    }

    // #14 G09–G12 仅从当前共享显示器的按钮中心取轮廓。亮暗主题、负原点与 Retina 缩放。
    @Test func navigationGlyphsStayInsideSharedButtons() throws {
        let bounds = CGRect(x: -120, y: 10, width: 120, height: 80)
        let frame = CGRect(x: -110, y: 30, width: 36, height: 36)
        var buffer: CVPixelBuffer?
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        try #require(CVPixelBufferCreate(nil, 240, 160, format, nil, &buffer) == kCVReturnSuccess)
        let image = try #require(buffer)
        var masks = [Data]()
        for dark in [true, false] {
            CVPixelBufferLockBaseAddress(image, [])
            let plane = try #require(CVPixelBufferGetBaseAddressOfPlane(image, 0))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
            memset(plane, dark ? 16 : 235, stride * 160)
            for y in 59..<93 {
                memset(plane.advanced(by: y * stride + 40), dark ? 235 : 16, 6)
            }
            CVPixelBufferUnlockBaseAddress(image, [])
            let result = NavigationGlyph.read(image, bounds: bounds, buttons: [
                "home": frame, "blank": frame.offsetBy(dx: 50, dy: 0), "outside": frame.offsetBy(dx: -12, dy: 0)
            ])
            #expect(Set(result.keys) == ["home"])
            let mask = try #require(result["home"])
            #expect(mask.count == 57 * 57 && mask.count(where: { $0 == 255 }) == 34 * 6)
            #expect(mask[28 * 57 + 13] == 255 && mask[28 * 57 + 45] == 0)
            masks.append(mask)
        }
        #expect(masks.first == masks.last)
    }

    // #14 G12 同一 Claude 窗口一次扫描超限会清空刚发布的导航，点击仍必须重新核对。
    @Test func navigationToleratesOneIncompleteScanOnlyForSameWindow() throws {
        var feed = NavigationFeed()
        let window = AXUIElementCreateApplication(getpid())
        let item = NavigationItem(id: "chat", label: "Chat", selected: true)
        let ready = Controls(window: window, items: [item], buttons: ["chat": window])
        let incomplete = Controls(window: window, reason: .scanLimit)
        let first = feed.publish(ready)
        let press = NavigationPress(token: try #require(first).token, id: "chat")
        let transient = feed.publish(incomplete)
        #expect(transient == nil)
        #expect(feed.perform(press, fresh: incomplete) { _ in Issue.record("stale"); return true } == .stale)
        let recovered = feed.publish(ready)
        #expect(recovered == nil)
        #expect(feed.perform(press, fresh: ready) { _ in true } == .performed)
        let once = feed.publish(incomplete)
        let twice = feed.publish(incomplete)
        #expect(once == nil && twice?.reason == .scanLimit)
        _ = feed.publish(ready)
        let other = feed.publish(Controls(window: AXUIElementCreateSystemWide(), reason: .scanLimit))
        #expect(other?.reason == .scanLimit)
        _ = feed.publish(ready)
        let forced = feed.publish(incomplete, force: true)
        #expect(forced?.reason == .scanLimit)
    }

    // #14 G12 恢复控制后即使窗口完全未变，也要重发导航并使先前的令牌失效。
    @Test func navigationRestoresSameWindowAfterViewOnly() throws {
        var feed = NavigationFeed()
        let controls = Controls(window: nil, items: [NavigationItem(id: "home", label: "Home", selected: false)])
        let first = feed.publish(controls)
        let initial = try #require(first)
        let duplicate = feed.publish(controls)
        #expect(duplicate == nil)
        feed.suspend()
        let result = feed.publish(controls)
        let restored = try #require(result)
        #expect(restored.items == initial.items)
        #expect(restored.token != initial.token)
    }

    // 侧边栏按钮不受其余导航扫描不完整影响，位置变化要重发，状态变化后旧点按作废。
    @Test func sidebarToggleWorksWithoutOtherControls() throws {
        for name in ["Hide sidebar", "Show sidebar", "Seitenleiste ausblenden", "Masquer la barre latérale", "サイドバーを表示", "사이드바 숨기기", "隐藏侧边栏"] {
            #expect(SidebarToggle.identify(name))
        }
        #expect(!SidebarToggle.identify("New session") && !SidebarToggle.identify("Search"))
        let window = AXUIElementCreateApplication(getpid()), screen = CGRect(x: -100, y: 0, width: 1000, height: 500)
        func controls(_ label: String, x: CGFloat = 0, reason: NavigationEmptyReason? = .scanLimit) -> Controls {
            var result = Controls(window: window, reason: reason)
            result.sidebar = SidebarToggle(label: label, frame: CGRect(x: x, y: 50, width: 50, height: 25))
            result.buttons[SidebarToggle.id] = window
            return result
        }
        var feed = NavigationFeed()
        let first = feed.publish(controls("Hide sidebar"), force: true, screen: screen)
        #expect(first?.sidebar?.frame == CGRect(x: 0.1, y: 0.1, width: 0.05, height: 0.05))
        let press = NavigationPress(token: try #require(first).token, id: SidebarToggle.id)
        #expect(feed.perform(press, fresh: controls("Hide sidebar", reason: .noMatches)) { _ in true } == .performed)
        #expect(feed.perform(press, fresh: controls("Show sidebar")) { _ in Issue.record("stale"); return true } == .stale)
        #expect(feed.perform(press, fresh: Controls(window: window)) { _ in Issue.record("gone"); return true } == .stale)
        let moved = feed.publish(controls("Hide sidebar", x: 100), force: false, screen: screen)
        #expect(moved?.sidebar?.frame.minX == 0.2)
    }

    // Claude 内置浏览器的后台标签页排在主界面之前，曾被当作主界面读取，映射栏因此消失。
    @Test func navigationIgnoresPagesOpenedInTheBuiltInBrowser() {
        let tab = CGRect(x: 242, y: 31, width: 1024, height: 768), main = CGRect(x: 242, y: 31, width: 2318, height: 1320)
        #expect(Controls.mainPages([tab, tab, main]) == [2])
        #expect(Controls.mainPages([main]) == [0])
        #expect(Controls.mainPages([]).isEmpty)
    }

    @Test(arguments: [("Show sidebar", true), ("Hide sidebar", false), ("显示侧边栏", true), ("隐藏侧边栏", false), ("显示/隐藏侧边栏", false),
                      ("サイドバーを表示", true), ("サイドバーを非表示", false), ("사이드바 숨기기", false), ("Seitenleiste einblenden", true), ("Toggle sidebar", false)])
    func sidebarNameTellsWhetherItIsCollapsed(name: String, collapsed: Bool) {
        #expect(SidebarToggle(label: name, frame: .zero).collapsed == collapsed)
    }

    /// 模拟应用：折叠时只剩侧边栏按钮，切换模式后选中项随之变化。
    @MainActor private final class FakeSidebar {
        let window = AXUIElementCreateApplication(getpid())
        let elements = ["sidebar": AXUIElementCreateApplication(1), "chat": AXUIElementCreateApplication(2), "code": AXUIElementCreateApplication(3)]
        var collapsed = true, selected = "chat", missing = Set<String>(), pressed: [String] = []

        func scan() -> Controls {
            var result = Controls(window: window, reason: collapsed ? .noMatches : nil)
            result.app = "claude"
            result.sidebar = SidebarToggle(label: collapsed ? "Show sidebar" : "Hide sidebar", frame: .zero)
            result.buttons["sidebar"] = elements["sidebar"]
            guard !collapsed else { return result }
            for id in ["chat", "code"] where !missing.contains(id) {
                result.items.append(NavigationItem(id: id, label: id, selected: id == selected))
                result.buttons[id] = elements[id]
            }
            return result
        }

        func press(_ element: AXUIElement) -> Bool {
            guard let id = elements.first(where: { $0.value == element })?.key else { return false }
            pressed.append(id)
            if id == "sidebar" { collapsed.toggle() } else { selected = id }
            return true
        }
    }

    @MainActor @Test func collapsedSidebarKeepsItsButtonsAcrossRestarts() throws {
        let app = FakeSidebar()
        var stored: Data?
        let memory = NavigationMemory(load: { nil }, save: { stored = $0 })
        #expect(memory.recall(app.scan()).items.isEmpty)
        app.collapsed = false
        let glyph = Data(repeating: 1, count: 48 * 48)
        memory.remember(app.scan(), glyphs: ["chat": glyph])
        memory.remember(app.scan())
        app.collapsed = true
        let restarted = NavigationMemory(load: { stored })
        let recalled = restarted.recall(app.scan())
        #expect(recalled.items.map(\.id) == ["chat", "code"] && recalled.recalled && recalled.reason == nil)
        #expect(restarted.glyphs(for: recalled) == ["chat": glyph])
        // 侧边栏展开但没有可识别的按钮时，不能用旧记录代替。
        app.collapsed = false
        app.missing = ["chat", "code"]
        var empty = app.scan()
        empty.reason = .noMatches
        #expect(restarted.recall(empty).items.isEmpty)

        app.collapsed = true
        var feed = NavigationFeed()
        let published = feed.publish(recalled)
        let token = try #require(published).token
        #expect(feed.recalled(NavigationPress(token: token, id: "code")) != nil)
        #expect(feed.recalled(NavigationPress(token: token, id: SidebarToggle.id)) == nil)
        #expect(feed.recalled(NavigationPress(token: UUID(), id: "code")) == nil)
    }

    @MainActor @Test func recalledButtonOpensSidebarPressesAndCollapsesAgain() async {
        func run(_ app: FakeSidebar) async -> (Controls?, [NavigationResult]) {
            var results: [NavigationResult] = []
            let settled = await RecalledPress(id: "code", window: app.window, scan: { app.scan() }, press: { app.press($0) },
                                              pause: {}, report: { results.append($0) }).run()
            return (settled, results)
        }
        let app = FakeSidebar()
        let (settled, results) = await run(app)
        #expect(app.pressed == ["sidebar", "code", "sidebar"] && app.collapsed && results == [.performed])
        #expect(settled?.items.first { $0.id == "code" }?.selected == true)

        // 按钮已不存在时如实返回，并恢复折叠。
        let changed = FakeSidebar()
        changed.missing = ["code"]
        let (left, stale) = await run(changed)
        #expect(left?.items.map(\.id) == ["chat"])
        #expect(changed.pressed == ["sidebar", "sidebar"] && changed.collapsed && stale == [.stale])

        // 用户已在 Mac 上展开时只点按，不替用户折叠。
        let open = FakeSidebar()
        open.collapsed = false
        let (_, direct) = await run(open)
        #expect(open.pressed == ["code"] && !open.collapsed && direct == [.performed])
    }

    @Test func navigationRepliesDistinguishChangedControlsAndFailedPresses() throws {
        var feed = NavigationFeed()
        let button = AXUIElementCreateApplication(getpid())
        let item = NavigationItem(id: "home", label: "Home", selected: false)
        let controls = Controls(window: button, items: [item], buttons: ["home": button])
        let initial = feed.publish(controls)
        let press = NavigationPress(token: try #require(initial).token, id: "home")
        #expect(feed.perform(press, fresh: controls) { _ in true } == .performed)
        #expect(feed.perform(press, fresh: controls) { _ in false } == .failed)
        let blank = Controls(window: nil, reason: .unsupportedApp)
        #expect(feed.perform(press, fresh: blank) { _ in Issue.record("stale press"); return true } == .stale)
        feed.suspend()
        #expect(feed.perform(press, fresh: controls) { _ in Issue.record("expired press"); return true } == .stale)
        let first = feed.publish(blank)
        let second = feed.publish(Controls(window: nil, reason: .noFocusedWindow))
        #expect(first?.reason == .unsupportedApp && second?.reason == .noFocusedWindow)
    }

    // #14 F01、F03 在系统事件投递前检查真实双击计数、坐标和左右键隔离。
    @MainActor @Test func clickPacketsProduceOneDoubleClickAtOriginalPosition() throws {
        let screen = CGRect(x: -1600, y: 40, width: 1600, height: 1000)
        var clock = 0.0
        var sent = [CGEvent]()
        let input = RemoteInput(post: { sent.append($0) }, now: { clock })
        var sequence = ClickSequence()
        func click(_ x: Double, button: Int = 0) throws {
            clock += min(0.1, NSEvent.doubleClickInterval / 2)
            let events = sequence.click(at: CGPoint(x: x, y: 0.5), time: clock,
                                        size: CGSize(width: 800, height: 500), button: button)
            for event in events {
                let packet = try event.packet()
                let received = try JSONDecoder().decode(DesktopInput.self, from: packet.dropFirst())
                input.handle(received, in: screen)
            }
        }
        try click(0.50)
        try click(0.505)
        try click(0.50)
        try click(0.55)
        try click(0.55, button: 1)
        try click(0.55)
        #expect(sent.map { $0.getIntegerValueField(.mouseEventClickState) } == [1,1,2,2,1,1,1,1,1,1,1,1])
        #expect(sent.prefix(4).allSatisfy { $0.location == CGPoint(x: -800, y: 540) })
        #expect(sent.suffix(4).map(\.type) == [.rightMouseDown, .rightMouseUp, .leftMouseDown, .leftMouseUp])
        #expect(input.release().buttons == 0)
    }

    // #14 I05、F04 按真实协议解包，用负原点屏幕核对跨分栏滚动、横纵轴与小数余量。
    @MainActor @Test func wheelPacketsKeepAnchorAndPixelDeltas() throws {
        let screen = CGRect(x: -1600, y: 40, width: 1600, height: 1000)
        var sent = [CGEvent]()
        let input = RemoteInput(post: { sent.append($0) }, now: { 0 })
        for _ in 0..<8 {
            let event = DesktopInput(t: "scroll", x: 0.505, y: 0.5, dx: -0.25, dy: 1.5)
            let packet = try event.packet()
            input.handle(try JSONDecoder().decode(DesktopInput.self, from: packet.dropFirst()), in: screen)
        }
        #expect(sent.count == 8)
        #expect(sent.allSatisfy { $0.type == .scrollWheel && $0.location == CGPoint(x: -792, y: 540) })
        #expect(sent.reduce(0) { $0 + $1.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) } == 12)
        #expect(sent.reduce(0) { $0 + $1.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) } == -2)
    }

    @Test func coordinateAndKeyboardMapping() {
        let frame = CGRect(x: -1280, y: 20, width: 1280, height: 800)
        #expect(InputMapping.position(.pointer("move", CGPoint(x: 0.5, y: 0.25)), bounds: frame) == CGPoint(x: -640, y: 220))
        #expect(InputMapping.position(.pointer("move", CGPoint(x: 1, y: 1)), bounds: frame) == CGPoint(x: -1, y: 819))
        #expect(InputMapping.position(.pointer("move", CGPoint(x: -1, y: 0)), bounds: frame) == nil)
        #expect(InputMapping.key(40) == 36)
        #expect(InputMapping.key(41) == 53)
        #expect(InputMapping.key(42) == 51)
        #expect(InputMapping.key(43) == 48)
        #expect(InputMapping.key(80) == 123)
        #expect(InputMapping.key(9999) == nil)
        #expect(InputMapping.modifiers(9) == [.maskCommand, .maskShift])
    }

    // #14 C11、F02、F09 静默或切屏已松开输入后，原来的抬起事件不能再次投递。
    @MainActor @Test func delayedReleaseCannotRepeatAForcedKeyUpOrMouseUp() {
        var events: [CGEvent] = []
        let input = RemoteInput(post: { events.append($0) }, now: { 0 })
        let bounds = CGRect(x: -800, y: 20, width: 800, height: 600)
        let tab = DesktopInput.key(43, mods: 1)
        input.handle(tab[0], in: bounds)
        input.handle(.pointer("down", .zero, button: 1), in: bounds)
        input.handle(.pointer("drag", CGPoint(x: 0.25, y: 0.5), button: 1), in: bounds)
        input.release()
        input.handle(tab[1], in: bounds)
        input.handle(.pointer("up", .zero, button: 1), in: bounds)
        input.release()
        #expect(events.map(\.type) == [.keyDown, .rightMouseDown, .rightMouseDragged, .keyUp, .rightMouseUp])
        #expect(events.last?.location == CGPoint(x: -600, y: 320))
        events.removeAll()
        input.handle(tab[0], in: bounds)
        for event in tab { input.handle(event, in: bounds) }
        #expect(events.map(\.type) == [.keyDown, .keyDown, .keyUp])
    }

    @MainActor @Test func disconnectReleasesAllHeldInputsOnce() {
        var types: [CGEventType] = []
        let input = RemoteInput(post: { types.append($0.type) }, now: { 0 })
        let frame = CGRect(x: 0, y: 0, width: 640, height: 400)
        input.handle(DesktopInput.key(43)[0], in: frame)
        input.handle(.pointer("down", .zero), in: frame)
        input.handle(.pointer("drag", CGPoint(x: 0.3, y: 0.2)), in: frame)
        input.release()
        input.release()
        #expect(types == [.keyDown, .leftMouseDown, .leftMouseDragged, .keyUp, .leftMouseUp])
    }
}

@Suite struct SelectionTests {
    @Test func viewOnlyNeverReadsAndRejectionsReturnNoContent() {
        var calls = 0
        // #14 读取期间本机焦点换到未共享屏幕，回复不能携带已经取到的正文。
        var visible = true
        #expect(SelectionReply.read(allowed: visible) { visible = false; return "private" } == .unavailable)
        let denied = SelectionReply.read(allowed: false) { calls += 1; return "sensitive" }
        #expect(calls == 0 && denied == .unavailable)
        #expect(denied.message(id: 1) == .selection(requestID: 1, result: "unavailable", text: nil))
        #expect(SelectionReply.read(allowed: true) { "" } == .unavailable)
        #expect(SelectionReply.read(allowed: true) { nil } == .unavailable)
    }

    @Test func exactBytesAndMultilineWhitespaceArePreserved() {
        let text = "  你好\n" + String(repeating: "a", count: DesktopInput.textByteLimit - 9)
        let allowed = SelectionReply.read(allowed: true) { text }
        #expect(allowed.message(id: 3) == .selection(requestID: 3, result: "text", text: text))
        let oversized = SelectionReply.read(allowed: true) { text + "文" }
        #expect(oversized == .oversized)
        #expect(oversized.message(id: 3) == .selection(requestID: 3, result: "oversized", text: nil))
    }
}

@MainActor @Suite struct StopShortcutTests {
    @Test func hotKeyOnlyExistsDuringConnection() {
        var press: (() -> Void)?
        var registrations = 0, removals = 0, stops = 0
        let key = StopShortcut(register: { fire in
            registrations += 1
            press = fire
            return { removals += 1 }
        }, stop: { stops += 1 })
        key.update(busy: false)
        #expect(!key.available && registrations == 0)
        key.update(busy: true)
        key.update(busy: true)
        press?()
        #expect(key.available && registrations == 1 && stops == 1)
        key.update(busy: false)
        key.update(busy: false)
        press?()
        #expect(!key.available && removals == 1 && stops == 1)
    }

    @Test func conflictIsReportedAndRetriedOnNextConnection() {
        var attempts = 0
        let key = StopShortcut(register: { _ in
            attempts += 1
            if attempts == 1 { return nil }
            return {}
        }, stop: {})
        key.update(busy: true)
        #expect(!key.available)
        key.update(busy: false)
        key.update(busy: true)
        #expect(key.available && attempts == 2)
        key.update(busy: false)
    }
}

extension InputTests {
    @Test func cursorUsesSharedScreenAndDoesNotEchoStaleOrOffscreenPositions() throws {
        var cursor = CursorReport()
        let now = ContinuousClock.now
        let bounds = CGRect(x: -1440, y: -100, width: 1440, height: 900)
        let point = CGPoint(x: -720, y: 125)
        let sample = cursor.change(at: point, bounds: bounds, now: now)
        let first = try #require(sample)
        #expect(first.x == 0.5 && first.y == 0.25)
        let stationary = cursor.change(at: point, bounds: bounds, now: now)
        #expect(stationary == nil)
        cursor.posted(4, at: now)
        let early = cursor.change(at: point, bounds: bounds, now: now + .milliseconds(20))
        #expect(early == nil)
        let moved = cursor.change(at: .zero, bounds: bounds, now: now + .milliseconds(75))
        let left = try #require(moved)
        #expect(left.visible == false && left.x == nil && left.sequence == 4)
        let outside = cursor.change(at: CGPoint(x: 55, y: 18), bounds: bounds, now: now + .seconds(1))
        #expect(outside == nil)
    }
}

@Suite struct CaretTests {
    @Test func movementIsBoundToTheOriginalEditorUntilExplicitRetry() {
        var caret = CaretBinding<Int>()
        var target: Int? = 1
        var sent: [DesktopInput] = []
        func handle(_ event: DesktopInput, allowed: Bool = true) -> String? {
            caret.handle(event, allowed: allowed, focus: { _ in target }, send: { sent.append($0) })
        }
        let begin = DesktopInput(t: "caret", kind: "begin", t0: 11)
        let step = DesktopInput(t: "caret", kind: "word", code: -2, down: true, t0: 11)
        #expect(handle(begin) == "ready")
        #expect(handle(step) == nil)
        #expect(sent.map(\.code) == [80, 80, 80, 80])
        #expect(sent.map(\.down) == [true, false, true, false])
        #expect(sent.allSatisfy { $0.mods == 5 })
        target = 2
        #expect(handle(step) == "changed")
        target = 1
        #expect(handle(step) == "changed")
        #expect(handle(begin, allowed: false) == "unavailable")
        target = nil
        #expect(handle(begin) == "unavailable")
        #expect(sent.count == 4)
    }

    @Test func stalePacketsCannotMoveOrReleaseANewEditor() {
        var caret = CaretBinding<Int>()
        var sent: [DesktopInput] = []
        func apply(_ id: Int, _ kind: String, count: Int = 1) -> String? {
            let step = DesktopInput(t: "caret", kind: kind, code: count, down: false, mods: 15, t0: id)
            return caret.handle(step, allowed: true, focus: { _ in 1 }, send: { sent.append($0) })
        }
        #expect(apply(2, "begin") == "ready")
        #expect(apply(1, "end") == nil)
        #expect(apply(1, "character") == "changed")
        #expect(apply(2, "line") == nil)
        #expect(apply(2, "word", count: 5) == "changed")
        #expect(sent.map(\.code) == [79, 79])
        #expect(sent.map(\.mods) == [8, 8])
    }
}
