import Foundation

/// 设备搜索的失败状态与重新搜索的判定。这里只做判定，浏览器本身由 DesktopView 持有。
nonisolated struct MacSearch: Equatable {
    enum Problem: Equatable {
        /// 本地网络权限被拒，要去系统设置里授权。
        case denied
        /// 与权限无关，重新搜索即可。
        case unavailable
    }

    enum Event: Equatable {
        case ready
        /// 浏览器在等条件满足，条件变化后会自行继续。
        case waiting(dns: Int32?)
        /// 终态，浏览器不会自行恢复。App 被挂起后 Bonjour 连接失效就落在这里。
        case failed(dns: Int32?)
    }

    /// 本地网络权限被拒时 Bonjour 报告的错误码（kDNSServiceErr_PolicyDenied）。
    static let policyDenied: Int32 = -65570

    private(set) var problem: Problem?
    private var retried = false

    /// 记录浏览器状态。返回 true 表示应当立即重新开始搜索。
    mutating func observe(_ event: Event) -> Bool {
        switch event {
        case .ready:
            problem = nil
            retried = false
            return false
        case .waiting(let code):
            problem = Self.classify(code)
            return false
        case .failed(let code):
            // 终态先自动重试一次；紧接着又失败才显示失败页，不无休止地重启。
            if !retried {
                retried = true
                problem = nil
                return true
            }
            problem = Self.classify(code)
            return false
        }
    }

    /// 回到前台。搜索停在失败或等待状态时返回 true，应当重新开始搜索。
    mutating func activate() -> Bool {
        retried = false
        guard problem != nil else { return false }
        problem = nil
        return true
    }

    /// 用户手动重试，或重新进入设备列表。
    mutating func restart() {
        problem = nil
        retried = false
    }

    private static func classify(_ code: Int32?) -> Problem {
        code == policyDenied ? .denied : .unavailable
    }
}
