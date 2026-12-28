import os
import CoreMedia
import Compression
import CoreVideo
import Foundation

/// v2 固定 5K、SDR、BGRA。序号只在同一显示代次内有效，0 表示没有基准。
enum DesktopTiles {
    static let type: UInt8 = 7
    static let width = 5120, height = 2880, edge = 128
    static let columns = width / edge
    static let count = columns * ((height + edge - 1) / edge)
    static let row = edge * 4
    static let limit = 512 * 1024
    static func lines(_ index: Int) -> Int { min(edge, height - index / columns * edge) }
    static func offset(_ index: Int, stride: Int) -> Int {
        (index / columns * edge) * stride + index % columns * row
    }

    static func makeBuffer() throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &image) == 0,
              let image else { throw LinkError.missingVideo }
        return image
    }

    private static func add(_ value: Int, to data: inout Data) {
        withUnsafeBytes(of: UInt32(value).bigEndian) { data.append(contentsOf: $0) }
    }

    /// 每次只生成一个有界记录。比较对象是上一张完整提交的图像，跳过中间帧也不会丢失局部变化。
    struct Writer {
        let image: DesktopPixels
        let previous: DesktopPixels?
        let id: Int
        let base: Int
        private(set) var index = 0
        private var raw = [UInt8](repeating: 0, count: edge * row)
        private var compressed = [UInt8](repeating: 0, count: edge * row)

        init(_ image: DesktopPixels, id: Int, previous: DesktopPixels? = nil, base: Int = 0) {
            self.image = image
            self.id = id
            self.previous = previous
            self.base = base
        }

        mutating func next() throws -> Data {
            let current = image.buffer
            guard image.size == CGSize(width: width, height: height),
                  CVPixelBufferGetPixelFormatType(current) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(current, .readOnly) == 0 else { throw LinkError.missingVideo }
            defer { CVPixelBufferUnlockBaseAddress(current, .readOnly) }
            if let old = previous?.buffer, CVPixelBufferLockBaseAddress(old, .readOnly) != 0 { throw LinkError.missingVideo }
            defer { if let old = previous?.buffer { CVPixelBufferUnlockBaseAddress(old, .readOnly) } }
            let stride = CVPixelBufferGetBytesPerRow(current)
            let oldStride = previous.map { CVPixelBufferGetBytesPerRow($0.buffer) } ?? 0
            let start = CVPixelBufferGetBaseAddress(current)!
            let old = previous.flatMap { CVPixelBufferGetBaseAddress($0.buffer) }
            var data = Data([type, index == 0 ? 1 : 0])
            add(id, to: &data)
            add(base, to: &data)
            while index < count, data.count + edge * row + 8 <= limit {
                defer { index += 1 }
                let source = start + offset(index, stride: stride)
                let rows = lines(index)
                if let old {
                    let prior = old + offset(index, stride: oldStride)
                    if (0..<rows).allSatisfy({ memcmp(source + $0 * stride, prior + $0 * oldStride, row) == 0 }) { continue }
                }
                let length = rows * row
                raw.withUnsafeMutableBytes { bytes in
                    for y in 0..<rows { memcpy(bytes.baseAddress! + y * row, source + y * stride, row) }
                }
                let size = compression_encode_buffer(&compressed, length - 1, raw, length, nil, COMPRESSION_LZ4)
                add(index, to: &data)
                add(size == 0 ? length : size, to: &data)
                data.append(contentsOf: (size == 0 ? raw : compressed).prefix(size == 0 ? length : size))
            }
            if index == count { data[1] |= 2 }
            return data
        }
    }

    final class Reader {
        private var pending: CVPixelBuffer?
        private var reference: CVPixelBuffer?
        private(set) var last = 0
        private var frame = 0, base = 0, next = 0
        private var raw = [UInt8](repeating: 0, count: edge * row)

        func consume(_ packet: Data) throws -> CVPixelBuffer? {
            try packet.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> CVPixelBuffer? in
                func number(_ at: Int) -> Int { Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
                guard (10...limit).contains(bytes.count), bytes[0] == type, bytes[1] <= 3 else { throw LinkError.malformed }
                let id = number(2), prior = number(6)
                if bytes[1] & 1 != 0 {
                    guard id > last, prior == 0 || (prior == last && reference != nil) else { throw LinkError.malformed }
                    frame = id
                    base = prior
                    next = 0
                    pending = try makeBuffer()
                }
                guard let image = pending, frame == id, base == prior,
                      CVPixelBufferLockBaseAddress(image, []) == 0 else { throw LinkError.malformed }
                defer { CVPixelBufferUnlockBaseAddress(image, []) }
                let stride = CVPixelBufferGetBytesPerRow(image)
                let dest = CVPixelBufferGetBaseAddress(image)!
                if bytes[1] & 1 != 0, base != 0, let reference {
                    guard CVPixelBufferLockBaseAddress(reference, .readOnly) == 0 else { throw LinkError.missingVideo }
                    defer { CVPixelBufferUnlockBaseAddress(reference, .readOnly) }
                    let old = CVPixelBufferGetBaseAddress(reference)!, oldStride = CVPixelBufferGetBytesPerRow(reference)
                    for y in 0..<height { memcpy(dest + y * stride, old + y * oldStride, width * 4) }
                }
                var pos = 10
                while pos < bytes.count {
                    guard bytes.count - pos >= 8 else { throw LinkError.malformed }
                    let index = number(pos), size = number(pos + 4)
                    pos += 8
                    guard index >= next, index < count, base != 0 || index == next,
                          size > 0, size <= bytes.count - pos else { throw LinkError.malformed }
                    let rows = lines(index), length = rows * row
                    let start = (bytes.baseAddress! + pos).assumingMemoryBound(to: UInt8.self)
                    if size == length {
                        raw.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: start, count: length) }
                    } else {
                        guard size < length, compression_decode_buffer(&raw, length, start, size, nil, COMPRESSION_LZ4) == length
                            else { throw LinkError.malformed }
                    }
                    let target = dest + offset(index, stride: stride)
                    raw.withUnsafeBytes { block in
                        for y in 0..<rows { memcpy(target + y * stride, block.baseAddress! + y * row, row) }
                    }
                    next = index + 1
                    pos += size
                }
                guard bytes[1] & 2 != 0 else { return nil }
                guard base != 0 || next == count else { throw LinkError.malformed }
                reference = image
                last = frame
                pending = nil
                return image
            }
        }
    }
}

