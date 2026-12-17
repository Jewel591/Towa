import AVFoundation
import Combine
import Foundation
import Testing
@testable import Towa

@Suite struct DesktopExperienceTests {
    // #14 改名应找回原凭据。同名替换不可沿用旧草稿或绕过身份变更提示。
    @Test func trustFollowsTheKeyAcrossRenamesAndSeparatesReplacements() throws {
        let a = Data(repeating: 1, count: 64), b = Data(repeating: 2, count: 64)
        let old = HostBinding(account: "Studio", credentials: a, legacyAccount: "Studio")
        let renamed = HostBinding(account: "Studio 2", credentials: a, legacyAccount: "Studio")
        let other = HostBinding(account: "Studio", credentials: b, legacyAccount: nil)
        #expect(try HostBinding.resolve(peer: old.peer, exact: nil, lookup: { $0 == old.peer ? old : nil })?.credentials == a)
        #expect(old.draftID == renamed.draftID)
        #expect(old.draftID != other.draftID)
        #expect(throws: LinkError.identityChanged) {
            try HostBinding.resolve(peer: other.peer, exact: old) { _ in other }
        }
        #expect(try HostBinding.resolve(peer: other.peer, exact: nil, lookup: { $0 == old.peer ? old : nil }) == nil)
        #expect(try HostBinding.resolve(peer: other.peer, exact: old, repairing: true, lookup: { _ in other })?.credentials == b)
    }

    @MainActor @Test func onlyVerifiedLegacyPairingCanRecoverNameBasedDraft() throws {
        let db = LocalDesktopDrafts(location: nil)
        let window = DraftWindow()
        let saved = DraftRecord(text: "original", uncertain: "pending")
        try db.save(saved, host: "Studio")
        let original = HostBinding(account: "Renamed", credentials: Data(repeating: 3, count: 64), legacyAccount: "Studio")
        let replacement = HostBinding(account: "Studio", credentials: Data(repeating: 4, count: 64), legacyAccount: nil)
        let fresh = try window.open(replacement.draftID, legacy: replacement.legacyAccount, storage: db)
        #expect(fresh.text.isEmpty)
        let recovered = try window.open(original.draftID, legacy: original.legacyAccount, storage: db)
        #expect(recovered.record == saved)
        #expect(throws: DraftWindow.AccessError.busy) {
            try DraftWindow().open(original.draftID, storage: db)
        }
        let empty = DraftRecord(text: "", uncertain: nil)
        try db.save(empty, host: original.draftID)
        window.close(PromptDraft(), host: original.draftID, storage: db)
        #expect(try DraftWindow().open(original.draftID, legacy: "Studio", storage: db).record == empty)
        #expect(try db.read(host: "Studio") == saved)
    }

    @Test func keepAwakeRequiresAnActiveForegroundStream() {
        for enabled in [true, false] {
            for active in [true, false] {
                for ready in [true, false] {
                    let mode = DesktopPresentation(streaming: ready, foreground: active, keepAwake: enabled)
                    #expect(mode.holdsDisplay == (enabled && active && ready))
                }
            }
        }
    }

    @Test func keepOnlyTheSameRecoveringDesktop() {
        #expect(DesktopPresentation.retainsDesktop(hasPicture: true, canRetry: true))
        #expect(!DesktopPresentation.retainsDesktop(hasPicture: false, canRetry: true))
        #expect(!DesktopPresentation.retainsDesktop(hasPicture: true, canRetry: false))
    }

    @Test func repliesBeforeWriteCannotResolveUncertainty() {
        var draft = PromptDraft()
        draft.text = "git status"
        _ = draft.enqueue()
        draft.received(receipt(100))
        draft.written(1)
        draft.received(receipt(100))
        #expect(draft.awaitingResponse)
        draft.received(receipt(110))
        draft.received(receipt(105))
        #expect(draft.awaitingResponse)
        draft.retry()
        #expect(draft.needsReview)
        #expect(draft.text.isEmpty)
        draft.restore()
        #expect(draft.text == "git status")
        #expect(!draft.needsReview)
    }

    @Test func responsiveTransportNeverAutomaticallyResends() {
        var draft = PromptDraft()
        draft.text = "deploy?"
        _ = draft.enqueue()
        draft.written(1)
        draft.received(receipt(1))
        draft.retry()
        #expect(!draft.needsReview)
        #expect(draft.recent == "deploy?")
        #expect(draft.record.uncertain == nil)
        #expect(draft.enqueue() == nil)
    }

    @MainActor @Test func unsentTextAndInterruptedWritesStayWithTheRightMac() throws {
        let storage = LocalDesktopDrafts(location: nil)
        var draft = PromptDraft()
        draft.text = "继续\n  a"
        _ = draft.enqueue()
        draft.text = "下一条"
        try storage.save(draft.record, host: "One")
        #expect(try storage.read(host: "Two") == nil)
        let saved = try #require(try storage.read(host: "One"))
        var returned = PromptDraft(record: saved)
        #expect(returned.needsReview)
        #expect(returned.pending == nil)
        #expect(returned.text == "下一条")
        #expect(returned.recent == "继续\n  a")
        returned.dismissReview()
        try storage.save(returned.record, host: "One")
        #expect(try storage.read(host: "One")?.uncertain == nil)
    }

    @Test @MainActor func draftsSurviveReopeningProtectedSQLite() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        // 由系统回收临时目录，避免在 Core Data 释放文件句柄前移除 SQLite 文件。
        let url = folder.appendingPathComponent("Prompts.sqlite")
        let record = DraftRecord(text: "中文\nlet a = 1", uncertain: "前一次")
        try LocalDesktopDrafts(location: url).save(record, host: "A")
        let reopened = LocalDesktopDrafts(location: url)
        let restored = try reopened.read(host: "A")
        let other = try reopened.read(host: "B")
        #expect(restored == record)
        #expect(other == nil)
    }
}

