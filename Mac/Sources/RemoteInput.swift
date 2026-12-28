import AppKit
import CoreGraphics
import ApplicationServices

enum InputMapping {
    static func position(_ event: DesktopInput, bounds: CGRect) -> CGPoint? {
        guard let x = event.x, let y = event.y, (0...1).contains(x), (0...1).contains(y) else { return nil }
        return CGPoint(x: bounds.minX + min(x * bounds.width, bounds.width - 1),
                       y: bounds.minY + min(y * bounds.height, bounds.height - 1))
    }

    static func modifierMask(_ flags: NSEvent.ModifierFlags) -> Int {
        (flags.contains(.shift) ? 1 : 0) | (flags.contains(.control) ? 2 : 0)
            | (flags.contains(.option) ? 4 : 0) | (flags.contains(.command) ? 8 : 0)
    }

    static func modifiers(_ mask: Int) -> CGEventFlags {
        var flags: CGEventFlags = []
        if mask & 1 != 0 { flags.insert(.maskShift) }
        if mask & 2 != 0 { flags.insert(.maskControl) }
        if mask & 4 != 0 { flags.insert(.maskAlternate) }
        if mask & 8 != 0 { flags.insert(.maskCommand) }
        return flags
    }

    static func modifier(_ code: CGKeyCode) -> CGEventFlags? {
        switch code {
        case 56, 60: .maskShift
        case 59, 62: .maskControl
        case 58, 61: .maskAlternate
        case 55, 54: .maskCommand
        default: nil
        }
    }

    /// 快照只有修饰键类别。仅在两侧都松开时补发抬起，不猜测按下的是哪一侧。
    static func releasedModifiers(in keys: Set<CGKeyCode>, matching flags: CGEventFlags) -> Set<CGKeyCode> {
        keys.filter { code in
            guard let flag = modifier(code) else { return false }
            return !flags.contains(flag)
        }
    }

    static func key(_ usage: Int) -> CGKeyCode? {
        let codes: [CGKeyCode] = [
            0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6,
            18,19,20,21,23,22,26,28,25,29,36,53,51,48,49,27,24,33,30,42,42,41,39,50,43,47,44,57,
            122,120,99,118,96,97,98,100,101,109,103,111
        ]
        if (4..<(4 + codes.count)).contains(usage) { return codes[usage - 4] }
        return [73:114,74:115,75:116,76:117,77:119,78:121,79:124,80:123,81:125,82:126,
                224:59,225:56,226:58,227:55,228:62,229:60,230:61,231:54][usage]
    }
}

@MainActor final class RemoteInput {
    private var keys = Set<CGKeyCode>()
    private var buttons: [Int: CGPoint] = [:]
    private var lastClick: (CGPoint, Double, Int)?
    private var clicks = 1
    private var carry = CGPoint.zero
    private let post: (CGEvent) -> Void
    private let now: () -> Double
    private let replaceSelection: (String) -> Bool
    private let draftKeyboard: DraftKeyboard?
    private var inputGeneration = 0

    init(post: @escaping (CGEvent) -> Void, now: @escaping () -> Double,
         replaceSelection: @escaping (String) -> Bool = { _ in false }, draftKeyboard: DraftKeyboard? = nil) {
        self.draftKeyboard = draftKeyboard
        self.replaceSelection = replaceSelection
        self.post = post
        self.now = now
    }

    /// 在同一次主线程调用内复核目标并发出完整按键，避免切窗时只发出按下或松开。
    func performShortcut(_ event: DesktopInput, front: String?, bounds: CGRect) -> Bool {
        guard let front, !front.isEmpty, event.msg == front else { return false }
        if let kind = event.kind {
            guard let symbol = DesktopSymbol(rawValue: kind) else { return false }
            return insert(symbol.rawValue)
        }
        guard let usage = event.code, let mods = event.mods, (1...15).contains(mods), InputMapping.key(usage) != nil else { return false }
        for key in DesktopInput.key(usage, mods: mods) { handle(key, in: bounds) }
        return true
    }

    private var heldModifiers: CGEventFlags {
        keys.reduce(into: CGEventFlags()) { flags, code in
            if let flag = InputMapping.modifier(code) { flags.insert(flag) }
        }
    }

