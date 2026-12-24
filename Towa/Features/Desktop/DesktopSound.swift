import AVFoundation

/// One block of signed 16-bit little-endian mono PCM at 48 kHz.
/// The request ID separates consecutive runs on the same encrypted link.
nonisolated struct DesktopSound: Sendable {
    static let type: UInt8 = 5
    static let rate = 48_000
    static let maxFrames = 4_800
    let id: Int
    let samples: Data
    /// Opus 记录携带的主机采集时刻（微秒，主机单调时钟）。PCM 记录没有。
    var hostMicros: Int?
    /// 加密前的记录字节数，用于统计实际音频吞吐。
    var wireBytes: Int
    var count: Int { samples.count / 2 }

    init?(packet: Data) {
        guard packet.first == Self.type, packet.count > 9, packet.count <= 9 + Self.maxFrames * 2,
              (packet.count - 9).isMultiple(of: 2) else { return nil }
        let value = packet.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: Int64.self) }
        id = Int(Int64(bigEndian: value))
        samples = Data(packet.dropFirst(9))
        wireBytes = packet.count
    }

    init(id: Int, samples: Data, hostMicros: Int?, wireBytes: Int) {
        self.id = id
        self.samples = samples
        self.hostMicros = hostMicros
        self.wireBytes = wireBytes
    }

    static func pack(id: Int, floats: UnsafeBufferPointer<Float>) -> Data? {
        guard !floats.isEmpty, floats.count <= maxFrames else { return nil }
        var data = Data(count: 9 + floats.count * 2)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            bytes[0] = type
            bytes.storeBytes(of: Int64(id).bigEndian, toByteOffset: 1, as: Int64.self)
            for (index, value) in floats.enumerated() {
                let clipped = value.isFinite ? min(1, max(-1, value)) : 0
                let sample = Int16((clipped * 32767).rounded())
                bytes.storeBytes(of: sample.littleEndian, toByteOffset: 9 + index * 2, as: Int16.self)
            }
        }
        return data
    }

    func decode(into destination: UnsafeMutablePointer<Float>) {
        samples.withUnsafeBytes { bytes in
            for index in 0..<count {
                let value = bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                destination[index] = Float(Int16(littleEndian: value)) / 32768
            }
        }
    }
}

/// 系统声音的 Opus 记录：类型、请求编号、主机采集时刻和一个 20 ms 单声道 Opus 包。
/// 手机在 sound 请求中以 kind "opus" 声明支持。旧主机忽略该字段并继续发送 PCM，新手机两种记录都能播放。
nonisolated struct SoundOpusPacket: Sendable, Equatable {
    static let type: UInt8 = 6
    static let request = "opus"
    static let frames = 960
    static let bitRate = 64_000
    let id: Int
    let micros: Int
    let opus: Data

    init(id: Int, micros: Int, opus: Data) {
        self.id = id
        self.micros = micros
        self.opus = opus
    }

    init?(packet: Data) {
        guard packet.first == Self.type, (18...17 + 1275).contains(packet.count) else { return nil }
        let (id, micros) = packet.withUnsafeBytes {
            (Int64(bigEndian: $0.loadUnaligned(fromByteOffset: 1, as: Int64.self)),
             Int64(bigEndian: $0.loadUnaligned(fromByteOffset: 9, as: Int64.self)))
        }
        self.id = Int(id)
        self.micros = Int(micros)
        opus = Data(packet.dropFirst(17))
    }

    var bytes: Data {
        var result = Data([Self.type])
        withUnsafeBytes(of: Int64(id).bigEndian) { result.append(contentsOf: $0) }
        withUnsafeBytes(of: Int64(micros).bigEndian) { result.append(contentsOf: $0) }
        result.append(opus)
        return result
    }
}

nonisolated struct SoundQueue {
    let id: Int
    private(set) var frames = 0

    mutating func enqueue(_ sound: DesktopSound) -> Bool {
        guard sound.id == id, frames + sound.count <= DesktopSound.maxFrames else { return false }
        frames += sound.count
        return true
    }

    mutating func played(_ count: Int, id: Int) {
        if self.id == id { frames = max(0, frames - count) }
    }
}