/// 图块生成与发送串行推进。严格模式保留在途帧和最新采集，静止补帧则在下一次变化时立即让路。
final class TileDelivery: @unchecked Sendable {
    private let queue: DispatchQueue
    private let output: HEVCEncoder.Output
    private let fail: @Sendable () -> Void
    private let strict: Bool
    private var writer: DesktopTiles.Writer?
    private var latest: DesktopPixels?
    private var reference: DesktopPixels?
    private var last = 0, serial = 0
    private var draining = false
    private var inFlight = [Int]()

    init(strict: Bool, output: @escaping HEVCEncoder.Output, fail: @escaping @Sendable () -> Void) {
        self.strict = strict
        self.output = output
        self.fail = fail
        queue = DispatchQueue(label: "Towa.tiles", qos: strict ? .userInitiated : .utility)
    }

    func reset() {
        queue.async { [self] in
            writer = nil
            latest = nil
            reference = nil
            last = 0
            inFlight.removeAll()
        }
    }

    func submit(_ pixels: DesktopPixels) {
        queue.async { [self] in
            latest = pixels
            pump()
        }
    }

    func acknowledge(_ id: Int) {
        queue.async { [self] in
            guard let offset = inFlight.firstIndex(of: id) else { return }
            inFlight.removeFirst(offset + 1)
            pump()
        }
    }

    private func pump() {
        guard !draining else { return }
        if writer == nil, inFlight.count < 2, let pixels = latest {
            latest = nil
            serial += 1
            writer = .init(pixels, id: serial, previous: reference, base: last)
        }
        guard writer != nil else { return }
        do {
            let packet = try writer!.next()
            let ticket = serial
            if strict, writer?.index == DesktopTiles.count { inFlight.append(ticket) }
            draining = true
            output([packet]) { [weak self] in
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    if writer?.id == ticket, writer?.index == DesktopTiles.count {
                        if strict { reference = writer?.image; last = ticket }
                        writer = nil
                    }
                    draining = false
                    pump()
                }
            }
        } catch { writer = nil; fail() }
    }
}