    /// 同一次处理内成对发送，已由外接键盘按住的修饰键留给原按键松开。
    func performMacShortcut(_ event: DesktopInput, front: String?) -> Bool {
        guard let kind = event.kind, let action = MacShortcut(rawValue: kind),
              !action.targetsApp || (front != nil && front == event.msg && front != ""),
              let code = InputMapping.key(action.usage) else { return false }
        let flag = InputMapping.modifiers(action.modifier)
        let modifier: CGKeyCode = action == .focusDock ? 59 : 55
        let held = heldModifiers
        let addModifier = !held.contains(flag)
        if addModifier { key(modifier, down: true, flags: held.union(flag)) }
        key(code, down: true, flags: flag)
        key(code, down: false, flags: flag)
        if addModifier { key(modifier, down: false, flags: held) }
        return true
    }

    func handle(_ event: DesktopInput, in bounds: CGRect) {
        switch ViewerMessage(event) {
        case .pointer(let phase, _, _, let button, _):
            guard let p = InputMapping.position(event, bounds: bounds), let kind = phase else { return }
            mouse(kind, at: p, button: button == 1 ? 1 : 0, modifiers: event.mods)
        case .scroll(_, _, let dx, let dy):
            guard let p = InputMapping.position(event, bounds: bounds) else { return }
            func step(_ value: Double) -> CGFloat { min(4096, max(-4096, value)) }
            carry.x += step(dx ?? 0)
            carry.y += step(dy ?? 0)
            let x = Int32(carry.x), y = Int32(carry.y)
            carry.x -= CGFloat(x)
            carry.y -= CGFloat(y)
            guard x != 0 || y != 0 || event.scrollPhase != nil, let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0) else { return }
            if let phase = event.scrollPhase, let momentum = event.momentumPhase {
                scroll.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                scroll.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
                scroll.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum))
            }
            scroll.location = p
            postPointer(scroll, modifiers: event.mods)
        case .key(let usage?, let down?, let mods, _):
            let native = event.virtualKey.flatMap { (0...127).contains($0) ? CGKeyCode($0) : nil }
            guard let code = native ?? InputMapping.key(usage) else { return }
            // 允许硬件键盘长按重复。切屏、暂停或断流已松开时，丢弃迟到的抬起。
            if down { keys.insert(code) }
            else if keys.remove(code) == nil { return }
            let flags = InputMapping.modifier(code) == nil ? InputMapping.modifiers(mods ?? 0) : heldModifiers
            key(code, down: down, flags: flags)
        default: break
        }
    }

    /// AppKit 会把首字符为换行或 Tab 的事件解释为编辑命令，忽略同一事件的剩余文字。
    /// 先为全文找到安全边界，无法分段时只尝试一次选区写入，避免半段输入或重复提交。
    func insert(_ message: String) -> Bool {
        guard !message.isEmpty, message.utf8.count <= DesktopInput.textByteLimit else { return false }
        guard let chunks = Self.textChunks(message) else { return replaceSelection(message) }
        return chunks.allSatisfy { Self.type(Array($0.utf16), post: post) }
    }

    // 会话接收循环等待整条文本，再处理后面的按键。分批期间主线程仍可停止共享或撤权。
    // 进程内编辑器只能在主线程解释事件。正式主机注入支持后台投递的系统键盘。
    struct DraftKeyboard: Sendable {
        let post: @Sendable (CGEvent) -> Void
        let captureFocus: @MainActor @Sendable () -> () -> Bool

        @concurrent func send(_ chunks: ArraySlice<Substring>) async -> Bool {
            for chunk in chunks {
                guard !Task.isCancelled, RemoteInput.type(Array(chunk.utf16), post: post) else { return false }
            }
            return true
        }
    }

    func insertDraft(_ message: String, interrupted: (Int) -> Void = { _ in },
                     permitted: () -> Bool) async -> Bool {
        guard permitted(), !Task.isCancelled else { return false }
        guard let draftKeyboard else { return insert(message) }
        guard !message.isEmpty, message.utf8.count <= DesktopInput.textByteLimit else { return false }
        guard let chunks = Self.textChunks(message) else { return replaceSelection(message) }
        let original = inputGeneration
        // 一批最多 32 对按键。单批无需额外访问辅助功能树，常用符号继续走同步路径。
        let batchSize = 32
        let focused = chunks.count > batchSize ? draftKeyboard.captureFocus() : nil
        var remaining = chunks[...]
        var completed = 0
        while !remaining.isEmpty {
            let batch = remaining.prefix(batchSize)
            guard permitted(), original == inputGeneration, !Task.isCancelled, focused?() != false,
                  await draftKeyboard.send(batch) else {
                interrupted(completed)
                return false
            }
            completed += 1
            remaining = remaining.dropFirst(batch.count)
        }
        return true
    }

    private static func textChunks(_ message: String) -> [Substring]? {
        func canStart(_ index: String.Index) -> Bool {
            let value = message.unicodeScalars[index].value
            return value >= 32 && value != 127
        }
        var start = message.startIndex
        guard canStart(start) else { return nil }
        var chunks: [Substring] = []
        while start < message.endIndex {
            var end = message.utf16.index(start, offsetBy: 20, limitedBy: message.endIndex) ?? message.endIndex
            // 后退到完整字符的开头。连续换行要连同它们前面的普通字符留给下一段。
            while end < message.endIndex && end > start {
                if let boundary = String.Index(end, within: message), canStart(boundary) { break }
                end = message.utf16.index(before: end)
            }
            guard end > start else { return nil }
            chunks.append(message[start..<end])
            start = end
        }
        return chunks
    }

    nonisolated private static func type(_ units: [UniChar], post: (CGEvent) -> Void) -> Bool {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return false }
        for e in [down, up] {
            e.flags = []
            e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            post(e)
        }
        return true
    }

    func voiceKey(_ code: UInt16, down: Bool) {
        guard let flags = WeTypeVoice.flags(for: code),
              let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
        event.type = .flagsChanged
        event.flags = down ? flags : []
        post(event)
    }

    private func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
        e.flags = flags
        post(e)
    }

    func postPointer(_ event: CGEvent, modifiers: Int?) {
        // 旧版与移动端不传快照。显式的 0 则表示控制端已松开全部修饰键。
        if let modifiers {
            let flags = InputMapping.modifiers(modifiers)
            for code in InputMapping.releasedModifiers(in: keys, matching: flags) {
                keys.remove(code)
                key(code, down: false, flags: heldModifiers)
            }
            // 抬起事件异步投递，当前鼠标事件在创建时就可能继承了残留状态。
            event.flags = event.flags.subtracting(InputMapping.modifiers(15)).union(flags)
        }
        post(event)
    }

    private func mouse(_ kind: String, at p: CGPoint, button: Int, modifiers: Int? = nil) {
        let right = button == 1
        let type: CGEventType
        switch kind {
        case "move": type = .mouseMoved
        case "down":
            type = right ? .rightMouseDown : .leftMouseDown
            let time = now()
            if let (prev, stamp, id) = lastClick, prev == p, id == button, time - stamp < NSEvent.doubleClickInterval {
                clicks = 2
                lastClick = nil
            } else { clicks = 1; lastClick = (p, time, button) }
            buttons[button] = p
        case "drag":
            guard buttons[button] != nil else { return }
            buttons[button] = p
            type = right ? .rightMouseDragged : .leftMouseDragged
        case "up":
            guard buttons.removeValue(forKey: button) != nil else { return }
            type = right ? .rightMouseUp : .leftMouseUp
        default: return
        }
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p,
                              mouseButton: right ? .right : .left) else { return }
        if kind != "move" { e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        postPointer(e, modifiers: modifiers)
    }

    @discardableResult
    func release(cancelDraft: Bool = true) -> (keys: Int, buttons: Int) {
        if cancelDraft { inputGeneration &+= 1 }
        let held = (keys.count, buttons.count)
        for code in keys { key(code, down: false, flags: []) }
        keys.removeAll()
        for (id, point) in buttons { mouse("up", at: point, button: id) }
        lastClick = nil
        carry = .zero
        return held
    }
}

struct CursorReport {
    var sequence = 0
    private var postedAt: ContinuousClock.Instant?
    private var previous: CGPoint?
    private var reported = false

    mutating func posted(_ sequence: Int, at time: ContinuousClock.Instant) {
        self.sequence = sequence
        postedAt = time
        reported = false
    }

    mutating func change(at point: CGPoint, bounds: CGRect, now: ContinuousClock.Instant) -> HostMessage.Cursor? {
        // CGEvent.post is asynchronous. Avoid echoing the previous position during a phone drag.
        if let postedAt, now - postedAt < .milliseconds(50) { return nil }
        let inside = bounds.contains(point)
        let location = inside ? point : nil
        if reported && previous == location { return nil }
        previous = location
        reported = true
        var update = HostMessage.Cursor(sequence: sequence, visible: inside)
        if inside {
            update.x = (point.x - bounds.minX) / bounds.width
            update.y = (point.y - bounds.minY) / bounds.height
        }
        return update
    }
}
