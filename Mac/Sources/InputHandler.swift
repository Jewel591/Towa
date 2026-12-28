import AppKit

/// 键鼠、正文、插入点与选区、快捷键，以及向手机同步 Mac 指针位置。
/// 正文成功编号属于连接，由接收循环保存并传入，用于判断依赖正文的回车能否放行。
@MainActor final class InputHandler {
    private unowned let session: any HostSessionState
    private let input: RemoteInput
    private let selection: () -> String?
    private let caretTarget: (String?) -> CaretTarget?
    private let cursorPosition: () -> CGPoint?
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let record: (String) -> Void
    private var caret = CaretBinding<CaretTarget>()
    private var cursor = CursorReport()
    private var cursorTask: Task<Void, Never>?
    private var firstInput = false
    private let autoReturn = AutoReturn()

    init(session: any HostSessionState, input: RemoteInput, selection: @escaping () -> String?,
         caretTarget: @escaping (String?) -> CaretTarget?, cursorPosition: @escaping () -> CGPoint?,
         clock: @escaping @Sendable () -> ContinuousClock.Instant, record: @escaping (String) -> Void) {
        self.session = session
        self.input = input
        self.selection = selection
        self.caretTarget = caretTarget
        self.cursorPosition = cursorPosition
        self.clock = clock
        self.record = record
    }

    /// 新连接重新记录第一次控制事件。
    func begin() { firstInput = false }

    /// 接收循环只从这里取得消息，保证后续操作排在自动回车之后。
    func admit(_ event: DesktopInput) async -> ViewerMessage { await autoReturn.admit(event) }

    /// 焦点可能变化，插入点绑定失效。
    func focusChanged() { caret = CaretBinding() }

    /// 松开已按住的键和鼠标键。cancelDraft 为 false 时保留正在投递的正文。
    @discardableResult func release(cancelDraft: Bool = true) -> (keys: Int, buttons: Int) {
        caret = CaretBinding()
        return input.release(cancelDraft: cancelDraft)
    }

    func stopCursor() {
        cursorTask?.cancel()
        cursorTask = nil
        cursor = CursorReport()
    }

    /// 返回 false 表示投递正文期间连接已结束或失去授权，接收循环随之退出。
    func handle(_ message: ViewerMessage, _ turn: ViewerTurn, postedText: inout Int?) async -> Bool {
        let peer = turn.peer, screen = turn.screen, event = turn.event, tools = turn.workspace
        switch message {
        case .caret(let request):
            guard let id = request.requestID else { return true }
            let status = caret.handle(event, allowed: turn.interactive && tools.permitsFocusedWindow(), focus: caretTarget) { [input] key in
                input.handle(key, in: screen.bounds)
            }
            if let status { peer.control(.caret(requestID: id, status: status)) }
        case .selection(let requestID):
            guard let id = requestID else { return true }
            peer.control(SelectionReply.read(allowed: turn.interactive && tools.permitsFocusedWindow(), using: selection).message(id: id))
        case .text(let text, let requestID, let submit):
            guard let id = requestID else { return true }
            let target = submit == true ? tools.returnTarget() : nil
            var partial = ""
            let posted = await input.insertDraft(text ?? "", interrupted: { batches in
                partial = " completedBatches=\(batches)"
            }) {
                turn.stillInteractive() && tools.permitsFocusedWindow()
            }
            guard session.link === peer, peer.authorized else { return false }
            postedText = posted ? id : nil
            record(posted ? "text posted" : "text rejected" + partial)
            peer.control(.textReceipt(requestID: id, result: posted ? "posted" : "rejected"))
            if posted, let target {
                autoReturn.schedule(for: target, current: tools.returnTarget) {
                    turn.stillInteractive() && tools.permitsFocusedWindow()
                } press: { [input, record] pressed in
                    record(pressed ? "text submitted" : "text submit skipped")
                    guard pressed else { return }
                    for key in DesktopInput.key(40) { input.handle(key, in: screen.bounds) }
                }
            }
        case .cursorSync(let trackpad, let sequence):
            guard turn.interactive, let sequence else { return true }
            syncCursor(trackpad == true, peer: peer, bounds: screen.bounds, sequence: sequence)
        case .macShortcut:
            guard turn.interactive && tools.permitsFocusedWindow() else { return true }
            if !input.performMacShortcut(event, front: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) {
                record("Mac shortcut rejected")
                tools.refreshApps(requested: true)
            }
        case .appShortcut:
            guard turn.interactive && tools.permitsFocusedWindow() else { return true }
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            if !input.performShortcut(event, front: front, bounds: screen.bounds) {
                record("app shortcut rejected")
                tools.refreshApps(requested: true)
            }
        case .pointer, .key, .scroll:
            // 放开已按住的键不依赖焦点，避免本机切屏后修饰键卡住。
            let needsFocus = if case .key(_, let down, _, _) = message { down != false } else { false }
            if turn.interactive && (!needsFocus || tools.permitsFocusedWindow()) {
                if !firstInput { firstInput = true; record("first control event") }
                input.handle(event, in: screen.bounds)
                if case .pointer(_, _, _, _, let sequence?) = message {
                    cursor.posted(sequence, at: clock())
                }
            }
        default:
            break
        }
        return true
    }

    private func syncCursor(_ enabled: Bool, peer: HostLink, bounds: CGRect, sequence: Int) {
        stopCursor()
        guard enabled else { return }
        cursor.sequence = sequence
        cursorTask = Task { [weak self, weak peer] in
            while !Task.isCancelled {
                guard let self, let peer, self.session.link === peer else { return }
                if self.session.canControl, !self.session.displaySwitching, let point = self.cursorPosition(),
                   let update = self.cursor.change(at: point, bounds: bounds, now: self.clock()) {
                    peer.control(.cursor(update))
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
    }
}

/// 正文或回车的落点。
struct ReturnTarget: Equatable {
    var app: pid_t?
    var window: AXUIElement?
    /// 焦点在按钮上或位于确认框内，回车会执行它，而不是提交正文。
    var confirms = false

    /// 读不到窗口时无法确认落点，不按回车。
    func accepts(_ current: Self) -> Bool {
        app != nil && window != nil && app == current.app && window == current.window && !current.confirms
    }
}

/// 正文写入后按一次回车。终端类工具会把紧跟文字的回车当成粘贴内容里的换行，因此稍等再按。
@MainActor final class AutoReturn {
    private let delay: Duration
    private var task: Task<Void, Never>?

    init(delay: Duration = .milliseconds(250)) { self.delay = delay }

    /// 等待期间窗口已变化、失去授权或焦点落在按钮上时放弃，正文保留在原处，由用户决定是否提交。
    func schedule(for target: ReturnTarget, current: @escaping () -> ReturnTarget, permitted: @escaping () -> Bool,
                  press: @escaping (Bool) -> Void) {
        task = Task { [delay] in
            try? await Task.sleep(for: delay)
            press(permitted() && target.accepts(current()))
        }
    }

    func settled() async {
        await task?.value
        task = nil
    }

    /// 切换窗口、暂停与断开会改变回车落点或使它失效，等回车完成后才交出。
    func admit(_ event: DesktopInput) async -> ViewerMessage {
        let message = ViewerMessage(event)
        if message.waitsForReturn { await settled() }
        return message
    }
}

extension ViewerMessage {
    /// 画面反馈与心跳不影响回车落点，立即处理，避免等待期间画面停顿。
    var waitsForReturn: Bool {
        switch self {
        case .ping, .pictureReady, .pictureProgress, .keyframe, .bitrate: false
        default: true
        }
    }
}