/// 仅在两端都支持且已绑定雷雳接口的 5K 连接使用。每次恢复先发完整画面，后续可以引用上一张。
enum DesktopBands {
    static let type: UInt8 = 8
    static let row = DesktopTiles.width * 4
    static let lines = 12
    static let length = row * lines
    static let count = DesktopTiles.height / lines
    static let header = 6
    /// 局部变化的条带再横向分成 40 个单元，各自选择复用或重发。
    static let cell = 128, cells = DesktopTiles.width / cell
    static let span = cell * 4
    /// 条带描述的最高位表示分单元载荷：位移 x、y 各 2 字节，每单元 2 位的取法，随后是重发单元的像素。
    static let split = 1 << 31
    static let map = 4, head = map + cells / 4

    /// 画面内容相对上一帧的来源位置，单位为像素。
    struct Motion: Equatable {
        var x = 0, y = 0
        static let reach = 1024, spread = 256
    }

    struct Window {
        private var serial = 0
        private var outstanding = [Int]()
        private var latest: CMTime?

        mutating func begin(_ time: CMTime) -> Int? {
            guard outstanding.count < 2 else { latest = time; return nil }
            serial += 1
            outstanding.append(serial)
            return serial
        }
        mutating func acknowledge(_ id: Int) -> CMTime? {
            guard let offset = outstanding.firstIndex(of: id) else { return nil }
            outstanding.removeFirst(offset + 1)
            defer { latest = nil }
            return latest
        }
        mutating func reset() { outstanding.removeAll(); latest = nil }
    }

    // 每次 concurrentPerform 内，输入只读。第 i 个任务只写第 i 个互不重叠的区间。
    private struct Plane: @unchecked Sendable {
        let bytes: UnsafeMutablePointer<UInt8>
        let stride: Int
    }

    private static func plane(_ buffer: CVPixelBuffer) throws -> Plane {
        guard CVPixelBufferGetWidth(buffer) == DesktopTiles.width,
              CVPixelBufferGetHeight(buffer) == DesktopTiles.height,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetBytesPerRow(buffer) >= row,
              let address = CVPixelBufferGetBaseAddress(buffer) else { throw LinkError.missingVideo }
        return Plane(bytes: address.assumingMemoryBound(to: UInt8.self), stride: CVPixelBufferGetBytesPerRow(buffer))
    }

    private final class Band: @unchecked Sendable {
        let data = UnsafeMutablePointer<UInt8>.allocate(capacity: head + length)
        var used = 0
        var cells = false
        var changed = true
        deinit { data.deallocate() }
    }

    // 前一帧只读。完整条带逐字节相等才复用，推断的滚动距离只决定比较位置。
    private static func withReference<T>(_ previous: CVPixelBuffer?, _ body: (Plane?) throws -> T) throws -> T {
        guard let previous else { return try body(nil) }
        guard CVPixelBufferLockBaseAddress(previous, .readOnly) == 0 else { throw LinkError.missingVideo }
        defer { CVPixelBufferUnlockBaseAddress(previous, .readOnly) }
        return try body(plane(previous))
    }

    /// 相邻且取法相同的单元一起复制。`body` 返回 false 时停止。
    private static func runs(_ mode: (Int) -> UInt8, _ body: (_ mode: UInt8, _ first: Int, _ count: Int) -> Bool) -> Bool {
        var first = 0
        while first < cells {
            let current = mode(first)
            var end = first + 1
            while end < cells, mode(end) == current { end += 1 }
            guard body(current, first, end - first) else { return false }
            first = end
        }
        return true
    }

    private static func same(_ a: UnsafeMutablePointer<UInt8>, _ b: UnsafeMutablePointer<UInt8>) -> Bool {
        for y in 0..<lines where memcmp(a + y * row, b + y * row, span) != 0 { return false }
        return true
    }