extension DesktopExperienceTests {
    // #6 旧窗口返回列表后不得覆盖另一窗口的新稿。
    @MainActor @Test func returningWindowReadsTheLatestMacDraft() throws {
        let db = LocalDesktopDrafts(location: nil)
        let first = DraftWindow(), second = DraftWindow()
        let empty = try first.open("A", storage: db)
        #expect(throws: DraftWindow.AccessError.busy) { try second.open("A", storage: db) }
        #expect(!second.canSave("A", storage: db))
        #expect(first.canSave("A", storage: db))
        first.close(empty, host: "A", storage: db)
        var next = try second.open("A", storage: db)
        next.text = "上一条"
        _ = next.enqueue()
        next.written(1)
        next.text = "新草稿"
        next.retry()
        try db.save(next.record, host: "A")
        second.close(next, host: "A", storage: db)
        first.close(empty, host: "A", storage: db)
        let reopened = try first.open("A", storage: db)
        try db.save(reopened.record, host: "A")
        #expect(try db.read(host: "A") == DraftRecord(text: "新草稿", uncertain: "上一条"))
    }

    // #12 宽窗口里连接中途从侧栏换到另一台 Mac，再回到原来那台时，它存在盘上的未发送草稿必须原样取回。
    // 防止的回归：窗口一直占着前一台的写入权，回来时打不开旧稿，随后的重试把空稿写回覆盖。
    @MainActor @Test func switchingMacsKeepsThePreviousMacDraft() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let url = folder.appending(path: "drafts.sqlite")
        let saved = DraftRecord(text: "未发送", uncertain: "待核对")
        try LocalDesktopDrafts(location: url).save(saved, host: "A")
        let db = LocalDesktopDrafts(location: url)
        let window = DraftWindow()
        _ = try window.open("A", storage: db)
        let other = try window.open("B", storage: db)
        window.close(other, host: "B", storage: db)
        let again = try window.open("A", storage: db)
        #expect(again.record == saved)
        #expect(window.canSave("A", storage: db))
        try db.save(again.record, host: "A")
        #expect(try LocalDesktopDrafts(location: url).read(host: "A") == saved)
    }

    // #12 宽窗口里某台 Mac 被另一个窗口占用而连接失败后，从侧栏重选同一台必须重新取得草稿写入权。
    // 防止的回归：重选时跳过取草稿，会话在没有写入权的情况下建立，新输入的内容断开后取不回。
    @MainActor @Test func reselectingABusyMacTakesItsDraftOnceReleased() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let url = folder.appending(path: "drafts.sqlite")
        let saved = DraftRecord(text: "未发送", uncertain: "待核对")
        try LocalDesktopDrafts(location: url).save(saved, host: "A")
        let db = LocalDesktopDrafts(location: url)
        let first = DraftWindow(), second = DraftWindow()
        let held = try first.open("A", storage: db)
        #expect(second.mustOpen("A", current: nil, storage: db))
        #expect(throws: DraftWindow.AccessError.busy) { try second.open("A", storage: db) }
        first.close(held, host: "A", storage: db)
        // 窗口二此时仍停在 A 的失败面板上，从侧栏再点 A。
        #expect(second.mustOpen("A", current: "A", storage: db))
        var taken = try second.open("A", storage: db)
        #expect(taken.record == saved)
        #expect(second.canSave("A", storage: db))
        // 已持有写入权后的重连不再重取，避免覆盖正在编辑的内容。
        #expect(!second.mustOpen("A", current: "A", storage: db))
        taken.text = "新编辑"
        try db.save(taken.record, host: "A")
        second.close(taken, host: "A", storage: db)
        #expect(try LocalDesktopDrafts(location: url).read(host: "A")?.text == "新编辑")
        #expect(try first.open("A", storage: db).text == "新编辑")
    }

    // #6 第一条写出后，第二条可编辑但必须等到新心跳回应才能发送。
    @Test func subsequentSendPreservesUnconfirmedText() {
        var draft = PromptDraft()
        draft.text = "A"
        _ = draft.enqueue()
        draft.written(1)
        draft.received(receipt(42))
        draft.text = "B"
        let early = draft.enqueue()
        #expect(early == nil)
        #expect(draft.record == DraftRecord(text: "B", uncertain: "A"))
        var interrupted = draft
        interrupted.retry()
        let retry = interrupted.enqueue()
        #expect(retry == nil)
        #expect(interrupted.record == DraftRecord(text: "B", uncertain: "A"))
        draft.received(receipt(1))
        let authorized = draft.enqueue()
        #expect(authorized?.msg == "B")
    }
}

