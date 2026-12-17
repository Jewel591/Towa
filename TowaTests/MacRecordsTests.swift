import Foundation
import Testing
@testable import Towa

// #7 配对与会话记录：只测排序、分组与记录的起止规则，不测列表外观。
@Suite struct MacRecordsTests {
    // #14 B09。和 Mac 的设备列表使用同一对固定样本。编号只跟随手机公钥，不随主机名称变化。
    @Test func viewerIdentifierMatchesMacDeviceLabel() throws {
        func binding(_ account: String, _ seed: Int, _ peer: UInt8) -> HostBinding {
            let secret = Data((seed..<(seed + 32)).map(UInt8.init))
            return HostBinding(account: account, credentials: secret + Data(repeating: peer, count: 32),
                               legacyAccount: nil)
        }
        #expect(try binding("Studio", 0, 1).viewerID == "EEDD883D")
        #expect(try binding("Renamed", 0, 1).viewerID == "EEDD883D")
        #expect(try binding("Studio", 32, 1).viewerID == "A0289810")
    }

    // #14 B09。详情只读选中的配对。列表不可用、已忘记或同名重新配对后都不能显示旧编号。
    @MainActor @Test func viewerIDBelongsToOnePairing() async throws {
        let original = MacPairing(host: "Studio", pairedAt: Self.base)
        let replacement = MacPairing(host: "Studio", pairedAt: Self.base + 60)
        let other = MacPairing(host: "Office", pairedAt: Self.base)
        var entries = [original, other]
        var failed = false
        let storage = LocalMacRecords(location: nil, paired: {
            if failed { throw LinkError.pairingRead }
            return entries
        }, unpair: { host in entries.removeAll { $0.host == host } })
        let model = MacRecordsModel(storage: storage, readViewerID: { host in
            if host == "Office" { throw LinkError.pairingRead }
            return "EEDD883D"
        })
        model.reload()
        #expect(await model.viewerID(for: original) == "EEDD883D")
        #expect(await model.viewerID(for: other) == nil)
        #expect(model.pairings.count == 2 && !model.pairingsUnavailable)
        failed = true
        model.reload()
        #expect(await model.viewerID(for: original) == nil)
        failed = false
        model.reload()
        #expect(model.forget(host: original.host))
        #expect(await model.viewerID(for: original) == nil)
        entries.append(replacement)
        model.reload()
        #expect(await model.viewerID(for: original) == nil)
        #expect(await model.viewerID(for: replacement) == "EEDD883D")
    }

    // #14 B08 钥匙串暂时不可读时保留上一次结果。成功读取空列表才可清空。
    @MainActor @Test func pairingReadFailurePreservesLastKnownListAndRecovers() {
        var failed = true
        var entries = [MacPairing(host: "Studio", pairedAt: nil)]
        let storage = LocalMacRecords(location: nil, paired: {
            if failed { throw CocoaError(.fileReadNoPermission) }
            return entries
        }, unpair: { _ in })
        let records = MacRecordsModel(storage: storage)
        records.reload()
        #expect(records.pairingsUnavailable)
        failed = false
        records.reload()
        #expect(!records.pairingsUnavailable && records.pairings == entries)
        failed = true
        records.reload()
        #expect(records.pairingsUnavailable)
        #expect(records.pairings == entries)
        failed = false
        entries = []
        records.reload()
        #expect(!records.pairingsUnavailable && records.pairings.isEmpty)
    }

    private static let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func session(_ host: String, start: TimeInterval, length: TimeInterval = 60, live: Bool = false) -> MacSession {
        MacSession(id: UUID(), host: host, startedAt: Self.base.addingTimeInterval(start),
                   endedAt: Self.base.addingTimeInterval(start + length), live: live)
    }

    // #14 退役主机的唯一副本可在本机找回，不能按设备名称自动发送给另一台 Mac。
    @MainActor @Test func offlineArchiveDoesNotRequireTheOldPairingOrAccountName() throws {
        let db = LocalDesktopDrafts(location: nil)
        let original = DraftRecord(text: "旧正文", uncertain: "待核对")
        try db.save(original, host: "旧名称")
        try db.save(.init(text: "", uncertain: nil), host: "empty")
        #expect(try db.localEntries().map(\.record) == [original])
        #expect(try DraftWindow().open("new-key", storage: db).record != original)
    }

