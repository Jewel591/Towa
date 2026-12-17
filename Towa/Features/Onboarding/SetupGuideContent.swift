import Foundation

/// 引导里写给用户的全部内容：三步操作和找不到 Mac 时的排查。页面只负责排版。
/// 文案对应的真实流程见 README「首次连接」与 docs/Towa-Mac.md「会话与权限」，改动任一端流程时同步这里。
/// 文中的 Mac 端状态、按钮和设置路径取自 Mac/Sources 各语言的 Localizable.strings，Mac 端改名时一并更新译文。
struct SetupGuideContent {
    /// 按需展开的细节。标题说明这一组讲什么，要点逐条成句。
    struct Topic {
        let title: LocalizedStringResource
        let points: [LocalizedStringResource]
    }

    struct Step: Identifiable {
        let id: Int
        let title: LocalizedStringResource
        let summary: LocalizedStringResource
        /// 只有安装这一步、且下载地址可用时才有值。
        var download: URL?
        var more: Topic?
    }

    let steps: [Step]
    let recovery: Topic
    /// 从设备列表打开时，用户多半正卡在找不到 Mac，排查直接展开。
    let expandsRecovery: Bool
    /// 首次启动时系统还没问过本地网络权限，此时不引导去系统设置。
    let offersDeviceSettings: Bool

    init(firstRun: Bool, download: URL?) {
        expandsRecovery = !firstRun
        offersDeviceSettings = !firstRun
        steps = [
            Step(id: 1,
                 title: "Install Towa on Your Mac",
                 summary: "On a Mac with macOS 26 or later, drag Towa to the Applications folder before opening it.",
                 download: Self.usable(download)),
            Step(id: 2,
                 title: "Open Towa and Allow Access",
                 summary: "Open Towa on your Mac and allow Screen Recording when asked. By default, sharing then starts automatically.",
                 more: Topic(title: "Mac Permissions", points: [
                    "Screen Recording is required. The Towa window on your Mac shows what’s missing and opens the right page in System Settings. macOS may ask you to reopen Towa afterward.",
                    "Accessibility lets you use the pointer and keyboard. Without it, you can still view your Mac.",
                    "If your Mac asks whether Towa can find devices on your local network, allow it."
                 ])),
            Step(id: 3,
                 title: "Connect and Pair",
                 summary: firstRun
                    ? "Tap Continue, allow local network access, and choose your Mac. Then enter the six-digit code shown in Towa on your Mac."
                    : "Choose your Mac in the list, then enter the six-digit code shown in Towa on your Mac.",
                 more: Topic(title: "Pairing Code", points: [
                    "The code appears in the Towa window on your Mac the first time this device connects. It’s valid for two minutes.",
                    "If the code doesn’t match, your Mac shows a new one.",
                    "You pair only once, and the connection is encrypted."
                 ]))
        ]
        var points: [LocalizedStringResource] = [
            "The Towa window on your Mac should say “Ready to connect.” If it says “Sharing is off,” click Start Sharing.",
            "By default, sharing starts when Towa opens. If you stop it yourself, it stays off until you click Start Sharing.",
            "Make sure both devices are on the same network. Guest networks and VPNs can keep devices from finding each other."
        ]
        if offersDeviceSettings {
            points.append("Allow Local Network for Towa in Settings on this device.")
        }
        points.append("If your Mac still isn’t listed, open Settings > Devices in Towa on your Mac and copy an address under Connection Addresses. Then choose Connect by Address on this device.")
        points.append("To connect away from home, join your Mac and this device to the same private network, such as Tailscale. Then choose Connect by Address and enter the Mac’s address on that network.")
        recovery = Topic(title: "If Your Mac Doesn’t Appear", points: points)
    }

    /// 下载与分享使用同一个 HTTPS 地址。没有公开安装包时同时隐藏两个入口。
    static func usable(_ url: URL?) -> URL? {
        guard let url, url.scheme?.lowercased() == "https",
              url.host()?.isEmpty == false else { return nil }
        return url
    }
}