    /// 从变化的条带中取几处像素，在上一帧附近查找来源。结果只决定比较位置，复用前仍逐字节核对。
    private static func motion(_ src: Plane, _ ref: Plane, _ bands: [Band], last: Motion) -> Motion {
        let changed = bands.indices.filter { bands[$0].changed }
        guard !changed.isEmpty else { return Motion() }
        let probes = 8, found = OSAllocatedUnfairLock(initialState: [Motion]())
        // 两处结果一致即可确定，其余查找随即停止。
        let settled: @Sendable () -> Bool = { found.withLock { all in all.contains { m in all.count { $0 == m } > 1 } } }
        DispatchQueue.concurrentPerform(iterations: probes) { i in
            let y = changed[(2 * i + 1) * changed.count / (2 * probes)] * lines
            let start = src.bytes + y * row, old = ref.bytes + y * row
            // 各处从不同的列开始找变化的单元，避免都落在同一侧。
            // 跳过变化区域边缘的单元，那里往往混有不动的内容。
            let columns = (0..<cells).map { ($0 + i * 5) % cells }.filter { !same(start + $0 * span, old + $0 * span) }
            guard let c = columns.dropFirst().first ?? columns.first,
                  let motion = source(of: (c * cell, y), src, ref, last: last, stop: settled) else { return }
            found.withLock { $0.append(motion) }
        }
        let votes = found.withLock { $0 }
        return votes.max { a, b in votes.count { $0 == a } < votes.count { $0 == b } } ?? Motion()
    }

    private static func source(of place: (x: Int, y: Int), _ src: Plane, _ ref: Plane, last: Motion, stop: () -> Bool) -> Motion? {
        let block = src.bytes + place.y * row + place.x * 4, needle = 64
        func matches(_ m: Motion) -> Bool {
            let x = place.x + m.x, y = place.y + m.y
            guard x >= 0, x + cell <= DesktopTiles.width, y >= 0, y + lines <= DesktopTiles.height else { return false }
            return same(block, ref.bytes + y * row + x * 4)
        }
        if last != Motion(), matches(last) { return last }
        // 纯色处到处都能匹配，只用像素有变化的位置查找。
        guard let at = (0..<lines * (span / needle)).lazy.map({ $0 / (span / needle) * row + $0 % (span / needle) * needle })
            .first(where: { memcmp(block + $0, block + $0 + 4, needle - 4) != 0 }) else { return nil }
        let top = place.y + at / row, left = place.x * 4 + at % row
        func rows(_ limit: Int, _ body: (Int) -> Motion?) -> Motion? {
            for distance in 1...limit {
                if distance % 16 == 0, stop() { return nil }
                for y in [distance, -distance] where top + y >= 0 && top + y < DesktopTiles.height {
                    if let motion = body(y) { return motion }
                }
            }
            return nil
        }
        // 滚动只有纵向位移，先沿列查找。
        if let motion = rows(Motion.reach, { y in
            guard memcmp(block + at, ref.bytes + (top + y) * row + left, needle) == 0, matches(Motion(y: y)) else { return nil }
            return Motion(y: y)
        }) { return motion }
        let from = max(0, left - Motion.spread * 4), to = min(row, left + needle + Motion.spread * 4)
        func across(_ y: Int) -> Motion? {
            let line = ref.bytes + (top + y) * row
            var start = from
            while start + needle <= to, let hit = memmem(line + start, to - start, block + at, needle) {
                let x = UnsafePointer(hit.assumingMemoryBound(to: UInt8.self)) - UnsafePointer(line)
                let motion = Motion(x: (x - left) / 4, y: y)
                if (x - left) % 4 == 0, motion != Motion(), matches(motion) { return motion }
                start = x + 1
            }
            return nil
        }
        return across(0) ?? rows(Motion.spread, across)
    }

    /// 采集队列独占工作区。只在每次压缩完成之后读取各段长度。
    final class Writer {
        private let bands = (0..<count).map { _ in Band() }
        /// 观看端能否重建分单元的条带。
        private let splits: Bool
        private var previous: CVPixelBuffer?
        private var last = Motion()
        /// 最近一次生成的数据量，超出上限时也会更新。
        private(set) var size = 0
        var complete: Bool { previous == nil }