    // #14 原主机改名、另一台主机接管旧名，详情仍只显示经过身份验证的会话。
    @MainActor @Test func archivedHistorySurvivesRenameAndNeverFollowsAReusedName() throws {
        let a = Data(repeating: 1, count: 32).base64EncodedString()
        let b = Data(repeating: 2, count: 32).base64EncodedString()
        let db = LocalMacRecords(location: nil, paired: { [] }, unpair: { _ in })
        let model = MacRecordsModel(storage: db)
        _ = try db.begin(host: "Studio", at: Self.base)
        let id = try #require(model.begin(host: "Studio", historyID: a))
        let renamed = MacPairing(host: "Studio 2", pairedAt: nil, historyID: a)
        let replacement = MacPairing(host: "Studio", pairedAt: nil, historyID: b)
        #expect(model.sessions(for: renamed).map(\.id) == [id])
        #expect(model.sessions(for: replacement).isEmpty)
        #expect(model.sessions.count == 2)
    }

    @Test func activityGroupsByYearWithNewestFirst() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let year: TimeInterval = 366 * 86_400
        let old = session("A", start: -year), early = session("A", start: 0), late = session("A", start: 3600)
        let years = MacActivity.years([early, old, late], calendar: calendar)
        #expect(years.map(\.year) == [2027, 2026])
        #expect(years.first?.sessions == [late, early])
        #expect(years.last?.sessions == [old])
    }

    @Test func pairedMacsLeadWithTheMostRecentSession() {
        let latest = MacActivity.latest([session("B", start: 0), session("A", start: 50), session("B", start: 100)], by: \.host)
        #expect(latest["B"]?.startedAt == Self.base.addingTimeInterval(100))
        let pairings = ["C", "A", "D", "B"].map { MacPairing(host: $0, pairedAt: nil) }
        #expect(MacActivity.ordered(pairings, latest: latest).map(\.host) == ["B", "A", "C", "D"])
    }

    @MainActor @Test func sessionRunsFromFirstFrameUntilItEnds() throws {
        var clock = Self.base
        let peer = Data(repeating: 1, count: 32).base64EncodedString()
        let storage = LocalMacRecords(location: nil, paired: { [MacPairing(host: "A", pairedAt: nil, historyID: peer)] }, unpair: { _ in })
        let model = MacRecordsModel(storage: storage, now: { clock })
        let id = try #require(model.begin(host: "A", historyID: peer))
        #expect(model.latest["A"]?.live == true)
        #expect(model.pairings.map(\.host) == ["A"])
        clock += 125
        model.finish(id)
        let ended = try #require(model.years(host: "A").first?.sessions.first)
        #expect(!ended.live)
        #expect(ended.duration == .seconds(125))
        #expect(model.years(host: "B").isEmpty)
    }

    @MainActor @Test func checkpointsAdvanceAtMostOncePerMinute() throws {
        var clock = Self.base
        let storage = LocalMacRecords(location: nil, paired: { [] }, unpair: { _ in })
        let model = MacRecordsModel(storage: storage, now: { clock })
        let id = try #require(model.begin(host: "A"))
        clock += 59
        model.touch(id)
        #expect(try storage.sessions().first?.duration == .seconds(0))
        clock += 1
        model.touch(id)
        #expect(try storage.sessions().first?.duration == .seconds(60))
        #expect(try storage.sessions().first?.live == true)
    }

    // #7 两个窗口的心跳各自落盘，进程被终止后两条记录都保留时长。
    @MainActor @Test func concurrentSessionsKeepIndependentCheckpointsAfterRelaunch() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("Sessions.sqlite")
        // 由系统回收测试临时目录，避免在 Core Data 释放文件前移除 SQLite。

        var clock = Self.base
        do {
            let storage = LocalMacRecords(location: url, paired: { [] }, unpair: { _ in })
            let model = MacRecordsModel(storage: storage, now: { clock })
            let first = try #require(model.begin(host: "A"))
            let second = try #require(model.begin(host: "B"))
            clock += 60
            model.touch(first)
            model.touch(second)
        }

        let storage = LocalMacRecords(location: url, paired: { [] }, unpair: { _ in })
        let sessions = try storage.sessions()
        #expect(sessions.map(\.host).sorted() == ["A", "B"])
        #expect(sessions.allSatisfy { !$0.live && $0.duration == .seconds(60) })
    }

    // 进程被终止后，未收尾的会话不得永远显示为进行中，时长停在最后一次确认的时间。
    @MainActor @Test func interruptedSessionIsNotLiveAfterRelaunch() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("Sessions.sqlite")
        let first = LocalMacRecords(location: url, paired: { [] }, unpair: { _ in })
        let id = try first.begin(host: "A", at: Self.base)
        try first.touch(id, at: Self.base.addingTimeInterval(300))
        let reopened = try #require(try LocalMacRecords(location: url, paired: { [] }, unpair: { _ in }).sessions().first)
        #expect(!reopened.live)
        #expect(reopened.duration == .seconds(300))
        #expect(reopened.host == "A")
    }

    // #8 忘记一台 Mac 只删除配对身份，之后可以重新配对；它的会话记录不随之删除。
    @MainActor @Test func forgettingAMacRemovesThePairingAndKeepsItsSessions() throws {
        var paired = ["A", "B"]
        let storage = LocalMacRecords(location: nil,
                                      paired: { paired.map { MacPairing(host: $0, pairedAt: nil) } },
                                      unpair: { host in paired.removeAll { $0 == host } })
        let model = MacRecordsModel(storage: storage, now: { Self.base })
        let id = try #require(model.begin(host: "A"))
        model.finish(id)
        #expect(model.forget(host: "A"))
        #expect(model.pairings.map(\.host) == ["B"])
        #expect(model.sessions.contains { $0.id == id })
        #expect(model.years(host: "A").isEmpty)
        #expect(try storage.sessions().map(\.host) == ["A"])
    }
}

