import Foundation
import Testing

/// 帮助菜单的地址。社区版不配置这些键，对应菜单项不得出现。
struct HelpLinksTests {
    private let system = OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0)

    @Test func missingKeysHideTheItems() {
        let links = HelpLinks(info: ["CFBundleShortVersionString": "1.0", "TowaSupportEmail": ""], language: "en", system: system)
        #expect(links.guide == nil && links.report == nil && links.privacy == nil)
    }

    @Test func opensThePageInTheAppLanguage() {
        let info = ["TowaHelpURL": "https://example.com"]
        #expect(HelpLinks(info: info, language: "zh-Hans", system: system).guide?.absoluteString == "https://example.com/zh-Hans#help")
        #expect(HelpLinks(info: info, language: "en", system: system).guide?.absoluteString == "https://example.com/#help")
        #expect(HelpLinks(info: info, language: nil, system: system).guide?.absoluteString == "https://example.com/#help")
    }

    @Test func reportCarriesOnlyVersions() throws {
        let info = ["TowaSupportEmail": "help@example.com", "CFBundleShortVersionString": "0.2", "CFBundleVersion": "2"]
        let url = try #require(HelpLinks(info: info, language: "en", system: system).report)
        let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(parts.scheme == "mailto" && parts.path == "help@example.com")
        #expect(parts.queryItems?.last?.value == "\n\n\nTowa 0.2 (2)\nmacOS 26.1.0")
    }
}