        init(splits: Bool) { self.splits = splits }
        func reset() { previous = nil; last = Motion() }
        /// 只作为下一张的比较对象，不生成数据。
        func remember(_ image: CVPixelBuffer) { previous = image }

        /// 超出 `limit` 时返回 nil，下一张从完整画面开始。
        func encode(_ image: CVPixelBuffer, id: Int, limit: Int = .max) throws -> [Data]? {
            let packets = try withReference(previous) { try encode(image, id: id, limit: limit, previous: $0) }
            if packets == nil { reset() } else { previous = image }
            return packets
        }

        private func encode(_ image: CVPixelBuffer, id: Int, limit: Int, previous: Plane?) throws -> [Data]? {
            guard CVPixelBufferLockBaseAddress(image, .readOnly) == 0 else { throw LinkError.missingVideo }
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let src = try plane(image)
            let reference = src.stride == row && previous?.stride == row ? previous : nil
            if let reference {
                DispatchQueue.concurrentPerform(iterations: count) { [bands] i in
                    bands[i].changed = memcmp(src.bytes + i * length, reference.bytes + i * length, length) != 0
                }
                last = motion(src, reference, bands, last: last)
            }
            let shift = last
            DispatchQueue.concurrentPerform(iterations: count) { [bands, splits] i in
                let b = bands[i], y = i * lines
                let start = src.bytes + y * src.stride
                b.cells = false
                if let reference {
                    if !b.changed { b.used = -1 - y; return }
                    let from = y + shift.y, inside = shift != Motion() && from >= 0 && from + lines <= DesktopTiles.height
                    if inside, shift.x == 0, memcmp(start, reference.bytes + from * row, length) == 0 {
                        b.used = -1 - from
                        return
                    }
                    if splits, Self.pack(b, start, reference, shift, y: y, from: inside ? from : nil) { return }
                }
                let packed = src.stride == row ? nil : UnsafeMutablePointer<UInt8>.allocate(capacity: length)
                defer { packed?.deallocate() }
                if let packed {
                    for y in 0..<lines { memcpy(packed + y * row, start + y * src.stride, row) }
                }
                b.used = Self.compress(packed ?? start, length, into: b.data)
            }
            size = bands.reduce(0) { $0 + 4 + max(0, $1.used) }
            guard size <= limit else { return nil }
            var records = [Data]()
            var record = Data(capacity: min(DesktopTiles.limit, size + header))
            func begin() {
                record.append(type)
                record.append(records.isEmpty ? 1 : 0)
                withUnsafeBytes(of: UInt32(truncatingIfNeeded: id).bigEndian) { record.append(contentsOf: $0) }
            }
            begin()
            for b in bands {
                if record.count + max(0, b.used) + 4 > DesktopTiles.limit {
                    records.append(record)
                    record = Data(capacity: DesktopTiles.limit)
                    begin()
                }
                // 1...length 是载荷长度，length + 1 + y 引用前一帧从第 y 行开始的条带。
                let field = b.used < 0 ? length - b.used : b.cells ? split | b.used : b.used
                withUnsafeBytes(of: UInt32(field).bigEndian) { record.append(contentsOf: $0) }
                if b.used > 0 { record.append(b.data, count: b.used) }
            }
            record[1] |= 2
            records.append(record)
            return records
        }

        private static func compress(_ pixels: UnsafePointer<UInt8>, _ count: Int, into target: UnsafeMutablePointer<UInt8>) -> Int {
            let used = compression_encode_buffer(target, count - 1, pixels, count, nil, COMPRESSION_LZ4_RAW)
            if used == 0 { memcpy(target, pixels, count) }
            return used == 0 ? count : used
        }

