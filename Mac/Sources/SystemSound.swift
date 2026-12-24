import AVFoundation
import CoreAudio
import ScreenCaptureKit

/// ScreenCaptureKit delivers Float32 linear PCM for the requested mono stream.
/// 手机声明支持时编码为 20 ms Opus（约 64 kbps），否则保持 16 位 PCM（约 768 kbps）兼容旧版手机。
final class SystemSound: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var request: Int?
    // 只在采集回调中使用。每个请求一个编码器，换请求时重建，Opus 状态不跨请求。
    private var encoder: MicEncoder?
    private let slots = DispatchSemaphore(value: 4)
    private let micros: @Sendable () -> Int
    private let publish: @Sendable (Int, [Data], @escaping @Sendable () -> Void) -> Void

    init(micros: @escaping @Sendable () -> Int = { DesktopInput.monotonicMicros },
         publish: @escaping @Sendable (Int, [Data], @escaping @Sendable () -> Void) -> Void) {
        self.micros = micros
        self.publish = publish
    }

    /// 编码器创建失败时退回 PCM，手机两种记录都能播放。
    func enable(_ id: Int?, opus: Bool = false) {
        let next = id != nil && opus ? try? MicEncoder(rate: Double(DesktopSound.rate), frames: SoundOpusPacket.frames,
                                                        bitRate: SoundOpusPacket.bitRate) : nil
        lock.withLock {
            request = id
            encoder = next
        }
    }

    var codec: String { lock.withLock { encoder == nil ? "pcm" : "opus" } }

    static func packet(_ sample: CMSampleBuffer, id: Int) -> Data? {
        floats(sample)?.withUnsafeBytes { DesktopSound.pack(id: id, floats: $0.bindMemory(to: Float.self)) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        receive(sampleBuffer)
    }

    func receive(_ sampleBuffer: CMSampleBuffer) {
        let arrived = micros()
        guard let (id, encoder) = lock.withLock({ request.map { ($0, encoder) } }) else { return }
        // Opus 编码器必须连续接收样点，在取发送槽位之前编码。槽位满时丢弃已编码的包。
        let packets = encoder.map { Self.opus(sampleBuffer, id: id, encoder: $0, arrived: arrived) } ?? []
        guard slots.wait(timeout: .now()) == .success else { return }
        if encoder != nil {
            guard !packets.isEmpty else { slots.signal(); return }
            publish(id, packets) { [slots] in slots.signal() }
            return
        }
        guard let packet = Self.packet(sampleBuffer, id: id) else { slots.signal(); return }
        publish(id, [packet]) { [slots] in slots.signal() }
    }

    /// 每包首个样点的采集时刻按本缓冲到达时刻倒推，与视频帧的主机入队时刻同一口径。
    static func opus(_ sample: CMSampleBuffer, id: Int, encoder: MicEncoder, arrived: Int) -> [Data] {
        guard let floats = floats(sample) else { return [] }
        let pending = encoder.buffered
        guard let encoded = try? encoder.encode(floats) else { return [] }
        let total = pending + floats.count / MemoryLayout<Float>.stride
        return encoded.enumerated().map { index, opus in
            let offset = (total - index * SoundOpusPacket.frames) * 1_000_000 / DesktopSound.rate
            return SoundOpusPacket(id: id, micros: arrived - offset, opus: opus).bytes
        }
    }

    private static func floats(_ sample: CMSampleBuffer) -> Data? {
        guard sample.isValid, let format = sample.formatDescription,
              let desc = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              desc.mFormatID == kAudioFormatLinearPCM, desc.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              desc.mSampleRate == Double(DesktopSound.rate), desc.mChannelsPerFrame == 1,
              desc.mBitsPerChannel == 32, desc.mBytesPerFrame == 4,
              (1...DesktopSound.maxFrames).contains(sample.numSamples) else { return nil }
        var block: CMBlockBuffer?
        var list = AudioBufferList()
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample,
            bufferListSizeNeededOut: nil, bufferListOut: &list, bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment), blockBufferOut: &block)
        guard status == noErr, list.mNumberBuffers == 1, let raw = list.mBuffers.mData,
              list.mBuffers.mDataByteSize >= sample.numSamples * 4 else { return nil }
        return withExtendedLifetime(block) { Data(bytes: raw, count: sample.numSamples * 4) }
    }
}

/// 屏幕采集只读取系统混音。记录输出变化以核对会话结束时是否保留了用户的选择，
/// 不设置默认输出，也不导出设备编号、名称或 UID。
struct SoundRoute {
    struct Output: Equatable {
        enum Kind: String { case builtIn, bluetooth, external }
        let id: AudioDeviceID
        let kind: Kind

        static func current() -> Self? {
            func read(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
                var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                         mElement: kAudioObjectPropertyElementMain)
                var data: UInt32 = 0
                var length = UInt32(MemoryLayout<UInt32>.size)
                guard AudioObjectGetPropertyData(object, &address, 0, nil, &length, &data) == noErr else { return nil }
                return data
            }
            guard let id = read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
                  id != kAudioObjectUnknown, let transport = read(id, kAudioDevicePropertyTransportType) else { return nil }
            switch transport {
            case kAudioDeviceTransportTypeBuiltIn: return Self(id: id, kind: .builtIn)
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return Self(id: id, kind: .bluetooth)
            default: return Self(id: id, kind: .external)
            }
        }
    }

    let original: Output?
    private(set) var current: Output?
    private(set) var changes = 0

    init(_ output: Output?) { original = output; current = output }

    mutating func observe(_ output: Output?) -> Bool {
        guard current != output else { return false }
        changes += 1
        current = output
        return true
    }

    var summary: String {
        let same = original == nil || current == nil ? "unknown" : (current == original ? "yes" : "no")
        return "sound output initial=\(original?.kind.rawValue ?? "unknown") current=\(current?.kind.rawValue ?? "unknown") changes=\(changes) same=\(same)"
    }
}
