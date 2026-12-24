import AVFoundation
import CoreAudio

final class MicrophoneDecoder {
    private let converter: AVAudioConverter
    private let input: AVAudioCompressedBuffer
    private let output: AVAudioPCMBuffer

    init() throws {
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let opus = AVAudioFormat(streamDescription: &description),
              let pcm = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let converter = AVAudioConverter(from: opus, to: pcm),
              let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 480) else { throw MicEncoder.Failure.format }
        self.converter = converter
        self.output = output
        input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: 1275)
    }

    func decode(_ packet: MicPacket) throws -> (Data, Float) {
        guard (1...1275).contains(packet.opus.count) else { throw LinkError.malformed }
        input.packetCount = 1
        input.byteLength = UInt32(packet.opus.count)
        packet.opus.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.opus.count)
        input.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                    mDataByteSize: input.byteLength)
        output.frameLength = 0
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { [input] _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, let samples = output.floatChannelData?[0] else { throw MicEncoder.Failure.conversion }
        // Core Audio can trim the encoder delay from the first packet. Preserve its time slot.
        let count = Int(output.frameLength)
        var block = Data(count: 480 * MemoryLayout<Float>.stride)
        var peak: Float = 0
        block.withUnsafeMutableBytes { bytes in
            let floats = bytes.bindMemory(to: Float.self)
            for i in 0..<count {
                let sample = samples[i].isFinite ? max(-1, min(1, samples[i])) : 0
                floats[480 - count + i] = sample
                peak = max(peak, abs(sample))
            }
        }
        return (block, peak)
    }
}

struct MicrophoneDevice {
    static let uid = "org.towa.community.Microphone"
    struct Stats: Equatable {
        var clients: UInt64
        var written: UInt64
        var delivered: UInt64
    }

    let id: AudioDeviceID
    let stats: () -> Stats?
    let write: (Data) -> Bool
    let current: () -> AudioDeviceID?
    let select: (AudioDeviceID) -> Bool

    static func discover() -> Self? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
            .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        }
        var translate = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var uid = Self.uid as CFString
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(system, &translate, UInt32(MemoryLayout<CFString>.size), ptr, &size, &id)
        }
        var transport = address(0x74776D31) // 'twm1'
        guard status == noErr, id != kAudioObjectUnknown, AudioObjectHasProperty(id, &transport) else { return nil }
        return Self(id: id, stats: {
            var value: Unmanaged<CFData>?
            var length = UInt32(MemoryLayout.size(ofValue: value))
            guard AudioObjectGetPropertyData(id, &transport, 0, nil, &length, &value) == noErr,
                  let data = value?.takeRetainedValue() as Data?, data.count == 24 else { return nil }
            return data.withUnsafeBytes { bytes in
                Stats(clients: bytes.loadUnaligned(as: UInt64.self),
                      written: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self),
                      delivered: bytes.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
            }
        }, write: { block in
            let value = block as CFData
            return withUnsafePointer(to: value) { ptr in
                AudioObjectSetPropertyData(id, &transport, 0, nil, UInt32(MemoryLayout<CFData>.size), ptr) == noErr
            }
        }, current: {
            var property = address(kAudioHardwarePropertyDefaultInputDevice)
            var value: AudioDeviceID = 0
            var length = UInt32(MemoryLayout.size(ofValue: value))
            guard AudioObjectGetPropertyData(system, &property, 0, nil, &length, &value) == noErr, value != 0 else { return nil }
            return value
        }, select: { target in
            var property = address(kAudioHardwarePropertyDefaultInputDevice)
            var value = target
            return AudioObjectSetPropertyData(system, &property, 0, nil, UInt32(MemoryLayout.size(ofValue: value)), &value) == noErr
        })
    }
}

@MainActor final class MicrophoneBridge {
    private let device: MicrophoneDevice
    private let original: AudioDeviceID
    private var decoder: MicrophoneDecoder?
    private let initial: MicrophoneDevice.Stats
    private(set) var received = 0
    private(set) var decoded = 0
    private(set) var peak: Float = 0
    private(set) var open = true
    private(set) var listening: Bool?
    let request: Int

    init(device: MicrophoneDevice, request: Int) throws {
        guard let original = device.current(), let stats = device.stats(),
              original == device.id || device.select(device.id) else { throw LinkError.rejected }
        self.request = request
        self.device = device
        self.original = original
        initial = stats
    }

    var selected: Bool { device.current() == device.id }
    var deviceID: AudioDeviceID { device.id }
    var consuming: Bool { (device.stats()?.clients ?? 0) > 0 }

    func demand(voice: Bool = false) throws -> Bool? {
        guard open, let stats = device.stats() else { throw LinkError.closed }
        let wanted = voice || stats.clients > 0
        guard wanted != listening else { return nil }
        decoder = wanted ? try MicrophoneDecoder() : nil
        listening = wanted
        return wanted
    }

    func receive(_ packet: MicPacket) throws {
        guard open, let decoder else { return }
        received += 1
        let (block, level) = try decoder.decode(packet)
        decoded += 1
        peak = max(peak, level)
        guard device.write(block) else { throw LinkError.closed }
    }

    func diagnostics() -> String {
        let level = Int(20 * log10(max(0.0001, peak)))
        peak = 0
        var report = "mic received \(received) decoded \(decoded) dBFS \(level)"
        if let now = device.stats() {
            report += " written \(now.written &- initial.written) consumed \(now.delivered &- initial.delivered) clients \(now.clients)"
        }
        return report
    }

    @discardableResult func stop() -> Bool {
        guard open else { return true }
        open = false
        decoder = nil
        let flushed = device.write(Data())
        if original != device.id && device.current() == device.id { return device.select(original) && flushed }
        return flushed
    }
}

extension DriverState {
    static func inspect(present: Bool, device: MicrophoneDevice?) -> Self {
        guard let device else { return Self(present: present, loaded: false, inUse: false) }
        let current = device.current()
        return Self(present: present, loaded: true,
                    inUse: current == nil || current == device.id || device.stats()?.clients != 0)
    }
}
