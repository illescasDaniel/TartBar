import Darwin
import Foundation

/// Reads cumulative counters for a running VM. Implementations must be cheap (called every ~1 s).
protocol MetricsSampler: Sendable {
    /// Returns nil when the VM's host process can't be found (not running / just exited).
    func sample(vmName: String, macAddress: String?, runningVMCount: Int) async -> RawSample?
}

// MARK: - Pure parsing helpers (unit-tested)

enum NetworkParsing {
    /// "1e:9a:5:bc:7d:11" -> "1e:9a:05:bc:7d:11"
    static func normalizeMAC(_ mac: String) -> String {
        mac.lowercased().split(separator: ":").map { $0.count == 1 ? "0\($0)" : String($0) }.joined(separator: ":")
    }

    /// Finds which bridge member (e.g. `vmenet0`) learned `mac`, from `ifconfig -v` output
    /// ("Address cache:" lines look like `1e:9a:5:bc:7d:11 Vlan1 vmenet0 1151 flags=0<>`).
    static func memberInterface(forMAC mac: String, ifconfigOutput: String) -> String? {
        let wanted = normalizeMAC(mac)
        for line in ifconfigOutput.split(separator: "\n") {
            let f = line.split(whereSeparator: \.isWhitespace)
            guard f.count >= 3, f[0].filter({ $0 == ":" }).count == 5, normalizeMAC(String(f[0])) == wanted,
                  f[2].hasPrefix("vmenet") else { continue }
            return String(f[2])
        }
        return nil
    }

    /// Extracts the VM name from the argv of a `tart run …` process.
    static func vmName(fromTartArguments args: [String]) -> String? {
        guard let i = args.firstIndex(of: "run") else { return nil }
        var skipNext = false
        // Options of `tart run` that take a value.
        let valued: Set<String> = ["--dir", "--net-bridged", "--serial-path", "--disk", "--rosetta", "--root-disk-opts", "--vnc-experimental-port", "--audio"]
        for a in args[(i + 1)...] {
            if skipNext { skipNext = false; continue }
            if a.hasPrefix("--") { skipNext = valued.contains(a) && !a.contains("="); continue }
            return a
        }
        return nil
    }
}


// MARK: - Pairing `tart run` with its Virtualization XPC helper (unit-tested)

struct TartProcess: Equatable, Sendable { var pid: pid_t; var vmName: String; var start: Double }
struct HelperProcess: Equatable, Sendable { var pid: pid_t; var start: Double; var responsiblePID: pid_t }

/// Guest CPU time, memory, disk I/O and GPU time are accounted to the
/// `com.apple.Virtualization.VirtualMachine` XPC helper, not to `tart`. Its parent is launchd, and its
/// *responsible* pid is `tart` only when tart was started by something that is itself the responsible
/// process (e.g. launchd job); from a shell it is the shell's app. So we match in three steps.
enum ProcessPairing {
    static let startTolerance: Double = 10

    /// - Returns: tart pid → helper pid.
    static func pair(tarts: [TartProcess], helpers: [HelperProcess], tolerance: Double = startTolerance) -> [pid_t: pid_t] {
        var result: [pid_t: pid_t] = [:]
        var freeHelpers = helpers
        var freeTarts = tarts

        // 1. Responsible-pid match (exact).
        for t in tarts {
            if let h = freeHelpers.first(where: { $0.responsiblePID == t.pid }) {
                result[t.pid] = h.pid
                freeHelpers.removeAll { $0.pid == h.pid }
                freeTarts.removeAll { $0.pid == t.pid }
            }
        }
        // 2. Closest start time, within tolerance (tart spawns its helper within a second or so).
        var candidates: [(t: TartProcess, h: HelperProcess, d: Double)] = []
        for t in freeTarts { for h in freeHelpers { candidates.append((t, h, abs(h.start - t.start))) } }
        for c in candidates.sorted(by: { $0.d < $1.d }) where c.d <= tolerance {
            guard result[c.t.pid] == nil, !result.values.contains(c.h.pid) else { continue }
            result[c.t.pid] = c.h.pid
        }
        // 3. Exactly one tart and one helper left: they belong together.
        let restT = tarts.filter { result[$0.pid] == nil }
        let restH = helpers.filter { !result.values.contains($0.pid) }
        if restT.count == 1, restH.count == 1 { result[restT[0].pid] = restH[0].pid }
        return result
    }
}

// MARK: - System implementation (libproc + routing-socket interface counters)

