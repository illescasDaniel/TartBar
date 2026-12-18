import Foundation

/// A Tart VM as reported by `tart list`.
struct VM: Identifiable, Hashable, Sendable, Codable {
    var name: String
    var isRunning: Bool
    var state: String
    var sizeGB: Int
    var source: String
    var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name = "Name", running = "Running", state = "State", size = "Size", source = "Source"
    }

    init(name: String, isRunning: Bool, state: String, sizeGB: Int, source: String) {
        self.name = name; self.isRunning = isRunning; self.state = state
        self.sizeGB = sizeGB; self.source = source
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        isRunning = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? (isRunning ? "running" : "stopped")
        sizeGB = try c.decodeIfPresent(Int.self, forKey: .size) ?? 0
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "local"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name); try c.encode(isRunning, forKey: .running)
        try c.encode(state, forKey: .state); try c.encode(sizeGB, forKey: .size)
        try c.encode(source, forKey: .source)
    }
}

/// Static configuration of a VM from `tart get`.
struct VMConfig: Hashable, Sendable {
    var cpuCount: Int
    var memoryMB: Int
    var macAddress: String?
    var display: String?
}

/// Cumulative counters for one VM at one instant. Rates come from two of these.
struct RawSample: Equatable, Sendable {
    var timestamp: TimeInterval          // monotonic seconds
    var cpuSeconds: Double               // user+system CPU time of the VM host processes
    var memoryBytes: UInt64              // physical footprint of the VM host processes
    var diskReadBytes: UInt64
    var diskWrittenBytes: UInt64
    var netRxBytes: UInt64?              // guest receive (nil when no interface found)
    var netTxBytes: UInt64?
    var gpuSeconds: Double? = nil        // accumulated GPU busy time (nil when unavailable)
}

/// Derived, display-ready numbers.
struct VMMetrics: Equatable, Sendable {
    var cpuPercent: Double               // 0...100 of the VM's vCPUs
    var memoryBytes: UInt64
    var diskReadPerSec: Double
    var diskWritePerSec: Double
    var netRxPerSec: Double?
    var netTxPerSec: Double?
    var gpuPercent: Double? = nil        // 0...100, share of wall time the GPU worked for the VM
}

enum MetricsCalculator {
    /// Turns two cumulative samples into rates. Returns nil when the interval is unusable
    /// (non-positive) — counters that went backwards (process restarted) clamp to 0.
    static func metrics(previous: RawSample, current: RawSample, cpuCount: Int) -> VMMetrics? {
        let dt = current.timestamp - previous.timestamp
        guard dt > 0 else { return nil }
        func rate(_ new: UInt64, _ old: UInt64) -> Double { new >= old ? Double(new - old) / dt : 0 }
        let cpu = max(0, current.cpuSeconds - previous.cpuSeconds) / dt * 100 / Double(max(cpuCount, 1))
        var rx: Double?, tx: Double?
        if let n = current.netRxBytes, let o = previous.netRxBytes { rx = rate(n, o) }
        if let n = current.netTxBytes, let o = previous.netTxBytes { tx = rate(n, o) }
        var gpu: Double?
        if let n = current.gpuSeconds, let o = previous.gpuSeconds { gpu = min(max(0, n - o) / dt * 100, 100) }
        return VMMetrics(
            cpuPercent: min(cpu, 100),
            memoryBytes: current.memoryBytes,
            diskReadPerSec: rate(current.diskReadBytes, previous.diskReadBytes),
            diskWritePerSec: rate(current.diskWrittenBytes, previous.diskWrittenBytes),
            netRxPerSec: rx, netTxPerSec: tx, gpuPercent: gpu)
    }
}

/// Fixed-size history for sparklines.
struct History: Equatable, Sendable {
    private(set) var values: [Double] = []
    let capacity: Int
    init(capacity: Int = 60) { self.capacity = capacity }
    mutating func append(_ v: Double) {
        values.append(v)
        if values.count > capacity { values.removeFirst(values.count - capacity) }
    }
}

enum Format {
    static func bytes(_ b: Double) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .binary
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: Int64(b))
    }
    static func rate(_ b: Double?) -> String {
        guard let b else { return "–" }
        return bytes(b) + "/s"
    }
}
