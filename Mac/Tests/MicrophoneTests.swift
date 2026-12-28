import CoreGraphics
import Foundation
import Testing

@MainActor @Suite struct MicrophoneTests {
    @Test func opusFromPhoneReachesOnlyActiveConsumers() throws {
        var current: UInt32 = 7, consumers: UInt64 = 0
        var chunks: [Data] = []
        let device = MicrophoneDevice(id: 8, stats: { .init(clients: consumers, written: 0, delivered: 0) },
                                      write: { chunks.append($0); return true },
                                      current: { current }, select: { current = $0; return true })
        let bridge = try MicrophoneBridge(device: device, request: 1)
        #expect(current == 8)
        #expect(try bridge.demand() == false)
        let source = (0..<9600).map { Float(sin(Double($0) * 0.12)) * 0.25 }
        let packets = try MicEncoder(rate: 48_000).encode(source.withUnsafeBytes { Data($0) })
        try #require(packets.count >= 18)
        try bridge.receive(MicPacket(opus: packets[0], micros: 0))
        #expect(chunks.isEmpty)
        consumers = 1
        #expect(try bridge.demand() == true)
        #expect(try bridge.demand() == nil)
        var tx = WireCipher(Data(repeating: 4, count: 32)), rx = tx
        for (n, payload) in packets.enumerated() {
            let data = MicPacket(opus: payload, micros: UInt64(n * 10000)).bytes
            let clear = try rx.open(tx.seal(data))
            let packet = try #require(MicPacket.parse(clear))
            #expect(packet.micros == UInt64(n * 10000))
            try bridge.receive(packet)
        }
        #expect(bridge.peak > 0.05 && bridge.peak < 1)
        #expect(bridge.decoded == packets.count && bridge.received == packets.count)
        #expect(chunks.count == packets.count && chunks.allSatisfy { $0.count == 1920 })
        consumers = 0
        #expect(try bridge.demand() == false)
        try bridge.receive(MicPacket(opus: packets[0], micros: 0))
        #expect(chunks.count == packets.count)
        bridge.stop()
        bridge.stop()
        #expect(current == 7 && chunks.last?.isEmpty == true && chunks.count == packets.count + 1)
    }

    @Test func userInputChoiceWinsAndInvalidPacketsAreIgnored() throws {
        var current: UInt32 = 1
        let device = MicrophoneDevice(id: 2, stats: { .init(clients: 0, written: 0, delivered: 0) },
                                      write: { _ in true }, current: { current }, select: { current = $0; return true })
        let bridge = try MicrophoneBridge(device: device, request: 1)
        current = 3
        bridge.stop()
        #expect(current == 3)
        for bytes in [Data(), Data([4]), Data([4]) + Data(count: 8), Data([4]) + Data(count: 1284), Data(count: 18)] {
            #expect(MicPacket.parse(bytes) == nil)
        }
    }
}

extension MicrophoneTests {
    @Test func stopDictationNeverTriggersTheStartCommand() {
        for name in ["Start Dictation…", "开始听写", "開始聽寫..."] {
            #expect(DictationMenu.matches(name, stopping: false))
            #expect(!DictationMenu.matches(name, stopping: true))
        }
        for name in ["Stop Dictation", "结束听写", "停止聽寫"] {
            #expect(DictationMenu.matches(name, stopping: true))
            #expect(!DictationMenu.matches(name, stopping: false))
        }
        #expect(!DictationMenu.matches("Stop Dictation Recording", stopping: true))
    }
}

