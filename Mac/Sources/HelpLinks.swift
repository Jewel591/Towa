import Foundation

/// 帮助菜单打开的地址，取自 Info.plist。没有配置的项目为空，菜单不显示。
struct HelpLinks {
    let guide: URL?
    let report: URL?
    let privacy: URL?

    init(info: [String: Any], language: String?, system: OperatingSystemVersion) {
        func value(_ key: String) -> String? { (info[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        // 英文页在根路径，其他语言各有一页。
        guide = value("TowaHelpURL").flatMap { site in
            URL(string: site + "/" + (language.flatMap { $0 == "en" ? nil : $0 } ?? "") + "#help")
        }
        privacy = value("TowaPrivacyURL").flatMap { URL(string: $0) }
        // 邮件只预填版本，不附日志、设备名或地址。
        report = value("TowaSupportEmail").flatMap { address in
            var mail = URLComponents()
            mail.scheme = "mailto"
            mail.path = address
            let app = [value("CFBundleShortVersionString"), value("CFBundleVersion").map { "(\($0))" }]
                .compactMap { $0 }.joined(separator: " ")
            let os = "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"
            mail.queryItems = [URLQueryItem(name: "subject", value: "Towa for Mac"),
                               URLQueryItem(name: "body", value: "\n\n\nTowa \(app)\nmacOS \(os)")]
            return mail.url
        }
    }
}