extension MacRecordsTests {
    @MainActor @Test func savedAddressRequiresOriginalMacEvenAfterNameReuse() throws {
        let addr = try #require(DirectAddress("lab.example:4567"))
        let device = MacPairing(host: "Studio", pairedAt: nil)
        let key = Data(repeating: 42, count: 32)
        let creds = Data(repeating: 1, count: 32) + key
        let initial = DirectTarget(address: addr, account: device.host, trust: .paired)
        #expect(throws: LinkError.identityChanged) { try initial.check(nil) }
        try initial.check(creds)
        let target = try #require(initial.verified(with: key))
        var bytes: Data?
        let book = DirectBook(write: { bytes = $0 })
        #expect(target.verified(with: Data(repeating: 10, count: 32)) == nil)
        book.remember(initial)
        #expect(bytes == nil)
        book.remember(target)
        let restored = DirectBook(read: { bytes })
        #expect(restored.targets(paired: []).isEmpty)
        let record = try #require(restored.targets(paired: [device]).first)
        #expect(record == target)
        try record.check(creds)
        let renamed = MacPairing(host: "Renamed", pairedAt: nil)
        let binding = HostBinding(account: device.host, credentials: creds, legacyAccount: nil)
        book.rename([binding.fingerprint: renamed.host])
        let moved = DirectBook(read: { bytes })
        #expect(moved.targets(paired: [device]).isEmpty)
        let route = try #require(moved.targets(paired: [renamed]).first)
        #expect(route.account == renamed.host)
        #expect(route.trust == target.trust)
        try route.check(creds)
        #expect(throws: LinkError.identityChanged) { try record.check(nil) }
        #expect(throws: LinkError.identityChanged) { try record.check(Data(repeating: 9, count: 64)) }
    }

    @MainActor @Test func addressRemovalAndForgettingAPairingHaveDifferentEffects() throws {
        var paired = [MacPairing(host: "Studio", pairedAt: nil)]
        let storage = LocalMacRecords(location: nil, paired: { paired }, unpair: { _ in paired = [] })
        let book = DirectBook()
        let model = MacRecordsModel(storage: storage, direct: book)
        let key = Data(repeating: 7, count: 32)
        for name in ["mac.local", "100.80.0.4", "MAC.local:51482"] {
            let address = try #require(DirectAddress(name))
            let target = DirectTarget(address: address, account: "Studio", trust: .new)
            try target.check(nil)
            #expect(throws: LinkError.identityChanged) { try target.check(Data(repeating: 8, count: 64)) }
            book.remember(try #require(target.verified(with: key)))
        }
        #expect(book.targets(paired: paired).map(\.id) == ["mac.local:51482", "100.80.0.4:51482"])
        book.forget(address: "mac.local:51482")
        let original = paired
        #expect(book.targets(paired: paired).map(\.id) == ["100.80.0.4:51482"])
        #expect(model.forget(host: "Studio"))
        #expect(paired.isEmpty && book.targets(paired: original).isEmpty)
    }
}