        /// 没有任何单元可以复用时返回 false，改按整条发送。
        private static func pack(_ b: Band, _ start: UnsafeMutablePointer<UInt8>, _ reference: Plane, _ shift: Motion, y: Int, from: Int?) -> Bool {
            let old = reference.bytes + y * row
            let modes = (0..<cells).map { c -> UInt8 in
                if same(start + c * span, old + c * span) { return 1 }
                let x = c * cell + shift.x
                guard let from, x >= 0, x + cell <= DesktopTiles.width else { return 0 }
                return same(start + c * span, reference.bytes + from * row + x * 4) ? 2 : 0
            }
            let line = modes.count { $0 == 0 } * span
            guard line < row else { return false }
            for (i, value) in [shift.x, shift.y].enumerated() {
                b.data[i * 2] = UInt8(truncatingIfNeeded: value >> 8)
                b.data[i * 2 + 1] = UInt8(truncatingIfNeeded: value)
            }
            for i in 0..<cells / 4 { b.data[map + i] = (0..<4).reduce(0) { $0 | modes[i * 4 + $1] << ($1 * 2) } }
            b.cells = true
            b.used = head
            guard line > 0 else { return true }
            let gathered = UnsafeMutablePointer<UInt8>.allocate(capacity: line * lines)
            defer { gathered.deallocate() }
            var filled = 0
            _ = runs({ modes[$0] }) { mode, first, count in
                guard mode == 0 else { return true }
                for y in 0..<lines { memcpy(gathered + y * line + filled, start + y * row + first * span, count * span) }
                filled += count * span
                return true
            }
            b.used += compress(gathered, line * lines, into: b.data + head)
            return true
        }
    }

    final class Reader {
        private struct RangeInfo: Sendable {
            let offset: Int
            let length: Int
            var split = false
        }
        private struct Input: @unchecked Sendable {
            let bytes: UnsafePointer<UInt8>
        }
        private var pool: CVPixelBufferPool?
        private var pending: CVPixelBuffer?
        private var previous: CVPixelBuffer?
        private var index = 0
        private var frame = 0
        private(set) var last = 0

        private func buffer() throws -> CVPixelBuffer {
            if pool == nil {
                let attrs: [CFString: Any] = [kCVPixelBufferWidthKey: DesktopTiles.width, kCVPixelBufferHeightKey: DesktopTiles.height,
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferMetalCompatibilityKey: true,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
                guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == 0 else { throw LinkError.missingVideo }
            }
            var next: CVPixelBuffer?
            guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &next) == 0, let next else { throw LinkError.missingVideo }
            return next
        }