extension MicrophoneTests {
    @Test func systemSpeechRequiresPinnedPhoneAndDecodedAudio() {
        var uid: String? = "Studio Display"
        let source = PhoneVoiceSource(dictationUID: { uid }, selected: { nil }, settings: { .unavailable }, inputs: { _ in nil })
        let now = ContinuousClock.now
        func action(_ voice: PhoneVoice, _ decoded: Int, _ active: Bool = true, after seconds: Int = 0) -> PhoneVoice.Action {
            voice.step(now: now + .seconds(seconds), decoded: decoded, device: 9, isDefault: true, consuming: active)
        }
        let voice = PhoneVoice(.dictate, source: source, now: now)
        #expect(action(voice, 1) == .stop)
        uid = nil
        #expect(action(voice, 1) == .stop)
        uid = MicrophoneDevice.uid
        #expect(action(voice, 0) == .wait)
        #expect(action(voice, 1) == .dictate)
        #expect(action(voice, 2) == .wait)
        #expect(action(voice, 2, after: 3) == .stop)
        uid = "MacBook"
        #expect(action(voice, 3) == .stop)
    }

    @Test func weTypeReadsConfiguredHoldKeyAndRejectsOtherDevices() throws {
        func file(_ key: String, _ device: String, enabled: UInt8 = 1) -> Data {
            var payload = Data([0xff, 0xff, 0xff, 7])
            func add(_ name: String, _ value: [UInt8]) {
                payload.append(UInt8(name.utf8.count))
                payload.append(contentsOf: name.utf8)
                payload.append(UInt8(value.count))
                payload.append(contentsOf: value)
            }
            add("voicePTTHotKey", [enabled])
            add("voicePTTShortcut_modifiers", [0])
            add("voicePTTShortcut_tapCount", [1])
            add("voicePTTShortcut_keyCodes", [UInt8(key.utf8.count)] + Array(key.utf8))
            add("voice.input.preferredDeviceUID.v2", [UInt8(device.utf8.count)] + Array(device.utf8))
            var n = UInt32(payload.count)
            return withUnsafeBytes(of: &n) { Data($0) } + payload
        }
        let fn = file("[63]", "__wetype_auto__")
        #expect(WeTypeVoice.parse(fn) == .ready(WeTypeVoice(key: 63, automatic: true)))
        #expect(WeTypeVoice.parse(file("[54]", MicrophoneDevice.uid)) == .ready(WeTypeVoice(key: 54, automatic: false)))
        #expect(WeTypeVoice.parse(file("[63]", "MacBook")) == .otherMicrophone)
        // 快捷键也不可用时，改麦克风解决不了问题。
        #expect(WeTypeVoice.parse(file("[63]", "MacBook", enabled: 0)) == .unavailable)
        #expect(WeTypeVoice.parse(file("[63]", "__wetype_auto__", enabled: 0)) == .unavailable)
        #expect(WeTypeVoice.parse(file("[0]", "__wetype_auto__")) == .unavailable)
        #expect(WeTypeVoice.parse(fn.dropLast()) == .unavailable)
        #expect(WeTypeVoice.parse(fn + file("[54]", "MacBook")) == .ready(WeTypeVoice(key: 63, automatic: true)))
    }

    @Test func weTypeChecksActualConsumerAndReleasesConfiguredKey() {
        let now = ContinuousClock.now
        var inputs: [UInt32] = []
        let source = PhoneVoiceSource(dictationUID: { nil }, selected: { 13 },
            settings: { .ready(WeTypeVoice(key: 54, automatic: true)) }, inputs: { _ in inputs })
        let voice = PhoneVoice(.weType, source: source, now: now)
        func next(_ n: Int, _ selected: Bool = true) -> PhoneVoice.Action {
            voice.step(now: now, decoded: n, device: 8, isDefault: selected, consuming: !inputs.isEmpty)
        }
        #expect(next(0) == .wait)
        #expect(next(1) == .hold(54))
        inputs = [8]
        #expect(next(2) == .wait)
        #expect(next(3, false) == .stop)
        inputs = [7]
        #expect(next(4) == .stop)
        inputs = []
        #expect(next(5) == .stop)
        var events: [CGEvent] = []
        let input = RemoteInput(post: { events.append($0) }, now: { 0 })
        input.voiceKey(54, down: true)
        if let key = voice.held { input.voiceKey(key, down: false) }
        #expect(events.map(\.type) == [.flagsChanged, .flagsChanged])
        #expect(events.map(\.flags) == [.maskCommand, []])
    }
}
