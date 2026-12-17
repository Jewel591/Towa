import Foundation
import Testing
@testable import Towa

@MainActor
struct SetupGuideTests {
    @Test
    func downloadLinkIsAbsentUntilAnAddressIsConfigured() {
        let content = SetupGuideContent(firstRun: true, download: nil)
        #expect(content.steps.allSatisfy { $0.download == nil })
    }

    @Test
    func configuredAddressAppearsOnlyOnTheInstallStep() throws {
        let url = try #require(URL(string: "https://example.com/mac"))
        let content = SetupGuideContent(firstRun: false, download: url)
        #expect(content.steps.map(\.download) == [url, nil, nil])
    }

    /// #14 A02。首启与帮助共用下载和分享地址，均不得引导安装明文传输的 Mac 包。
    @Test
    func installAndShareRequireHTTPS() throws {
        let secure = try #require(URL(string: "https://example.com/mac?lang=fr#install"))
        let insecure = try #require(URL(string: "http://example.com/mac"))
        for firstRun in [true, false] {
            let available = SetupGuideContent(firstRun: firstRun, download: secure)
            let unavailable = SetupGuideContent(firstRun: firstRun, download: insecure)
            #expect(available.steps.map(\.download) == [secure, nil, nil])
            #expect(unavailable.steps.allSatisfy { $0.download == nil })
        }
    }

    /// 写错的地址不能变成点了没反应的链接。
    @Test
    func addressesThatCannotOpenAWebPageAreDropped() {
        #expect(SetupGuideContent.usable(URL(string: "towa://download")) == nil)
        #expect(SetupGuideContent.usable(URL(string: "https://")) == nil)
        #expect(SetupGuideContent.usable(URL(string: "/downloads/mac")) == nil)
        #expect(SetupGuideContent.usable(URL(string: "https://example.com/mac")) != nil)
    }

    /// 首次启动时还没出现过系统权限框，引导不能让用户去系统设置里找一个不存在的开关。
    @Test
    func firstRunPointsAtContinueAndKeepsDeviceSettingsOut() {
        let first = SetupGuideContent(firstRun: true, download: nil)
        let help = SetupGuideContent(firstRun: false, download: nil)
        #expect(!first.offersDeviceSettings)
        #expect(!first.expandsRecovery)
        #expect(help.offersDeviceSettings)
        #expect(help.expandsRecovery)
        #expect(help.recovery.points.count == first.recovery.points.count + 1)
        #expect(first.steps[2].summary.key != help.steps[2].summary.key)
    }
}
