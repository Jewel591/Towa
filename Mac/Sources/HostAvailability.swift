import Foundation

/// Only an explicit local stop persists across launches. Disconnecting a viewer,
/// quitting, sleeping and temporarily switching users never change that choice.
@MainActor final class HostAvailability {
    private let preferences: UserDefaults
    private var suspension = SharingSuspension()
    /// 用户要共享，正在等屏幕录制权限。
    private(set) var waitingForPermission = false

    init(preferences: UserDefaults) { self.preferences = preferences }

    var automatic: Bool {
        get { preferences.object(forKey: "autoShare") as? Bool ?? true }
        set {
            preferences.set(newValue, forKey: "autoShare")
            if newValue { paused = false }
            else { waitingForPermission = false }
        }
    }

    var resumeAfterSleep: Bool {
        get { preferences.object(forKey: "resumeSharing") as? Bool ?? true }
        set { preferences.set(newValue, forKey: "resumeSharing") }
    }

    private(set) var paused: Bool {
        get { preferences.bool(forKey: "sharingPaused") }
        set { preferences.set(newValue, forKey: "sharingPaused") }
    }

    /// 新装的 Mac 不自动共享，等用户自己打开开关。用过旧版或已经开关过的 Mac 保持原来的设置。
    func firstLaunch(usedBefore: Bool) {
        if !usedBefore, preferences.object(forKey: "sharingPaused") == nil { pause() }
    }

    func launch(authorized: Bool) -> Bool {
        guard automatic, !paused else { return false }
        return request(authorized: authorized)
    }

    func start(authorized: Bool) -> Bool {
        paused = false
        return request(authorized: authorized)
    }

    private func request(authorized: Bool) -> Bool {
        waitingForPermission = !authorized
        return authorized && !suspension.suspended
    }

    func captureRevoked() {
        waitingForPermission = !paused
    }

    func permissionChanged(authorized: Bool) -> Bool {
        guard waitingForPermission, authorized, !paused, !suspension.suspended else { return false }
        waitingForPermission = false
        return true
    }

    func pause() {
        paused = true
        waitingForPermission = false
    }

    func suspend(sleep: Bool, sharing: Bool) {
        suspension.suspend(sleep: sleep, sharing: sharing)
    }

    func resume(sleep: Bool, authorized: Bool) -> Bool {
        let wasSharing = suspension.resume(sleep: sleep)
        guard !suspension.suspended, !paused else { return false }
        if wasSharing && resumeAfterSleep { return request(authorized: authorized) }
        return permissionChanged(authorized: authorized)
    }
}

/// 一次桌面会话只持有一个系统闲置睡眠断言。监听和配对不改变系统睡眠行为。
@MainActor final class HostActivity {
    private let begin: () -> () -> Void
    private var end: (() -> Void)?
    var held: Bool { end != nil }

    init(begin: @escaping () -> () -> Void) { self.begin = begin }

    static func local() -> HostActivity {
        HostActivity {
            let process = ProcessInfo.processInfo
            let token = process.beginActivity(options: [.idleSystemSleepDisabled], reason: "Active Towa remote session")
            return { process.endActivity(token) }
        }
    }

    func update(_ state: HostService.State) {
        if state == .streaming {
            if !held { end = begin() }
        } else {
            end?()
            end = nil
        }
    }

    isolated deinit { end?() }
}
