import CryptoKit
import Foundation
import Network
import Testing

// #77 按地址连接局域网发现不到的另一台 Mac。
@MainActor @Suite struct MacAddressTests {
    private let key = Data(repeating: 42, count: 32)
    private var credentials: Data { Data(repeating: 1, count: 32) + key }

    private func address(_ text: String) throws -> DirectAddress { try #require(DirectAddress(text)) }
    private func found(_ name: String) -> MacDestination {
        MacDestination(name: name, type: "_towa._tcp", domain: "local.", interface: nil, fiveK: true)
    }
    private func pinned(_ text: String, account: String) throws -> DirectTarget {
        try #require(DirectTarget(address: address(text), account: account, trust: .paired).verified(with: key))
    }

    // 选了已配对的 Mac 就核对身份，没有选则按新设备配对，不沿用已有账户。
    @Test func theChosenMacDecidesWhichIdentityIsChecked() throws {
        let mini = MacPairing(host: "Mini", pairedAt: nil), lab = try address("100.64.0.2")
        let saved = try pinned("100.64.0.2", account: "Mini")
        func resolve(_ account: String?, saved: [DirectTarget] = [], pairings: [MacPairing] = []) -> DirectTarget {
            DirectTarget.resolve(lab, account: account, saved: saved, pairings: pairings, unique: { "A1" })
        }
        #expect(resolve("Mini", pairings: [mini]).trust == .paired)
        #expect(resolve("Mini", saved: [saved], pairings: [mini]) == saved)
        // 同一地址换成另一台 Mac 时，不沿用原来那台的身份。
        #expect(resolve("Studio", saved: [saved], pairings: [mini]).trust == .paired)

        let new = resolve(nil, saved: [saved], pairings: [mini])
        #expect(new.trust == .new && new.account == "100.64.0.2:51482")
        let again = resolve(nil, pairings: [MacPairing(host: "100.64.0.2:51482", pairedAt: nil)])
        #expect(again.trust == .new && again.account == "100.64.0.2:51482 · A1")

        #expect(DirectTarget.account(for: lab, saved: [saved], pairings: []) == "Mini")
        #expect(DirectTarget.account(for: lab, saved: [], pairings: [MacPairing(host: lab.label, pairedAt: nil)]) == lab.label)
        #expect(DirectTarget.account(for: lab, saved: [], pairings: [mini]) == nil)
    }

    // 首次连接后认定对方的身份，之后凭据缺失或换了一台 Mac 都不得接受。
    @Test func reconnectingAcceptsOnlyTheVerifiedMac() throws {
        let first = DirectTarget(address: try address("mini.lan"), account: "mini.lan:51482", trust: .new)
        try first.check(nil)
        let known = try #require(first.verified(with: key))
        try known.check(credentials)
        #expect(throws: LinkError.identityChanged) { try known.check(nil) }
        #expect(throws: LinkError.identityChanged) { try known.check(Data(repeating: 9, count: 64)) }
        #expect(known.verified(with: Data(repeating: 9, count: 32)) == nil)
    }

    // 地址目标不经过发现，也不请求雷雳与 5K。
    @Test func anAddressIsAnOrdinaryNetworkRoute() throws {
        let item = MacDestination(try pinned("[fd00::2]:60234", account: "Mini"))
        guard case .hostPort(_, let port) = item.endpoint else { Issue.record("Expected a direct connection"); return }
        #expect(port.rawValue == 60234)
        #expect(!item.wired && !item.fiveK && item.address == "[fd00::2]:60234")
        #expect(MacDestination(try pinned("mini.lan", account: "mini.lan:51482")).address == nil)
        let hello = MacDesktop.hello(wired: item.wired, fiveK: item.fiveK)
        #expect(hello.cableOnly == false && hello.match5K == false && hello.v == 1)
    }

    // 已存地址与发现到的同名 Mac 各占一行，状态互不影响。
    @Test func aSavedAddressStaysSeparateFromTheMacOfTheSameName() throws {
        let model = MacViewerModel(), saved = MacDestination(try pinned("100.64.0.2", account: "Mini"))
        model.items = [found("Mini"), found("Studio")]
        model.saved = [saved]
        #expect(model.macs.map(\.address) == [nil, "100.64.0.2:51482", nil])
        #expect(Set(model.macs.map(\.id)).count == 3)
        model.active = saved
        model.phase = .watching
        #expect(model.macs.map { model.phase(of: $0) } == [.browsing, .watching, .browsing])
        model.active = found("Mini")
        model.wired = true
        #expect(model.macs.map { model.wired($0) } == [true, false, false])
        // 尚未保存的地址在连接期间也列出。
        model.saved = []
        model.active = saved
        #expect(model.macs.map(\.id).contains(saved.id) && model.macs.count == 3)
    }

    // 断线后重连同一地址。发现到的同名 Mac 可能是另一台，不得改连过去。
    @Test func anInterruptedAddressResumesTheSameAddress() throws {
        let model = MacViewerModel(), saved = MacDestination(try pinned("100.64.0.2", account: "Mini"))
        model.active = saved
        model.phase = .watching
        #expect(model.resumption == nil)
        model.phase = .reconnecting
        for items in [[], [found("Mini")]] {
            model.items = items
            let next = try #require(model.resumption)
            #expect(next.id == saved.id && next.direct == saved.direct)
        }
        // 这台 Mac 正被查看时不重连。
        model.incoming = true
        #expect(model.resumption == nil)
        model.incoming = false

        // 发现到的 Mac 仍等它重新出现，不改用已存的地址。
        model.active = found("Mini")
        model.saved = [saved]
        model.items = []
        #expect(model.resumption == nil)
        model.items = [found("Mini")]
        let item = try #require(model.resumption)
        #expect(item.direct == nil && item.name == "Mini")
        model.wired = true
        #expect(model.resumption == nil)
    }

    // #77 换网后很快重拨时，对方可能还保留着自己的旧连接并回复占用，不得就此放弃。
    // 旧连接最多静默 3 秒后即可接替，重拨间隔为 2 秒。
    @Test func aDropToleratesTheHostStillHoldingTheOldConnection() {
        var rule = ReconnectRule()
        func allowed(_ errors: [Error]) -> [Bool] { errors.map { rule.allows($0) } }
        let busy = LinkError.hostBusy
        // 首次连接遇到占用，说明另有设备在使用。
        #expect(allowed([busy]) == [false])
        // 断线后容许几次占用，一直占用时停止重连，让用户处理。
        for drop in [LinkError.closed, NWError.posix(.ENETDOWN)] as [Error] {
            rule.reset()
            #expect(allowed([drop, busy, busy, busy, busy]) == [true, true, true, true, false])
        }
        #expect(allowed([LinkError.identityChanged, LinkError.accessRevoked, LinkError.sharingStopped]) == [false, false, false])
    }
}
