import Foundation
import Testing
import Network

@Suite struct DirectAddressTests {
    @Test func namesAndExplicitPorts() throws {
        #expect(DirectAddress("  Studio.Local.  ")?.label == "studio.local:51482")
        #expect(DirectAddress("mac.private:443")?.label == "mac.private:443")
        #expect(DirectAddress("100.87.5.12")?.label == "100.87.5.12:51482")
        #expect(DirectAddress("fd00::1")?.label == "[fd00::1]:51482")
        let address = try #require(DirectAddress("[fd00:0::1]:60234"))
        #expect(address.label == "[fd00::1]:60234")
        #expect(DirectAddress(address.label) == address)
        if case .hostPort(_, let port) = address.endpoint {
            #expect(port.rawValue == 60234)
        } else { Issue.record("Expected a direct connection") }
    }

    // #26：手机详情页和 Mac 连接地址据此标注 Tailscale。
    @Test(arguments: ["100.64.0.1", "100.87.5.12:60234", "100.127.255.254", "[fd7a:115c:a1e0::1]:51482",
                      "fd7a:115c:a1e0:ab12::42", "studio.tail1234.ts.net", "Studio.Tail1234.TS.NET:51482"])
    func recognizesTailscaleAddresses(_ text: String) throws {
        #expect(try #require(DirectAddress(text)).isTailscale)
    }

    @Test(arguments: ["100.63.255.255", "100.128.0.1", "192.168.2.164", "10.0.0.2", "fd7a:115c:a1e1::1",
                      "fd00::1", "studio.local", "notts.net", "ts.network"])
    func ignoresOtherAddresses(_ text: String) throws {
        #expect(try !#require(DirectAddress(text)).isTailscale)
    }

    // #26：Tailscale 地址排在最前；运营商级 NAT 同段地址不在 utun 上时不算 Tailscale。
    @Test func tailscaleAddressesComeFirst() {
        let entries = ConnectionAddresses.arrange([
            ("en0", "192.168.2.164"),
            ("en0", "2409:8a62::5"),
            ("utun7", "fd7a:115c:a1e0::9"),
            ("utun7", "100.101.102.103"),
            ("pdp_ip0", "100.70.1.2"),
            ("en0", "fe80::1"),
            ("en0", "169.254.3.4")
        ], port: 51482)
        #expect(entries.map(\.label) == [
            "100.101.102.103:51482", "[fd7a:115c:a1e0::9]:51482",
            "100.70.1.2:51482", "192.168.2.164:51482", "[2409:8a62::5]:51482"
        ])
        #expect(entries.map(\.tailscale) == [true, true, false, false, false])
    }

    // #26：其他 VPN 在 utun 上也会分配 100.64.0.0/10 的地址（如 Cloudflare 客户端的 100.96.0.0/12），
    // 同一接口没有 Tailscale IPv6 地址时不标注、不置顶。
    @Test func sharedRangeOnOtherVPNIsNotTailscale() {
        let entries = ConnectionAddresses.arrange([
            ("en0", "192.168.2.164"),
            ("utun5", "100.96.0.7")
        ], port: 51482)
        #expect(entries.map(\.label) == ["100.96.0.7:51482", "192.168.2.164:51482"])
        #expect(entries.allSatisfy { !$0.tailscale })
    }

    @Test(arguments: ["", "a:", "mac:0", "mac:65536", "10.2.0.999", "user@host", "https://mac",
                      "mac/a", "a..b", "-bad", "bad-", "host: 80", "[mac]:80", "[::1]extra", "::xyz", "[::1]:-1"])
    func rejectInvalidAddresses(_ text: String) { #expect(DirectAddress(text) == nil) }
}
