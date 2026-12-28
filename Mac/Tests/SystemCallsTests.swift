import Foundation
import ServiceManagement
import Synchronization
import Testing

final class LoginEvents: Sendable {
    private let events = Mutex([String]())
    var all: [String] { events.withLock { $0 } }
    func add(_ event: String) { events.withLock { $0.append(event) } }

    func login(_ status: SMAppService.Status) -> LoginItem {
        LoginItem(status: { status }, register: { self.add("on") }, unregister: { self.add("off") })
    }
}

/// #76 等待系统服务或用户输入密码时主线程停住，整个 App 失去响应。
@MainActor struct SystemCallsTests {
    // 系统迟迟不回应。只有主线程仍能运行，下面的 signal 才赶得上。
    @Test func mainThreadKeepsRunningWhileLoginStatusIsPending() async throws {
        let (asked, ask) = AsyncStream.makeStream(of: Void.self)
        let reply = DispatchSemaphore(value: 0)
        let login = LoginItem(status: {
            ask.yield()
            return reply.wait(timeout: .now() + 2) == .success ? .enabled : .notFound
        }, register: {}, unregister: {})
        let answer = Task { try await login.enabled() }
        for await _ in asked { break }
        reply.signal()
        #expect(try await answer.value)
    }

    // 命令等到主线程写出文件才成功，相当于密码框一直开着。
    @Test func mainThreadKeepsRunningWhileScriptWaits() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let script = Task {
            try await Script.run("do shell script \"for i in $(seq 20); do [ -e '\(file.path)' ] && exit 0; sleep 0.1; done; exit 1\"")
        }
        try await Task.sleep(for: .milliseconds(200))
        try Data().write(to: file)
        try await script.value
    }

    // 退出时等到系统真正处理完，刚改的登录项才会生效，卸载也不会只做一半。
    @Test func quittingWaitsForCallsInProgress() async throws {
        let calls = UnfinishedCalls(), log = LoginEvents()
        #expect(calls.settle() == nil)
        let (asked, ask) = AsyncStream.makeStream(of: Void.self)
        let reply = DispatchSemaphore(value: 0)
        let login = LoginItem(status: {
            ask.yield()
            return reply.wait(timeout: .now() + 2) == .success ? .notRegistered : .enabled
        }, register: { log.add("on") }, unregister: {})
        let change = Task { try await calls.run { try await login.set(true) } }
        for await _ in asked { break }
        let settled = try #require(calls.settle())
        let quit = Task { await settled.value; log.add("quit") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.all.isEmpty)
        reply.signal()
        await quit.value
        #expect(log.all == ["on", "quit"])
        _ = try await change.value
        #expect(calls.settle() == nil)
    }

    // 失败或取消同样算结束，不能让退出一直等下去。
    @Test func quittingDoesNotWaitForFailedCalls() async {
        let calls = UnfinishedCalls()
        await #expect(throws: CancellationError.self) { try await calls.run { throw CancellationError() } }
        #expect(calls.settle() == nil)
    }

    @Test func scriptTellsCancellationFromFailure() async {
        await #expect(throws: CancellationError.self) { try await Script.run("error number -128") }
        let failure = await #expect(throws: NSError.self) { try await Script.run("do shell script \"echo denied >&2; exit 7\"") }
        #expect(failure?.code == 7 && failure?.localizedDescription == "denied")
    }

    @Test(arguments: [
        (SMAppService.Status.notRegistered, true, ["on"], false), (.notRegistered, false, [], false),
        (.enabled, false, ["off"], false), (.enabled, true, [], false), (.requiresApproval, true, [], true),
    ]) func loginToggleFollowsSystemStatus(status: SMAppService.Status, enabled: Bool, events: [String], needsApproval: Bool) async throws {
        let log = LoginEvents()
        #expect(try await log.login(status).set(enabled) == needsApproval)
        #expect(log.all == events)
    }
}