extension DesktopExperienceTests {
    // #14 F15 连接有响应也不能确认一次文字投递。
    @Test func heartbeatDoesNotAcknowledgeInput() {
        var draft = PromptDraft()
        draft.text = "核对后再发送"
        let event = draft.enqueue()
        #expect(event?.t0 != nil)
        draft.written(1)
        draft.received(receipt(1, type: "pong"))
        #expect(draft.record.uncertain == "核对后再发送")
    }

    // #14 不允许超出主机接收上限后清空草稿。
    @Test func draftChecksUTF8ByteLimitBeforeClearing() {
        for size in 65_535...65_537 {
            var draft = PromptDraft()
            let original = String(repeating: "中", count: 21_845) + String(repeating: "x", count: size - 65_535)
            draft.text = original
            #expect(draft.canSubmit == (size <= 65_536))
            let sent = draft.enqueue()
            #expect((sent != nil) == (size <= 65_536))
            #expect(draft.text.utf8.count == (size > 65_536 ? size : 0))
        }
    }
}

private func receipt(_ id: Int, type: String = "textReceipt", posted: Bool = true) -> DesktopUpdate {
    DesktopUpdate(t: type, kind: posted ? "posted" : "rejected", mirrored: nil, t0: id,
                  x: nil, y: nil, hx: nil, hy: nil, visible: nil, img: nil, msg: nil, code: nil)
}

extension DesktopExperienceTests {
    // #14 F12。按键在入队时绑定正文。排队期间收到回执不能让已经按下的回车失去关联。
    @Test func queuedReturnDependsOnTheDraftAtKeyDown() throws {
        var draft = PromptDraft()
        draft.text = "first"
        let first = try #require(draft.enqueue()?.t0)
        let queued = draft.linkingReturn(DesktopShortcut.commandReturn.events)
        #expect(queued.map(\.afterText) == [first, nil])
        draft.written(first)
        draft.received(receipt(first + 1))
        let scoped = DesktopShortcut.commandReturn.scopedEvent(bundle: "app")
        let keys = [scoped, DesktopInput(t: "key", code: 88, down: true),
                    DesktopInput(t: "key", code: 40, down: false), DesktopSymbol.at.event(bundle: "app")]
        #expect(draft.linkingReturn(keys).map(\.afterText) == [first, first, nil, nil])
        #expect(draft.linkingReturn(DesktopInput.key(42)).allSatisfy { $0.afterText == nil })
        draft.received(receipt(first, posted: false))
        #expect(draft.needsReview && draft.text == "first")
        let decoded = try JSONDecoder().decode(DesktopInput.self, from: queued[0].packet().dropFirst())
        #expect(decoded.afterText == first && decoded.mods == 8)
        #expect(draft.linkingReturn(DesktopInput.key(40)).allSatisfy { $0.afterText == nil })
        draft.dismissReview()
        let second = try #require(draft.enqueue()?.t0)
        #expect(first != second)
        #expect(draft.linkingReturn(DesktopInput.key(40)).first?.afterText == second)
        draft.retry()
        #expect(draft.linkingReturn([scoped]).first?.afterText == nil)
    }

