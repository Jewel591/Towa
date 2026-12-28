import Foundation

/// 有些系统调用要等另一个系统服务回应，或等用户输入密码，可能停上几秒到几分钟。
/// 它们在单独的队列上依次执行，主线程只等结果。
actor SystemCalls {
    private let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    init(label: String) { queue = DispatchSerialQueue(label: label) }

    func run<T: Sendable>(_ work: @Sendable () throws -> T) rethrows -> T { try work() }
}

/// 退出前必须等完的系统操作。中途退出会留下只做了一半的卸载，或让刚改的登录项没有生效。
@MainActor final class UnfinishedCalls {
    private var pending: [UUID: Task<Void, Never>] = [:]

    func run<T: Sendable>(_ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let id = UUID()
        let task = Task { try await work() }
        pending[id] = Task { _ = await task.result }
        defer { pending[id] = nil }
        return try await task.value
    }

    /// 没有进行中的操作时返回空。
    func settle() -> Task<Void, Never>? {
        guard !pending.isEmpty else { return nil }
        return Task { [calls = Array(pending.values)] in
            for call in calls { await call.value }
        }
    }
}

/// 执行 AppleScript。提权命令的密码框以 Towa 的名义显示，用户取消时抛出 `CancellationError`。
enum Script {
    private static let calls = SystemCalls(label: "Towa.script")

    static func administrator(_ command: String) -> String {
        let literal = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "do shell script \"\(literal)\" with administrator privileges"
    }

    static func run(_ source: String) async throws {
        try await calls.run {
            guard let script = NSAppleScript(source: source) else { throw CocoaError(.executableLoad) }
            var failure: NSDictionary?
            script.executeAndReturnError(&failure)
            guard let failure else { return }
            let code = failure[NSAppleScript.errorNumber] as? Int ?? -1
            if code == -128 { throw CancellationError() }
            let message = failure[NSAppleScript.errorMessage] as? String
            throw NSError(domain: NSOSStatusErrorDomain, code: code,
                          userInfo: message.map { [NSLocalizedDescriptionKey: $0] } ?? [:])
        }
    }
}