actor SystemMetricsSampler: MetricsSampler {
    private let runner: CommandRunner
    private var gpuAccumulators: [String: GPUAccumulator] = [:]
    private var pairs: [String: (tart: pid_t, helper: pid_t)] = [:]
    private var netInterface: [String: (name: String, resolvedAt: Date)] = [:]
    private let timebase: (numer: UInt64, denom: UInt64)

    init(runner: CommandRunner = ProcessCommandRunner()) {
        self.runner = runner
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        timebase = (UInt64(tb.numer), UInt64(tb.denom))
    }

    func sample(vmName: String, macAddress: String?, runningVMCount: Int) async -> RawSample? {
        guard let (tartPID, helperPID) = findProcesses(for: vmName),
              let tart = rusage(tartPID), let helper = rusage(helperPID) else { return nil }
        let cpuTicks = tart.ri_user_time + tart.ri_system_time + helper.ri_user_time + helper.ri_system_time

        var rx: UInt64?, tx: UInt64?
        if let mac = macAddress, let iface = await resolveInterface(vmName: vmName, mac: mac),
           let c = Self.interfaceCounters()[iface] {
            // vmenet's "input" is what the guest sent; its "output" is what the guest received.
            rx = c.out; tx = c.in
        }
        func seconds(_ t: UInt64) -> Double { Double(t) * Double(timebase.numer) / Double(timebase.denom) / 1e9 }
        var acc = gpuAccumulators[vmName] ?? GPUAccumulator()
        let gpuSeconds = GPUUsage.readClients().flatMap { acc.update(clients: $0, ownPIDs: [helperPID, tartPID], runningVMCount: runningVMCount) }
        gpuAccumulators[vmName] = acc
        return RawSample(
            timestamp: ProcessInfo.processInfo.systemUptime, cpuSeconds: seconds(cpuTicks),
            memoryBytes: helper.ri_phys_footprint,   // guest RAM lives in the helper
            diskReadBytes: tart.ri_diskio_bytesread + helper.ri_diskio_bytesread,
            diskWrittenBytes: tart.ri_diskio_byteswritten + helper.ri_diskio_byteswritten,
            netRxBytes: rx, netTxBytes: tx, gpuSeconds: gpuSeconds)
    }

    // MARK: processes

    private static func allPIDs() -> [pid_t] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 32)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return Array(pids.prefix(Int(max(got, 0))))
    }

    private static func name(of pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buf, UInt32(buf.count))
        return Self.string(buf)
    }

    private static func string(_ b: [CChar]) -> String {
        String(decoding: b.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static let helperPathSuffix = "com.apple.Virtualization.VirtualMachine"

    private static func isHelper(_ pid: pid_t) -> Bool {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return false }
        return string(buf).hasSuffix(helperPathSuffix)
    }

    private static func startTime(of pid: pid_t) -> Double? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
    }

    private func findProcesses(for vm: String) -> (tart: pid_t, helper: pid_t)? {
        if let c = pairs[vm], Self.name(of: c.tart) == "tart", Self.isHelper(c.helper) { return c }
        pairs[vm] = nil
        typealias Responsible = @convention(c) (pid_t) -> pid_t
        let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") // RTLD_DEFAULT
        let responsible = sym.map { unsafeBitCast($0, to: Responsible.self) }

        var tarts: [TartProcess] = [], helpers: [HelperProcess] = []
        for pid in Self.allPIDs() {
            let n = Self.name(of: pid)
            if n == "tart" {
                if let args = Self.arguments(of: pid), let name = NetworkParsing.vmName(fromTartArguments: args),
                   let st = Self.startTime(of: pid) { tarts.append(TartProcess(pid: pid, vmName: name, start: st)) }
            } else if n.hasPrefix("com.apple.Virtua"), Self.isHelper(pid), let st = Self.startTime(of: pid) {
                helpers.append(HelperProcess(pid: pid, start: st, responsiblePID: responsible?(pid) ?? 0))
            }
        }
        let paired = ProcessPairing.pair(tarts: tarts, helpers: helpers)
        for t in tarts { if let h = paired[t.pid] { pairs[t.vmName] = (t.pid, h) } }
        return pairs[vm]
    }

    private func rusage(_ pid: pid_t) -> rusage_info_v4? {
        var ri = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &ri) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return rc == 0 ? ri : nil
    }

    /// argv of a process via KERN_PROCARGS2.
    private static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var parts: [String] = []
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }           // skip exec path
        while i < size, buf[i] == 0 { i += 1 }           // skip padding
        var cur: [UInt8] = []
        while i < size, parts.count < Int(argc) {
            if buf[i] == 0 { parts.append(String(decoding: cur, as: UTF8.self)); cur = [] } else { cur.append(buf[i]) }
            i += 1
        }
        return parts
    }

    // MARK: network

    private func resolveInterface(vmName: String, mac: String) async -> String? {
        if let c = netInterface[vmName], Date().timeIntervalSince(c.resolvedAt) < 30 { return c.name }
        // The learned-MAC "Address cache" is only printed for a single interface with -v.
        var iface: String?
        if let l = try? await runner.run("/sbin/ifconfig", ["-l"]) {
            for bridge in String(decoding: l.stdout, as: UTF8.self).split(whereSeparator: \.isWhitespace) where bridge.hasPrefix("bridge") {
                if let r = try? await runner.run("/sbin/ifconfig", ["-v", String(bridge)]), r.status == 0,
                   let found = NetworkParsing.memberInterface(forMAC: mac, ifconfigOutput: String(decoding: r.stdout, as: UTF8.self)) {
                    iface = found; break
                }
            }
        }
        guard let iface else { netInterface[vmName] = nil; return nil }
        netInterface[vmName] = (iface, Date())
        return iface
    }

    /// 64-bit per-interface byte counters via NET_RT_IFLIST2 (getifaddrs' counters are 32-bit and wrap).
    static func interfaceCounters() -> [String: (in: UInt64, out: UInt64)] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return [:] }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return [:] }
        var out: [String: (UInt64, UInt64)] = [:]
        buf.withUnsafeBytes { raw in
            var off = 0
            while off + MemoryLayout<if_msghdr>.size <= len {
                let hdr = raw.load(fromByteOffset: off, as: if_msghdr.self)
                let msgLen = Int(hdr.ifm_msglen)
                if msgLen == 0 { break }
                if Int32(hdr.ifm_type) == RTM_IFINFO2, off + MemoryLayout<if_msghdr2>.size <= len {
                    let m = raw.load(fromByteOffset: off, as: if_msghdr2.self)
                    var nameBuf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(m.ifm_index), &nameBuf) != nil {
                        out[string(nameBuf)] = (m.ifm_data.ifi_ibytes, m.ifm_data.ifi_obytes)
                    }
                }
                off += msgLen
            }
        }
        return out
    }
}
