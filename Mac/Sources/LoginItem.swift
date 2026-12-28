import ServiceManagement

/// 「登录时打开」由系统登记，用户也可以在系统设置里改动，因此每次都向系统读取，不自行保存。
struct LoginItem: Sendable {
    let status: @Sendable () -> SMAppService.Status
    let register: @Sendable () throws -> Void
    let unregister: @Sendable () throws -> Void
    private let calls = SystemCalls(label: "Towa.login")

    init(status: @escaping @Sendable () -> SMAppService.Status, register: @escaping @Sendable () throws -> Void,
         unregister: @escaping @Sendable () throws -> Void) {
        (self.status, self.register, self.unregister) = (status, register, unregister)
    }

    static func mainApp() -> Self {
        Self(status: { SMAppService.mainApp.status }, register: { try SMAppService.mainApp.register() },
             unregister: { try SMAppService.mainApp.unregister() })
    }

    /// 系统回应慢时会积压多次读取，已取消的不再询问。
    func enabled() async throws -> Bool {
        try await calls.run {
            try Task.checkCancellation()
            return status() == .enabled
        }
    }

    /// 返回是否要用户到系统设置里批准。
    func set(_ enabled: Bool) async throws -> Bool {
        try await calls.run {
            switch status() {
            case .enabled: if !enabled { try unregister() }
            case .requiresApproval: return true
            default: if enabled { try register() }
            }
            return false
        }
    }

    /// 取消登记，返回之前是否登记过。等待用户批准的也算。
    func remove() async throws -> Bool {
        try await calls.run {
            guard [.enabled, .requiresApproval].contains(status()) else { return false }
            try unregister()
            return true
        }
    }

    func restore() async throws { try await calls.run { try register() } }
}
