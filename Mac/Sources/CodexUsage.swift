import AppKit
import Security

/// 仅在 Mac 允许、已授权控制并且客户端正在运行时查询。只把周期和使用比例发到手机。
struct CodexUsageSource: Sendable {
    var running: @MainActor @Sendable () -> URL?
    var read: @Sendable (URL) async -> CodexUsage?

    static let local = Self(running: {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first?.bundleURL
    }, read: { app in
        await Task.detached(priority: .utility) { query(app) }.value
    })

    private struct Report: Decodable {
        struct Bucket: Decodable {
            let limitId: String?
            let primary, secondary: CodexUsage?
        }
        let rateLimits: Bucket?
        let rateLimitsByLimitId: [String: Bucket]?
    }

    static func decode(_ data: Data, now: Date) -> CodexUsage? {
        guard let report = try? JSONDecoder().decode(Report.self, from: data) else { return nil }
        let bucket = report.rateLimitsByLimitId?["codex"] ?? report.rateLimits
        guard let bucket, bucket.limitId == "codex" else { return nil }
        // 标题只有一行空间，显示已用比例最高的有效周期。
        return [bucket.primary, bucket.secondary].compactMap { $0 }.filter { $0.valid(at: now) }
            .max { $0.usedPercent < $1.usedPercent }
    }

    private static func query(_ app: URL) -> CodexUsage? {
        let exe = app.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        var code: SecStaticCode?
        var rule: SecRequirement?
        let requirement = #"anchor apple generic and identifier "codex" and certificate leaf[subject.OU] = "2DC432GLL2""#
        guard SecStaticCodeCreateWithPath(exe as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule,
              SecStaticCodeCheckValidity(code, [], rule) == errSecSuccess else { return nil }

        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = exe
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 12, execute: timeout)
            defer { try? input.fileHandleForWriting.close() }
            func send(_ json: String) throws {
                try input.fileHandleForWriting.write(contentsOf: Data((json + "\n").utf8))
            }
            try send(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"towa","version":"1.0"},"capabilities":{}}}"#)
            var bytes = Data()
            while bytes.count < 262_144 {
                let chunk = output.fileHandleForReading.availableData
                guard !chunk.isEmpty else { return nil }
                bytes.append(chunk)
                while let end = bytes.firstIndex(of: 10) {
                    let line = bytes[..<end]
                    bytes.removeSubrange(...end)
                    guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let id = message["id"] as? Int else { continue }
                    guard let result = message["result"] as? [String: Any] else { return nil }
                    if id == 1 {
                        try send(#"{"method":"initialized"}"#)
                        try send(#"{"id":2,"method":"account/rateLimits/read"}"#)
                    } else if id == 2 {
                        return decode(try JSONSerialization.data(withJSONObject: result), now: Date())
                    }
                }
            }
        } catch { return nil }
        return nil
    }
}

@MainActor final class UsageFeed {
    private let source: CodexUsageSource
    private var task: Task<Void, Never>?
    private var current: URL?
    private var next: ContinuousClock.Instant?
    private var value: CodexUsage?

    init(source: CodexUsageSource) { self.source = source }

    func update(enabled: Bool, at time: ContinuousClock.Instant, now: Date, publish: @escaping (CodexUsage?) -> Void) {
        let app = enabled ? source.running() : nil
        if app != current {
            task?.cancel()
            task = nil
            current = app
            next = nil
            if value != nil { value = nil; publish(nil) }
        }
        guard let app else { return }
        if let value, !value.valid(at: now) {
            self.value = nil
            next = nil
            publish(nil)
        }
        guard task == nil, next.map({ time >= $0 }) ?? true else { return }
        next = time + .seconds(120)
        task = Task { [weak self, source] in
            let result = await source.read(app)
            guard let self, !Task.isCancelled else { return }
            task = nil
            guard value != result else { return }
            value = result
            publish(result)
        }
    }
}
