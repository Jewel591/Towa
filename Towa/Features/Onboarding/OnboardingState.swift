import Observation

struct OnboardingStateStore {
    var completedVersion: () -> String?
    var setCompletedVersion: (_ version: String) -> Void
}

/// 只负责产品引导的状态归属；页面、文案与权限动作由项目初始化时定义。
@MainActor
@Observable
final class OnboardingModel {
    private(set) var isPresented: Bool

    private let requiredOnboardingVersion: String
    private let currentAppVersion: String
    private let store: OnboardingStateStore
    private let markInstalledAppVersionSeen: (_ appVersion: String) -> Void
    private let isFreshInstall: Bool

    init(
        requiredOnboardingVersion: String,
        currentAppVersion: String,
        isFreshInstall: Bool,
        store: OnboardingStateStore,
        markInstalledAppVersionSeen: @escaping (_ appVersion: String) -> Void
    ) {
        self.requiredOnboardingVersion = requiredOnboardingVersion
        self.currentAppVersion = currentAppVersion
        self.isFreshInstall = isFreshInstall
        self.store = store
        self.markInstalledAppVersionSeen = markInstalledAppVersionSeen
        isPresented = store.completedVersion() != requiredOnboardingVersion
    }

    func complete() {
        store.setCompletedVersion(requiredOnboardingVersion)
        if isFreshInstall {
            markInstalledAppVersionSeen(currentAppVersion)
        }
        isPresented = false
    }
}
