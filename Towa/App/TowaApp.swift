import SwiftUI
import TipKit

@main
struct TowaApp: App {
    private let desktopLaunchConnection = DesktopLaunchConnection(now: { ContinuousClock.now })
    private let desktopDrafts = LocalDesktopDrafts(
        location: URL.applicationSupportDirectory.appending(path: "LocalDrafts/Prompts.sqlite")
    )
    private let desktopRecords: MacRecordsModel
    @State private var onboarding: OnboardingModel
    @AppStorage(ThemePreference.storageKey)
    private var themePreference = ThemePreference.automatic

    init() {
        desktopRecords = MacRecordsModel(storage: LocalMacRecords(
            location: URL.applicationSupportDirectory.appending(path: "LocalRecords/Sessions.sqlite"),
            paired: HostIdentity.recordPairings,
            unpair: { try HostIdentity(account: $0).remove() }
        ), direct: DirectBook(
            read: { UserDefaults.standard.data(forKey: "desktop.directAddresses") },
            write: { UserDefaults.standard.set($0, forKey: "desktop.directAddresses") }
        ), readViewerID: { try await HostIdentity.viewerID(for: $0) })

        let defaults = UserDefaults.standard
        if defaults.string(forKey: Self.onboardingKey) == nil { defaults.set(true, forKey: Self.freshInstallKey) }
        let revision = "1"
        _onboarding = State(initialValue: OnboardingModel(
            requiredOnboardingVersion: revision,
            currentAppVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            isFreshInstall: defaults.bool(forKey: Self.freshInstallKey),
            store: OnboardingStateStore(
                completedVersion: {
                    #if DEBUG
                    // 调试与 UI 测试用的启动参数：强制显示或强制跳过引导。
                    let arguments = ProcessInfo.processInfo.arguments
                    if arguments.contains("--onboarding-on") { return nil }
                    if arguments.contains("--onboarding-off") { return revision }
                    #endif
                    return defaults.string(forKey: Self.onboardingKey)
                },
                setCompletedVersion: { version in
                    defaults.set(version, forKey: Self.onboardingKey)
                    defaults.removeObject(forKey: Self.freshInstallKey)
                }
            ),
            markInstalledAppVersionSeen: { _ in }
        ))
        try? Tips.configure()
    }

    private static let freshInstallKey = "onboarding.freshInstall"
    private static let onboardingKey = "onboarding.completedVersion"

    var body: some Scene {
        WindowGroup {
            RootView(onboarding: onboarding, desktopDrafts: desktopDrafts,
                     desktopRecords: desktopRecords, desktopLaunchConnection: desktopLaunchConnection)
                // theme-policy-application: user-preference
                .preferredColorScheme(themePreference.colorScheme)
        }
        .commands { SessionCommands() }
    }
}
