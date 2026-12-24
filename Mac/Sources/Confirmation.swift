import Foundation

/// 附着在窗口上的确认框不阻塞主线程，等待期间主机状态可能已经变化。同一时间只处理一个确认，
/// 用户确认后先复核条件再执行，条件已不成立的操作直接作废。
@MainActor final class Confirmation {
    private(set) var pending = false

    /// 保存面板这类没有确认条件的附着表单同样只开一个。
    func exclusive(_ body: () async -> Void) async {
        guard !pending else { return }
        pending = true
        defer { pending = false }
        await body()
    }

    @discardableResult
    func run(valid: () -> Bool, ask: () async -> Bool, perform: () async -> Void) async -> Bool {
        guard !pending, valid() else { return false }
        pending = true
        defer { pending = false }
        guard await ask(), valid() else { return false }
        await perform()
        return true
    }
}
