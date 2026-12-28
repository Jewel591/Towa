import AppKit
import Carbon.HIToolbox
import CoreAudio

/// 仅解析微信输入法已提交的当前设置区。未启用、未知格式或不支持的组合键不猜测。
struct WeTypeVoice: Equatable {
    let key: UInt16
    let automatic: Bool
    static let bundle = "com.tencent.inputmethod.wetype"

    enum Setup: Equatable {
        case ready(WeTypeVoice)
        /// 按住说话可用，但麦克风固定选了其他设备，收不到手机的声音。
        case otherMicrophone
        case unavailable
    }

    static func parse(_ data: Data) -> Setup {
        guard data.count >= 8 else { return .unavailable }
        let length = data.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
        guard length <= data.count - 4 else { return .unavailable }
        var bytes = data[4..<(4 + length)]
        func number(_ bytes: inout Data) -> Int? {
            var value = 0
            for shift in stride(from: 0, through: 28, by: 7) {
                guard let byte = bytes.popFirst() else { return nil }
                value |= Int(byte & 127) << shift
                if byte < 128 { return value }
            }
            return nil
        }
        func blob(_ bytes: inout Data) -> Data? {
            guard let n = number(&bytes), n <= bytes.count else { return nil }
            let part = bytes.prefix(n)
            bytes = bytes.dropFirst(n)
            return part
        }
        guard number(&bytes) != nil else { return .unavailable }
        var settings = [String: Data]()
        while !bytes.isEmpty {
            guard let name = blob(&bytes), let value = blob(&bytes) else { return .unavailable }
            let key = String(decoding: name, as: UTF8.self)
            switch key {
            case "voicePTTHotKey", "voiceShortcutGlobalEnabled", "voicePTTShortcut_modifiers",
                 "voicePTTShortcut_tapCount", "voicePTTShortcut_keyCodes", "voice.input.preferredDeviceUID.v2":
                settings[key] = value.isEmpty ? nil : value
            default: break
            }
        }
        guard settings["voicePTTHotKey"] == Data([1]),
              settings["voiceShortcutGlobalEnabled"] != Data([0]),
              settings["voicePTTShortcut_modifiers"] == Data([0]),
              settings["voicePTTShortcut_tapCount"] == Data([1]),
              var codes = settings["voicePTTShortcut_keyCodes"], let json = blob(&codes),
              let keys = try? JSONDecoder().decode([UInt16].self, from: json),
              keys.count == 1, flags(for: keys[0]) != nil,
              var source = settings["voice.input.preferredDeviceUID.v2"], let uid = blob(&source) else { return .unavailable }
        let name = String(decoding: uid, as: UTF8.self)
        guard name == "__wetype_auto__" || name == MicrophoneDevice.uid else { return .otherMicrophone }
        return .ready(Self(key: keys[0], automatic: name == "__wetype_auto__"))
    }

    static func flags(for key: UInt16) -> CGEventFlags? {
        switch key {
        case 63: return .maskSecondaryFn
        case 54, 55: return .maskCommand
        case 56, 60: return .maskShift
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        default: return nil
        }
    }
}

struct PhoneVoiceSource {
    var dictationUID: () -> String?
    var selected: () -> pid_t?
    var settings: () -> WeTypeVoice.Setup
    var inputs: (pid_t) -> [AudioDeviceID]?

    @MainActor static let local = Self(dictationUID: {
        UserDefaults(suiteName: "com.apple.speech.recognition.AppleSpeechRecognition.prefs")?
            .string(forKey: "DictationIMMicrophoneIdentifier")
    }, selected: {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyBundleID),
              Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String == WeTypeVoice.bundle else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: WeTypeVoice.bundle).first?.processIdentifier
    }, settings: {
        let url = URL.applicationSupportDirectory.appendingPathComponent("WeType/mmkv/wetype.settings")
        guard let data = try? Data(contentsOf: url) else { return .unavailable }
        return WeTypeVoice.parse(data)
    }, inputs: { pid in
        var lookup = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var process: AudioObjectID = 0, n = UInt32(MemoryLayout<AudioObjectID>.size), target = pid
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &lookup, UInt32(MemoryLayout<pid_t>.size),
                                         &target, &n, &process) == noErr, process != 0 else { return nil }
        var active: UInt32 = 0
        lookup.mSelector = kAudioProcessPropertyIsRunningInput
        guard AudioObjectGetPropertyData(process, &lookup, 0, nil, &n, &active) == noErr else { return nil }
        guard active != 0 else { return [] }
        lookup.mSelector = kAudioProcessPropertyDevices
        lookup.mScope = kAudioObjectPropertyScopeInput
        guard AudioObjectGetPropertyDataSize(process, &lookup, 0, nil, &n) == noErr, n > 0 else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(n) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(process, &lookup, 0, nil, &n, &ids) == noErr else { return nil }
        return ids
    })
}

/// 手机先送达音频，才允许触发指定语音入口。每次仅持有一个可释放的按键。
@MainActor final class PhoneVoice {
    enum Mode: String { case dictate, weType }
    enum Action: Equatable { case wait, dictate, hold(UInt16), stop }
    let mode: Mode
    private let source: PhoneVoiceSource
    private var start: ContinuousClock.Instant
    private var lastPacket: ContinuousClock.Instant
    private var packets = 0
    private var triggered = false
    private var confirmed = false
    private var process: pid_t?
    private(set) var held: UInt16?

    init(_ mode: Mode, source: PhoneVoiceSource, now: ContinuousClock.Instant) {
        self.mode = mode
        self.source = source
        start = now
        lastPacket = now
    }

    func step(now: ContinuousClock.Instant, decoded: Int, device: AudioDeviceID, isDefault: Bool, consuming: Bool) -> Action {
        guard isDefault else { return .stop }
        if decoded > packets { lastPacket = now; packets = decoded }
        guard now - lastPacket < .seconds(3) else { return .stop }
        if mode == .dictate && source.dictationUID() != MicrophoneDevice.uid { return .stop }
        if !triggered {
            guard decoded > 0 else { return .wait }
            start = now
            triggered = true
            if mode == .dictate { return .dictate }
            guard let pid = source.selected(), case .ready(let config) = source.settings(),
                  source.inputs(pid)?.isEmpty != false else { return .stop }
            process = pid
            held = config.key
            return .hold(config.key)
        }
        var receiving = consuming
        if let process {
            guard source.selected() == process, now - start < .seconds(120) else { return .stop }
            let inputs = source.inputs(process) ?? []
            guard inputs.isEmpty || inputs == [device] else { return .stop }
            receiving = consuming && inputs == [device]
        }
        if receiving { confirmed = true }
        else if confirmed || now - start >= .seconds(4) { return .stop }
        return .wait
    }
}