    @Test func rejectedPromptNeverOverwritesFollowingDraft() {
        var draft = PromptDraft()
        draft.text = "first"
        _ = draft.enqueue()
        draft.text = "second"
        draft.received(receipt(1, posted: false))
        draft.written(1)
        #expect(draft.record == DraftRecord(text: "second", uncertain: "first"))
        #expect(!draft.canSubmit)
        draft.dismissReview()
        _ = draft.enqueue()
        draft.written(1)
        draft.received(receipt(1))
        #expect(draft.pending == "second")
        draft.received(receipt(2))
        #expect(draft.record.uncertain == nil)
    }
}

extension DesktopExperienceTests {
    @Test func selectedTextDoesNotCrossRequestsOrSurviveClosing() throws {
        let bytes = Data(#"{"t":"selection","kind":"text","t0":42,"msg":"  git status\n中文"}"#.utf8)
        let reply = try JSONDecoder().decode(DesktopUpdate.self, from: bytes)
        var model = DesktopSelection()
        #expect(model.request(id: 41).t0 == 41)
        model.receive(reply)
        #expect(model.result == nil && model.pending == 41)
        _ = model.request(id: 42)
        model.timeout(41)
        model.receive(reply)
        #expect(model.result == .text("  git status\n中文"))
        #expect(model.pending == nil)
        model = DesktopSelection()
        model.receive(reply)
        #expect(model.result == nil)
        _ = model.request(id: 42)
        model.timeout(42)
        model.receive(reply)
        #expect(model.result == .unavailable)
    }

    @Test func rejectedSelectionNeverExposesPayload() throws {
        var model = DesktopSelection()
        for kind in ["unavailable", "oversized"] {
            _ = model.request(id: 1)
            let data = try JSONSerialization.data(withJSONObject: ["t": "selection", "kind": kind, "t0": 1, "msg": "private"])
            model.receive(try JSONDecoder().decode(DesktopUpdate.self, from: data))
            #expect(model.result == (kind == "oversized" ? .oversized : .unavailable))
        }
    }
}

extension DesktopExperienceTests {
    private func soundBlock(id: Int) throws -> DesktopSound {
        let floats = [Float](repeating: 0.5, count: 480)
        let packet = try #require(floats.withUnsafeBufferPointer { DesktopSound.pack(id: id, floats: $0) })
        return try #require(DesktopSound(packet: packet))
    }

