import AVFoundation
import Foundation

nonisolated struct MicPacket: Sendable {
    let opus: Data
    let micros: UInt64

    var bytes: Data {
        var result = Data([0x04])
        withUnsafeBytes(of: micros.bigEndian) { result.append(contentsOf: $0) }
        result.append(opus)
        return result
    }
}

// 每个编码器只在自己的消费任务中使用。音频回调只复制输入，不做编码或网络 I/O。
nonisolated final class MicEncoder {
    enum Failure: Error { case format, conversion }
    private let pcm: AVAudioFormat
    private let input: AVAudioFormat
    private let resampler: AVAudioConverter?
    private let encoder: AVAudioConverter
    private let compressed: AVAudioCompressedBuffer
    private let block: AVAudioPCMBuffer
    private let frames: Int
    private var filled = 0
    /// 尚未凑满一包的样点数。系统声音据此推算每包首个样点的采集时刻。
    var buffered: Int { filled }

    /// 麦克风使用 10 ms、32 kbps。系统声音使用 20 ms、64 kbps，见 SoundOpusPacket。
    init(rate: Double, frames: Int = 480, bitRate: Int = 32_000) throws {
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(frames), mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard rate > 0, let input = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let pcm = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let opus = AVAudioFormat(streamDescription: &description),
              let encoder = AVAudioConverter(from: pcm, to: opus),
              let block = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(frames)) else { throw Failure.format }
        self.input = input
        self.pcm = pcm
        self.block = block
        self.frames = frames
        self.encoder = encoder
        encoder.bitRate = bitRate
        compressed = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: encoder.maximumOutputPacketSize)
        resampler = rate == 48_000 ? nil : AVAudioConverter(from: input, to: pcm)
        if rate != 48_000 && resampler == nil { throw Failure.format }
    }

    private func convert(_ converter: AVAudioConverter, _ source: AVAudioPCMBuffer, to output: AVAudioBuffer) throws {
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return source
        }
        if status == .error { throw error ?? Failure.conversion }
    }

    func encode(_ samples: Data) throws -> [Data] {
        let count = samples.count / MemoryLayout<Float>.stride
        guard count > 0 else { return [] }
        var result = [Data]()
        if let resampler {
            let capacity = AVAudioFrameCount(ceil(Double(count) * 48_000 / input.sampleRate)) + 64
            guard let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(count)),
                  let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: capacity) else { throw Failure.format }
            source.frameLength = AVAudioFrameCount(count)
            samples.copyBytes(to: UnsafeMutableRawBufferPointer(start: source.floatChannelData![0], count: count * 4))
            try convert(resampler, source, to: output)
            try consume(output.floatChannelData![0], count: Int(output.frameLength), into: &result)
        } else {
            try samples.withUnsafeBytes { bytes in
                try consume(bytes.bindMemory(to: Float.self).baseAddress!, count: count, into: &result)
            }
        }
        return result
    }

    private func consume(_ source: UnsafePointer<Float>, count: Int, into result: inout [Data]) throws {
        var index = 0
        while index < count {
            let n = min(frames - filled, count - index)
            block.floatChannelData![0].advanced(by: filled).update(from: source.advanced(by: index), count: n)
            index += n
            filled += n
            guard filled == frames else { continue }
            filled = 0
            block.frameLength = AVAudioFrameCount(frames)
            compressed.packetCount = 0
            compressed.byteLength = 0
            try convert(encoder, block, to: compressed)
            if compressed.packetCount == 1 {
                result.append(Data(bytes: compressed.data, count: Int(compressed.byteLength)))
            }
        }
    }
}

nonisolated extension MicPacket {
    static func parse(_ bytes: Data) -> Self? {
        guard bytes.first == 4, (10...1284).contains(bytes.count) else { return nil }
        let stamp = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt64.self) }
        return Self(opus: Data(bytes.dropFirst(9)), micros: UInt64(bigEndian: stamp))
    }
}

/// 手机端解码系统声音。每个请求一个实例，Opus 解码状态跨包延续。
nonisolated final class SoundOpusDecoder {
    let id: Int
    private let converter: AVAudioConverter
    private let input: AVAudioCompressedBuffer
    private let output: AVAudioPCMBuffer

    init(id: Int) throws {
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(SoundOpusPacket.frames), mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let opus = AVAudioFormat(streamDescription: &description),
              let pcm = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let converter = AVAudioConverter(from: opus, to: pcm),
              let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(SoundOpusPacket.frames))
        else { throw MicEncoder.Failure.format }
        self.id = id
        self.converter = converter
        self.output = output
        input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: 1275)
    }

    /// 返回与 PCM 记录相同的 16 位样点，后续播放路径不变。首包被裁掉的编码器延迟不补零。
    func decode(_ packet: SoundOpusPacket, wireBytes: Int) throws -> DesktopSound? {
        guard packet.id == id, (1...1275).contains(packet.opus.count) else { throw LinkError.malformed }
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
        guard status != .error, let floats = output.floatChannelData?[0] else { throw MicEncoder.Failure.conversion }
        let count = Int(output.frameLength)
        guard count > 0 else { return nil }
        var samples = Data(count: count * 2)
        samples.withUnsafeMutableBytes { bytes in
            for i in 0..<count {
                let value = floats[i].isFinite ? min(1, max(-1, floats[i])) : 0
                bytes.storeBytes(of: Int16((value * 32767).rounded()).littleEndian, toByteOffset: i * 2, as: Int16.self)
            }
        }
        return DesktopSound(id: id, samples: samples, hostMicros: packet.micros, wireBytes: wireBytes)
    }
}