        /// 各单元取自上一帧同位置、位移后的位置或随附像素。来源越界或长度不符时拒绝。
        private static func unpack(_ bytes: UnsafePointer<UInt8>, _ size: Int, to start: UnsafeMutablePointer<UInt8>, stride: Int, _ ref: Plane, y: Int) -> Bool {
            func shift(_ at: Int) -> Int { Int(Int16(bitPattern: UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1]))) }
            let dx = shift(0), from = y + shift(2)
            func mode(_ c: Int) -> UInt8 { bytes[map + c / 4] >> (c % 4 * 2) & 3 }
            let line = (0..<cells).count { mode($0) == 0 } * span, literal = line * lines
            var pixels: UnsafeMutablePointer<UInt8>?
            defer { pixels?.deallocate() }
            if literal > 0 {
                let target = UnsafeMutablePointer<UInt8>.allocate(capacity: literal)
                pixels = target
                if size - head == literal { memcpy(target, bytes + head, literal) }
                else if compression_decode_buffer(target, literal, bytes + head, size - head, nil, COMPRESSION_LZ4_RAW) != literal { return false }
            } else if size != head { return false }
            var filled = 0
            return runs(mode) { mode, first, count in
                let source: UnsafeMutablePointer<UInt8>, step: Int, width = count * span
                switch mode {
                case 0:
                    guard let pixels else { return false }
                    (source, step) = (pixels + filled, line)
                    filled += width
                case 1: (source, step) = (ref.bytes + y * ref.stride + first * span, ref.stride)
                case 2:
                    let x = first * cell + dx
                    guard x >= 0, x + count * cell <= DesktopTiles.width, from >= 0, from + lines <= DesktopTiles.height else { return false }
                    (source, step) = (ref.bytes + from * ref.stride + x * 4, ref.stride)
                default: return false
                }
                for y in 0..<lines { memcpy(start + y * stride + first * span, source + y * step, width) }
                return true
            }
        }

        func consume(_ packet: Data) throws -> CVPixelBuffer? {
            try packet.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                func number(_ at: Int) -> Int { Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
                guard bytes.count > header, bytes.count <= DesktopTiles.limit, bytes[0] == type, bytes[1] <= 3 else { throw LinkError.malformed }
                let id = number(2)
                if bytes[1] & 1 != 0 {
                    guard id > last else { throw LinkError.malformed }
                    index = 0
                    frame = id
                    pending = try buffer()
                }
                guard let dest = pending, id == frame else { throw LinkError.malformed }
                var offset = header
                var ranges = [RangeInfo]()
                while offset < bytes.count {
                    guard index + ranges.count < count, bytes.count - offset >= 4 else { throw LinkError.malformed }
                    let size = number(offset)
                    offset += 4
                    if size & split != 0 {
                        let size = size & ~split
                        guard previous != nil, id == last + 1, size >= head, size <= min(head + length, bytes.count - offset)
                            else { throw LinkError.malformed }
                        ranges.append(RangeInfo(offset: offset, length: size, split: true))
                        offset += size
                        continue
                    }
                    if size > length {
                        let y = size - length - 1
                        guard previous != nil, id == last + 1, y + lines <= DesktopTiles.height else { throw LinkError.malformed }
                        ranges.append(RangeInfo(offset: y, length: 0))
                        continue
                    }
                    guard size > 0, size <= bytes.count - offset else { throw LinkError.malformed }
                    ranges.append(RangeInfo(offset: offset, length: size))
                    offset += size
                }
                let final = bytes[1] & 2 != 0
                guard final == (index + ranges.count == count) else { throw LinkError.malformed }
                guard CVPixelBufferLockBaseAddress(dest, []) == 0 else { throw LinkError.missingVideo }
                defer { CVPixelBufferUnlockBaseAddress(dest, []) }
                let target = try plane(dest)
                let source = Input(bytes: bytes.baseAddress!.assumingMemoryBound(to: UInt8.self))
                let failed = OSAllocatedUnfairLock(initialState: false)
                try withReference(previous) { ref in
                    DispatchQueue.concurrentPerform(iterations: ranges.count) { [ranges, index] j in
                        let r = ranges[j]
                        let start = target.bytes + (j + index) * lines * target.stride
                        if r.split {
                            if let ref, Self.unpack(source.bytes + r.offset, r.length, to: start, stride: target.stride, ref, y: (j + index) * lines) { return }
                            failed.withLock { $0 = true }
                            return
                        }
                        if r.length == 0, let ref {
                            let from = ref.bytes + r.offset * ref.stride
                            if ref.stride == row && target.stride == row { memcpy(start, from, length) }
                            else {
                                for y in 0..<lines { memcpy(start + y * target.stride, from + y * ref.stride, row) }
                            }
                            return
                        }
                        let packed = target.stride == row ? nil : UnsafeMutablePointer<UInt8>.allocate(capacity: length)
                        defer { packed?.deallocate() }
                        let pixels = packed ?? start
                        if r.length == length { memcpy(pixels, source.bytes + r.offset, length) }
                        else if compression_decode_buffer(pixels, length, source.bytes + r.offset, r.length, nil, COMPRESSION_LZ4_RAW) != length {
                            failed.withLock { $0 = true }
                            return
                        }
                        if let packed {
                            for y in 0..<lines { memcpy(start + y * target.stride, packed + y * row, row) }
                        }
                    }
                }
                guard !failed.withLock({ $0 }) else { throw LinkError.malformed }
                index += ranges.count
                guard final else { return nil }
                previous = dest
                last = frame
                pending = nil
                return dest
            }
        }
    }
}

/// 无损条带与视频编码之间的取舍。只有持续的大面积变化才改用视频，变化变小或停下后回到无损。
struct BandPolicy {
    enum Phase { case lossless, video, settling }
    enum Check { case skip, remember, measure }
    /// 雷雳连接上每张画面的数据量上限。各环节在一次 60 Hz 刷新内完成，高于它时视频更流畅。
    static let budget = 16 * 1024 * 1024
    static let still = 0.15
    private(set) var phase = Phase.lossless
    private var heavy = 0, frames = 0