    @Test func systemSoundRejectsStaleAndMalformedPacketsAndBoundsLatency() throws {
        let block = try soundBlock(id: 52)
        var queue = SoundQueue(id: 52)
        let stale = try soundBlock(id: 51)
        let acceptedStale = queue.enqueue(stale)
        #expect(!acceptedStale)
        for _ in 0..<10 { let accepted = queue.enqueue(block); #expect(accepted) }
        let overflow = queue.enqueue(block)
        #expect(!overflow)
        queue.played(480, id: 51)
        let outdated = queue.enqueue(block)
        #expect(!outdated)
        queue.played(480, id: 52)
        let recovered = queue.enqueue(block)
        #expect(recovered)
        for bytes in [Data(), Data([5]), Data([5]) + Data(repeating: 0, count: 9),
                      Data([5]) + Data(repeating: 0, count: 9610), Data(repeating: 1, count: 11)] {
            #expect(DesktopSound(packet: bytes) == nil)
        }
    }

    // 高运动整改：PCM 系统声音约 774 kbps，在 1 至 2 Mbps 链路上与视频争抢带宽。新版手机请求 Opus，
    // 旧主机忽略该字段继续发 PCM，两种记录都要能播放。
    @MainActor @Test func soundRequestAsksForOpusAndOpusRecordsDecodeToPlayableBlocks() throws {
        let playback = SoundPlayback(renderer: .init(start: {}, play: { _ in }, stop: {}))
        let request = playback.begin(id: 9)
        #expect(request.t == "sound" && request.down == true && request.kind == SoundOpusPacket.request)
        let encoder = try MicEncoder(rate: 48_000, frames: SoundOpusPacket.frames, bitRate: SoundOpusPacket.bitRate)
        let tone = (0..<9_600).map { Float(sin(Double($0) * 2 * .pi * 440 / 48_000)) * 0.5 }
        let opus = try encoder.encode(tone.withUnsafeBufferPointer { Data(buffer: $0) })
        #expect(opus.count == 10)
        let decoder = try SoundOpusDecoder(id: 9)
        var frames = 0
        for (index, payload) in opus.enumerated() {
            let bytes = SoundOpusPacket(id: 9, micros: 1_000 + index * 20_000, opus: payload).bytes
            let packet = try #require(SoundOpusPacket(packet: bytes))
            #expect(packet.id == 9 && packet.micros == 1_000 + index * 20_000 && packet.opus == payload)
            if let block = try decoder.decode(packet, wireBytes: bytes.count) {
                #expect(block.id == 9 && block.hostMicros == packet.micros && block.wireBytes == bytes.count)
                #expect(block.count <= SoundOpusPacket.frames)
                frames += block.count
            }
        }
        #expect(frames > 8_000 && frames <= 9_600)
        // 每 20 ms 一个记录，含头部约 70 kbps 以内，约为 PCM 的十分之一。
        let bytes = opus.reduce(0) { $0 + $1.count + 17 }
        #expect(bytes * 8 * 5 <= 70_000)
        #expect(throws: LinkError.self) { try decoder.decode(SoundOpusPacket(id: 8, micros: 0, opus: opus[0]), wireBytes: 0) }
        for bytes in [Data(), Data([6]), Data([6]) + Data(repeating: 0, count: 16), Data([5]) + Data(repeating: 0, count: 20)] {
            #expect(SoundOpusPacket(packet: bytes) == nil)
        }
    }

    @MainActor @Test func audioRequiresMatchingConfirmationAndStopsExactlyOnce() throws {
        var actions: [String] = []
        let playback = SoundPlayback(renderer: .init(start: { actions.append("start") },
            play: { _ in actions.append("play") }, stop: { actions.append("stop") }))
        let response = try JSONDecoder().decode(DesktopUpdate.self, from: Data(#"{"t":"sound","t0":52,"kind":"on"}"#.utf8))
        let block = try soundBlock(id: 52)
        _ = playback.begin(id: 51)
        #expect(playback.accept(response) == nil)
        playback.receive(block)
        #expect(actions.isEmpty)
        _ = playback.end()
        _ = playback.begin(id: 52)
        playback.receive(block)
        #expect(playback.accept(response) == nil)
        playback.receive(try soundBlock(id: 51))
        playback.receive(block)
        #expect(playback.end()?.down == false)
        #expect(playback.end() == nil)
        playback.receive(block)
        #expect(playback.accept(response) == nil)
        #expect(actions == ["start", "play", "stop"])
    }

    @MainActor @Test func playbackFailureRequestsHostShutdown() throws {
        var stopped = false
        let playback = SoundPlayback(renderer: .init(start: { throw LinkError.rejected }, play: { _ in }, stop: { stopped = true }))
        _ = playback.begin(id: 3)
        let reply = try JSONDecoder().decode(DesktopUpdate.self, from: Data(#"{"t":"sound","t0":3,"kind":"on"}"#.utf8))
        let stop = playback.accept(reply)
        #expect(stopped && playback.failed && !playback.playing)
        #expect(stop?.t0 == 3 && stop?.down == false)
    }
}

extension DesktopExperienceTests {
    private func audioOn(_ id: Int) throws -> DesktopUpdate {
        let data = try JSONSerialization.data(withJSONObject: ["t": "sound", "kind": "on", "t0": id])
        return try JSONDecoder().decode(DesktopUpdate.self, from: data)
    }

    // #14 H02 暂停原因彼此独立，最后一个解除时只协商一次，旧回执和尾包无效。
    @MainActor @Test func playbackRestartsAfterAllPausesAndRejectsPriorPackets() throws {
        var actions = [String]()
        let playback = SoundPlayback(renderer: .init(start: { actions.append("start") },
            play: { actions.append("play \($0.id)") }, stop: { actions.append("stop") }))
        _ = playback.begin(id: 11)
        _ = playback.accept(try audioOn(11))
        let stop = playback.pause(.input)
        #expect(stop?.t0 == 11 && stop?.down == false && playback.enabled && playback.waitingForInput)
        #expect(playback.pause(.display) == nil)
        #expect(playback.handle(.interrupted, id: 12) == nil)
        #expect(playback.resume(.display, id: 13) == nil)
        #expect(playback.resume(.input, id: 14) == nil)
        let restart = playback.handle(.ended(true), id: 15)
        #expect(restart?.t0 == 15 && restart?.down == true)
        #expect(playback.handle(.ended(true), id: 16) == nil)
        _ = playback.accept(try audioOn(11))
        #expect(!playback.playing)
        _ = playback.accept(try audioOn(15))
        playback.receive(try soundBlock(id: 11))
        playback.receive(try soundBlock(id: 15))
        #expect(actions == ["start", "stop", "start", "play 15"])
    }

    @MainActor @Test func headphoneLossOrManualStopCancelsDeferredPlayback() throws {
        for event in [SoundEvent.removed, .ended(false), .reset] {
            let playback = SoundPlayback(renderer: .init(start: {}, play: { _ in }, stop: {}))
            _ = playback.begin(id: 1)
            _ = playback.handle(.interrupted, id: 2)
            _ = playback.handle(event, id: 3)
            #expect(!playback.enabled && playback.handle(.ended(true), id: 4) == nil)
            _ = playback.begin(id: 5)
            _ = playback.pause(.input)
            playback.end()
            #expect(playback.resume(.input, id: 6) == nil && !playback.enabled)
        }
        var external = true
        var played = 0
        let playback = SoundPlayback(renderer: .init(start: {}, play: { _ in played += 1 }, stop: {},
                                                       externalOutput: { external }))
        _ = playback.begin(id: 11)
        _ = playback.accept(try audioOn(11))
        _ = playback.pause(.input)
        external = false
        _ = playback.resume(.input, id: 12)
        let stop = playback.accept(try audioOn(12))
        playback.receive(try soundBlock(id: 12))
        #expect(stop?.down == false && !playback.enabled && played == 0)
    }

    @MainActor @Test func rebuildOnlyTheStoppedPlaybackEngine() throws {
        let engine = NSObject(), other = NSObject()
        var running = true
        let playback = SoundPlayback(renderer: .init(start: {}, play: { _ in }, stop: {},
            engineID: { ObjectIdentifier(engine) }, running: { running }))
        _ = playback.begin(id: 51)
        _ = playback.accept(try audioOn(51))
        let event = SoundEvent.configuration(ObjectIdentifier(engine))
        #expect(playback.handle(event, id: 52) == nil)
        running = false
        #expect(playback.handle(.configuration(ObjectIdentifier(other)), id: 53) == nil)
        #expect(playback.handle(event, id: 54)?.down == false)
        #expect(playback.outputRevision == 1 && !playback.playing)
        #expect(playback.resume(.output, id: 55)?.t0 == 55)
    }

    @MainActor @Test func audioNotificationsAreDeliveredOnMainFromBackgroundPosts() async {
        let center = NotificationCenter()
        let (stream, sink) = AsyncStream<SoundEvent>.makeStream()
        let token = SoundEvent.events(center).sink { event in
            MainActor.assertIsolated()
            sink.yield(event)
        }
        defer { token.cancel(); sink.finish() }
        let worker = Task.detached {
            for _ in 0..<10 {
                center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
                center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                    AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
                center.post(name: AVAudioSession.routeChangeNotification, object: nil, userInfo: [
                    AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            }
        }
        await worker.value
        DispatchQueue.main.async { sink.finish() }
        var events = [SoundEvent]()
        for await event in stream { events.append(event) }
        #expect(events == Array(repeating: [SoundEvent.interrupted, .ended(true), .removed], count: 10).flatMap { $0 })
    }
}
