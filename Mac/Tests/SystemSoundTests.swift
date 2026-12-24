import AVFoundation
import Synchronization
import Testing

@Suite struct SystemSoundTests {
    @Test func screenAudioSampleIsConvertedAndEncryptedWithoutCapturingTheMac() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        pcm.frameLength = 480
        let samples = try #require(pcm.floatChannelData?[0])
        for i in 0..<480 { samples[i] = Float(sin(Double(i) * .pi / 24)) * 0.75 }
        var sample: CMSampleBuffer?
        var time = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
                                      presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
            sampleCount: 480, sampleTimingEntryCount: 1, sampleTimingArray: &time,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        try #require(status == noErr)
        let buffer = try #require(sample)
        try #require(CMSampleBufferSetDataBufferFromAudioBufferList(buffer, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList) == noErr)
        try #require(CMSampleBufferSetDataReady(buffer) == noErr)
        let bytes = try #require(SystemSound.packet(buffer, id: 73))
        var tx = WireCipher(Data(repeating: 7, count: 32)), rx = tx
        let clear = try rx.open(tx.seal(bytes))
        let packet = try #require(DesktopSound(packet: clear))
        #expect(packet.id == 73 && packet.count == 480)
        var decoded = [Float](repeating: 0, count: packet.count)
        packet.decode(into: &decoded)
        #expect(decoded.indices.allSatisfy { abs(decoded[$0] - samples[$0]) < 0.0001 })
    }
}

extension SystemSoundTests {
    // #14 H02 系统输出只读，蓝牙设备之间的切换也要记录，不能在报告里暴露设备编号。
    @Test func followsCurrentAudioOutputWithoutOverwritingIt() {
        let speaker = SoundRoute.Output(id: 12345, kind: .builtIn)
        let headphones = SoundRoute.Output(id: 23456, kind: .bluetooth)
        var route = SoundRoute(speaker)
        let unchanged = route.observe(speaker)
        let changed = route.observe(headphones)
        let swapped = route.observe(.init(id: 34567, kind: .bluetooth))
        #expect(!unchanged && changed && swapped && route.changes == 2)
        #expect(route.original == speaker && route.current?.id == 34567)
        #expect(route.summary == "sound output initial=builtIn current=bluetooth changes=2 same=no")
        _ = route.observe(nil)
        #expect(route.summary.hasSuffix("same=unknown"))
        _ = route.observe(speaker)
        #expect(route.summary.hasSuffix("same=yes"))
    }
}

// 高运动整改：手机请求 Opus 时系统声音按 20 ms 包压缩，带采集时刻。实测 PCM 约 774 kbps，
// 在 1 至 2 Mbps 链路上与视频争抢带宽，回显 p50 升至 5 至 7 秒。
extension SystemSoundTests {
    private func sample(_ values: [Float], at frame: Int) throws -> CMSampleBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(values.count)))
        pcm.frameLength = AVAudioFrameCount(values.count)
        for (i, value) in values.enumerated() { pcm.floatChannelData![0][i] = value }
        var time = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
                                      presentationTimeStamp: CMTime(value: Int64(frame), timescale: 48000), decodeTimeStamp: .invalid)
        var buffer: CMSampleBuffer?
        try #require(CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format.formatDescription, sampleCount: values.count, sampleTimingEntryCount: 1,
            sampleTimingArray: &time, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &buffer) == noErr)
        let result = try #require(buffer)
        try #require(CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList) == noErr)
        try #require(CMSampleBufferSetDataReady(result) == noErr)
        return result
    }

    /// 和弦、旋律与少量噪声，接近音乐的频谱。
    private func music(_ count: Int) -> [Float] {
        var seed: UInt32 = 7
        return (0..<count).map { n in
            let t = Double(n) / 48_000
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let noise = Double(Int32(bitPattern: seed)) / Double(Int32.max) * 0.02
            let chord = sin(2 * .pi * 220 * t) + 0.6 * sin(2 * .pi * 277.2 * t) + 0.5 * sin(2 * .pi * 329.6 * t)
            let melody = 0.4 * sin(2 * .pi * (660 + 220 * sin(2 * .pi * 0.5 * t)) * t)
            return Float((chord + melody) * 0.18 + noise)
        }
    }

    @Test func requestedOpusIsStampedAndKeepsMusicQuality() throws {
        let clock = Mutex(5_000_000)
        let sent = Mutex<[Data]>([])
        let sound = SystemSound(micros: { clock.withLock { $0 } }) { id, packets, done in
            #expect(id == 41)
            sent.withLock { $0 += packets }
            done()
        }
        sound.enable(41, opus: true)
        #expect(sound.codec == "opus")
        let signal = music(48_000)
        // 采集回调每次 1024 帧，与 ScreenCaptureKit 常见粒度一致，不与 960 帧的包边界对齐。
        var offset = 0
        while offset < signal.count {
            let end = min(signal.count, offset + 1024)
            clock.withLock { $0 = 5_000_000 + end * 1_000_000 / 48_000 }
            sound.receive(try sample(Array(signal[offset..<end]), at: offset))
            offset = end
        }
        let packets = try sent.withLock { try $0.map { try #require(SoundOpusPacket(packet: $0)) } }
        #expect(packets.count == 50)
        // 每包首个样点的采集时刻按 20 ms 递增，与输入时间轴一致。
        for (index, packet) in packets.enumerated() {
            #expect(abs(packet.micros - (5_000_000 + index * 20_000)) <= 1)
        }
        let wire = sent.withLock { $0.reduce(0) { $0 + $1.count } }
        #expect(wire * 8 <= 72_000)
        let decoder = try SoundOpusDecoder(id: 41)
        var output: [Float] = []
        for packet in packets {
            guard let block = try decoder.decode(packet, wireBytes: 0) else { continue }
            var floats = [Float](repeating: 0, count: block.count)
            block.decode(into: &floats)
            output += floats
        }
        // 解码裁掉了编码器前置延迟，按互相关对齐后计算信噪比。跳过首尾 100 ms。
        let window = 38_400
        var best = (lag: 0, score: -Double.infinity)
        for lag in -1_200...1_200 {
            var score = 0.0
            for i in stride(from: 4_800, to: 4_800 + window, by: 4) where i + lag >= 0 && i + lag < output.count {
                score += Double(signal[i]) * Double(output[i + lag])
            }
            if score > best.score { best = (lag, score) }
        }
        var power = 0.0, error = 0.0
        for i in 4_800..<(4_800 + window) where i + best.lag < output.count {
            power += Double(signal[i] * signal[i])
            let diff = Double(signal[i] - output[i + best.lag])
            error += diff * diff
        }
        let snr = 10 * log10(power / max(error, 1e-12))
        print("SystemSound opus wireBits=\(wire * 8) lag=\(best.lag) snrDB=\(String(format: "%.1f", snr))")
        // 实测 32、64、96 kbps 下波形信噪比均约 12 dB，能量误差小于 1 dB：系统 Opus 编码不逐样点保持波形，
        // 该值不随码率变化，不代表可闻失真。这里只防止错位、丢包或解码成噪声（此时接近 0 dB），听感由人工验收。
        #expect(snr >= 10)
        sound.enable(nil)
        sound.enable(41)
        #expect(sound.codec == "pcm")
    }
}
