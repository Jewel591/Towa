import Foundation
import VideoToolbox

// Immutable after construction. Only the display renderer receives the sample.
nonisolated struct VideoFrame: @unchecked Sendable {
    let sample: CMSampleBuffer
    let size: CGSize
    /// 主机单调时钟上源帧交给编码队列的微秒数，只用于诊断和对照。
    var queued = 0
}

nonisolated struct DesktopVideo {
    private var parameters: [Data] = []
    private var format: CMVideoFormatDescription?

    mutating func requireKeyframe() { format = nil }

    static func unpack(_ data: Data) throws -> [Data] {
        var bytes = data.dropFirst()
        guard let count = bytes.popFirst(), count == 3 else { throw LinkError.malformed }
        var sets = [Data]()
        for _ in 0..<count {
            guard let hi = bytes.popFirst(), let lo = bytes.popFirst() else { throw LinkError.malformed }
            let length = Int(hi) * 256 + Int(lo)
            guard length > 0, length <= bytes.count else { throw LinkError.malformed }
            sets.append(Data(bytes.prefix(length)))
            bytes = bytes.dropFirst(length)
        }
        return sets
    }

    mutating func consume(_ data: Data) throws -> VideoFrame? {
        if data.first == 2 {
            let sets = try Self.unpack(data)
            if sets != parameters {
                parameters = sets
                format = nil
            }
            return nil
        }
        guard data.first == 1, data.count > 18 else { return nil }
        if format == nil, data[1] & 1 == 1, !parameters.isEmpty {
            format = try CMVideoFormatDescription(hevcParameterSets: parameters, nalUnitHeaderLength: 4)
        }
        guard let format else { return nil }
        let payload = data.dropFirst(18)
        var block: CMBlockBuffer?
        let size = payload.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &block) == 0, let block else { throw LinkError.malformed }
        let status = payload.withUnsafeBytes { ptr in
            CMBlockBufferReplaceDataBytes(with: ptr.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size)
        }
        guard status == 0 else { throw LinkError.malformed }
        var sample: CMSampleBuffer?
        var length = size
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &length, sampleBufferOut: &sample) == 0, let sample else { throw LinkError.malformed }
        sample.sampleAttachments[0][.displayImmediately] = true as CFBoolean
        let dimensions = format.dimensions
        let queued = data.withUnsafeBytes { Int(UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt64.self))) }
        return VideoFrame(sample: sample, size: CGSize(width: Int(dimensions.width), height: Int(dimensions.height)), queued: queued)
    }
}