    /// 完整画面和偶发的大变化不受限制，连续两张超出预算后才限制第三张。
    var limit: Int { heavy < 2 ? .max : Self.budget }

    mutating func sent(bytes: Int, complete: Bool) {
        if !complete { heavy = bytes > Self.budget ? heavy + 1 : 0 }
    }

    mutating func exceeded() { phase = .video; frames = 0 }

    /// 视频期间每八张抽查一次相邻两张的变化量。
    mutating func check() -> Check {
        frames += 1
        return frames % 8 == 7 ? .remember : frames % 8 == 0 ? .measure : .skip
    }

    /// 变化量降到预算的一半，或画面停下。停止送入视频，等编码器排空。
    mutating func settle() { if phase == .video { phase = .settling } }
    mutating func reset() { self = Self() }
}

/// 雷雳 5K 会话的画面发送。全部状态仅由传入的队列访问。满载只保留最新画面，不重放旧的输入回显。
final class BandDelivery: @unchecked Sendable {
    struct Actions {
        let publish: ([Data]) -> Void
        let video: (CVPixelBuffer, CMTime) -> Void
        /// 视频编码器没有在途或等待的画面。
        let drained: () -> Bool
        let encoded: (_ bytes: Int, _ duration: Duration) -> Void
        let fail: () -> Void
    }
    private let queue: DispatchQueue
    private let strict: Bool
    private let writer: DesktopBands.Writer
    private let actions: Actions
    private var window = DesktopBands.Window()
    private var policy = BandPolicy()
    private var latest: (image: CVPixelBuffer, time: CMTime)?
    private var revision = 0

    init(queue: DispatchQueue, strict: Bool, splits: Bool, actions: Actions) {
        self.queue = queue
        self.strict = strict
        self.actions = actions
        writer = DesktopBands.Writer(splits: splits)
    }

    func reset() {
        revision += 1
        latest = nil
        window.reset()
        writer.reset()
        policy.reset()
    }

    func submit(_ image: CVPixelBuffer, time: CMTime) {
        latest = (image, time)
        do {
            switch policy.phase {
            case .lossless: try send(image, time: time)
            case .video:
                if try calmed(image) { finishVideo() } else { sendVideo(image, time: time) }
            case .settling: break
            }
        } catch { actions.fail() }
    }

    func acknowledge(_ id: Int) {
        guard let time = window.acknowledge(id), policy.phase == .lossless, let latest else { return }
        submit(latest.image, time: time)
    }

    private func send(_ image: CVPixelBuffer, time: CMTime) throws {
        guard let id = window.begin(time) else { return }
        let start = ContinuousClock.now, complete = writer.complete
        guard let records = try writer.encode(image, id: id, limit: strict ? .max : policy.limit) else {
            window.reset()
            policy.exceeded()
            sendVideo(image, time: time)
            return
        }
        policy.sent(bytes: writer.size, complete: complete)
        actions.encoded(writer.size, .now - start)
        actions.publish(records)
    }

    private func sendVideo(_ image: CVPixelBuffer, time: CMTime) {
        revision += 1
        actions.video(image, time)
        queue.asyncAfter(deadline: .now() + BandPolicy.still) { [weak self, revision] in
            guard let self, revision == self.revision else { return }
            finishVideo()
        }
    }

    private func calmed(_ image: CVPixelBuffer) throws -> Bool {
        switch policy.check() {
        case .skip: return false
        case .remember: writer.remember(image); return false
        case .measure:
            defer { writer.reset() }
            return try writer.encode(image, id: 0, limit: BandPolicy.budget / 2) != nil
        }
    }

    /// 视频排空后补一张完整的无损画面。先于排空发送会让旧的视频画面盖住新画面。
    private func finishVideo() {
        policy.settle()
        revision += 1
        poll(revision)
    }

    private func poll(_ ticket: Int) {
        guard ticket == revision, policy.phase == .settling, let latest else { return }
        guard actions.drained() else {
            queue.asyncAfter(deadline: .now() + .milliseconds(4)) { [weak self] in self?.poll(ticket) }
            return
        }
        policy.reset()
        writer.reset()
        submit(latest.image, time: latest.time)
    }
}
