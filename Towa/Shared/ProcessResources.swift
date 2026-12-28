import Foundation

/// 仅在采样或导出时读取当前进程，不遍历其他进程。读取失败与零内存分开记录。
nonisolated struct ProcessResources: Sendable {
    let resident: UInt64?
    let footprint: UInt64?
    let thermal: ProcessInfo.ThermalState

    var cpuMicros: Int64?

    static func current() -> Self {
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) { words in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), words, &count)
            }
        }
        var usage = rusage()
        let readCPU = getrusage(RUSAGE_SELF, &usage) == 0
        func micros(_ t: timeval) -> Int64 { Int64(t.tv_sec) * 1_000_000 + Int64(t.tv_usec) }
        return Self(resident: status == KERN_SUCCESS ? info.resident_size : nil,
                    footprint: status == KERN_SUCCESS ? info.phys_footprint : nil,
                    thermal: ProcessInfo.processInfo.thermalState,
                    cpuMicros: readCPU ? micros(usage.ru_utime) + micros(usage.ru_stime) : nil)
    }

    var summary: String {
        let level: String
        switch thermal {
        case .nominal: level = "nominal"
        case .fair: level = "fair"
        case .serious: level = "serious"
        case .critical: level = "critical"
        @unknown default: level = "unknown"
        }
        return "residentBytes=\(resident.map(String.init) ?? "-") footprintBytes=\(footprint.map(String.init) ?? "-") thermal=\(level)"
    }
}

/// 使用认证后的时间基准，避免把输入配对码的等待算作丢样。迟到时只记一次真实采样。
nonisolated struct StreamSampling {
    private let origin: ContinuousClock.Instant
    private var baseline: (time: ContinuousClock.Instant, cpu: Int64?)
    private(set) var samples = 0
    private(set) var missed = 0
    var lastFrame: ContinuousClock.Instant?

    init(start: ContinuousClock.Instant, initial: ProcessResources? = nil) {
        origin = start
        baseline = (start, initial?.cpuMicros)
    }

    // 区间 CPU 按单个逻辑核心为 100% 计算。导出和切换画面不截断周期。
    func resources(_ value: ProcessResources, at now: ContinuousClock.Instant) -> String {
        let elapsed = (now - baseline.time) / .microseconds(1)
        var cpu = "-"
        if let previous = baseline.cpu, let current = value.cpuMicros, current >= previous, elapsed > 0 {
            cpu = String(Int((Double(current - previous) * 1000 / elapsed).rounded()))
        }
        return value.summary + " cpuPermille=\(cpu) intervalMs=\(Int(elapsed / 1000))"
    }

    mutating func advance(_ value: ProcessResources, at now: ContinuousClock.Instant) {
        baseline = (now, value.cpuMicros)
    }

    mutating func due(at now: ContinuousClock.Instant) -> Bool {
        let elapsed = Int((now - origin) / .seconds(30))
        let pending = elapsed - samples - missed
        guard pending > 0 else { return false }
        samples += 1
        missed += pending - 1
        return true
    }

    func summary(at now: ContinuousClock.Instant, viewer: Bool = false) -> String {
        let age = lastFrame.map { String(Int((now - $0) / .milliseconds(1))) } ?? "-"
        let field = viewer ? "lastEnqueuedAgeMs" : "lastEncodedAgeMs"
        return "samples=\(samples) missed=\(missed) \(field)=\(age)"
    }
}
