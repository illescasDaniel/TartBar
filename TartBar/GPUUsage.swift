import Foundation
import IOKit

/// One GPU client process in the IORegistry.
struct GPUClient: Equatable, Sendable { var pid: pid_t; var name: String; var gpuNanoseconds: UInt64 }

/// Per-process GPU time from the IORegistry. Every process using the GPU owns an `AGXDeviceUserClient`
/// (child of an `IOAccelerator` service) with `IOUserClientCreator = "pid N, name"` and an `AppUsage`
/// array whose entries carry `accumulatedGPUTime` in nanoseconds — the same source macmon/asitop use.
///
/// Finding (macOS 27, Tart 2.43): guest GPU work is *not* billed to the VM's own helper. Each guest process
/// that uses Metal gets a `com.apple.gpusw.ParavirtualizedGraphicsGPUTask` XPC service on the host, and that
/// service owns the GPU client. Those services are children of launchd and not attributable to a particular
/// VM, so see `GPUAccumulator` for how they are attributed.
enum GPUUsage {
    static let sharedPrefix = "com.apple.gpusw."

    static func readClients() -> [GPUClient]? {
        var accels: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &accels) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(accels) }
        var byPID: [pid_t: GPUClient] = [:]
        while case let accel = IOIteratorNext(accels), accel != 0 {
            defer { IOObjectRelease(accel) }
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accel, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            while case let client = IOIteratorNext(children), client != 0 {
                defer { IOObjectRelease(client) }
                guard let creator = property(client, "IOUserClientCreator") as? String, let pid = parsePID(creator),
                      let usage = property(client, "AppUsage") as? [[String: Any]] else { continue }
                var ns: UInt64 = 0
                for u in usage { ns += (u["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0 }
                var c = byPID[pid] ?? GPUClient(pid: pid, name: parseName(creator), gpuNanoseconds: 0)
                c.gpuNanoseconds += ns
                byPID[pid] = c
            }
        }
        return Array(byPID.values)
    }

    /// "pid 8761, com.apple.Virtua" -> 8761
    static func parsePID(_ creator: String) -> pid_t? {
        guard creator.hasPrefix("pid ") else { return nil }
        return pid_t(creator.dropFirst(4).prefix { $0.isNumber })
    }

    /// "pid 8761, com.apple.Virtua" -> "com.apple.Virtua"
    static func parseName(_ creator: String) -> String {
        creator.split(separator: ",", maxSplits: 1).dropFirst().first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

/// Turns per-process GPU counters into one monotonic "GPU seconds" counter for a VM.
///
/// Processes come and go (every guest Metal process spawns a host `gpusw` service that exits with it), so
/// per-pid deltas are accumulated instead of summing raw values, which would drop when a process exits.
/// `gpusw` services cannot be linked to one VM, so they are attributed only when exactly one VM runs;
/// with several VMs the result is nil (shown as "–") rather than a wrong number.
struct GPUAccumulator {
    private var last: [pid_t: UInt64] = [:]
    private var total: UInt64 = 0
    private var primed = false

    /// - Parameters:
    ///   - ownPIDs: the VM's own processes (`tart`, XPC helper).
    ///   - runningVMCount: how many Tart VMs are running right now.
    mutating func update(clients: [GPUClient], ownPIDs: [pid_t], runningVMCount: Int) -> Double? {
        guard runningVMCount == 1 else { primed = false; last = [:]; return nil }
        let mine = clients.filter { ownPIDs.contains($0.pid) || $0.name.hasPrefix(GPUUsage.sharedPrefix) }
        for c in mine {
            if let prev = last[c.pid] { total += c.gpuNanoseconds >= prev ? c.gpuNanoseconds - prev : 0 }
            else if primed { total += c.gpuNanoseconds }       // process appeared after the baseline: it started at 0
            last[c.pid] = c.gpuNanoseconds
        }
        let alive = Set(mine.map(\.pid))
        last = last.filter { alive.contains($0.key) }
        primed = true
        return Double(total) / 1e9
    }
}
