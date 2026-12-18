import Foundation
import Testing
@testable import TartBar

@Suite("Tart CLI parsing")
struct ParsingTests {
    @Test func parsesList() throws {
        let json = #"""
        [{"Name":"macos-ci","Disk":null,"Running":true,"Size":51,"State":"running","Source":"local","Accessed":"2026-12-17T14:49:37Z"},
         {"Name":"base","Running":false,"Size":30,"State":"stopped","Source":"oci"}]
        """#
        let vms = try TartParser.parseList(Data(json.utf8))
        #expect(vms.count == 2)
        #expect(vms[0] == VM(name: "macos-ci", isRunning: true, state: "running", sizeGB: 51, source: "local"))
        #expect(!vms[1].isRunning && vms[1].source == "oci")
    }

    @Test func listRejectsGarbage() {
        #expect(throws: TartError.self) { try TartParser.parseList(Data("nope".utf8)) }
    }

    @Test func parsesConfig() throws {
        let json = #"{"State":"running","Memory":14336,"Display":"1680x945","MACAddress":"1e:9a:05:bc:7d:11","CPU":6,"Size":"51.050"}"#
        let c = try TartParser.parseConfig(Data(json.utf8))
        #expect(c == VMConfig(cpuCount: 6, memoryMB: 14336, macAddress: "1e:9a:05:bc:7d:11", display: "1680x945"))
    }

    @Test(arguments: [("192.168.64.2\n", "192.168.64.2"), ("", nil), ("not an ip", nil), ("300.1.1.1", nil)])
    func parsesIP(input: String, expected: String?) {
        #expect(TartParser.parseIP(input) == expected)
    }
}

@Suite("Metric deltas")
struct MetricsTests {
    private func sample(t: Double, cpu: Double = 0, disk: (UInt64, UInt64) = (0, 0), net: (UInt64, UInt64)? = nil) -> RawSample {
        RawSample(timestamp: t, cpuSeconds: cpu, memoryBytes: 1000, diskReadBytes: disk.0, diskWrittenBytes: disk.1,
                  netRxBytes: net?.0, netTxBytes: net?.1)
    }

    @Test func computesRates() throws {
        let a = sample(t: 10, cpu: 5, disk: (100, 200), net: (1000, 2000))
        let b = sample(t: 12, cpu: 8, disk: (300, 1200), net: (5000, 2400))
        let m = try #require(MetricsCalculator.metrics(previous: a, current: b, cpuCount: 6))
        #expect(abs(m.cpuPercent - 25) < 0.001)       // 3 cpu-s in 2 s = 150% of a core = 25% of 6
        #expect(m.diskReadPerSec == 100)
        #expect(m.diskWritePerSec == 500)
        #expect(m.netRxPerSec == 2000)
        #expect(m.netTxPerSec == 200)
    }

    @Test func clampsAndHandlesResets() throws {
        let a = sample(t: 0, cpu: 100, disk: (5000, 5000))
        let b = sample(t: 1, cpu: 0, disk: (10, 10))
        let m = try #require(MetricsCalculator.metrics(previous: a, current: b, cpuCount: 2))
        #expect(m.cpuPercent == 0 && m.diskReadPerSec == 0 && m.diskWritePerSec == 0)
        #expect(m.netRxPerSec == nil)
        let busy = sample(t: 2, cpu: 50)
        #expect(try #require(MetricsCalculator.metrics(previous: b, current: busy, cpuCount: 1)).cpuPercent == 100)
    }

    @Test func rejectsZeroInterval() {
        let a = sample(t: 1)
        #expect(MetricsCalculator.metrics(previous: a, current: a, cpuCount: 1) == nil)
    }

    @Test func historyKeepsNewest() {
        var h = History(capacity: 3)
        for i in 1...5 { h.append(Double(i)) }
        #expect(h.values == [3, 4, 5])
    }
}

@Suite("Network parsing")
struct NetworkParsingTests {
    @Test func normalizesMAC() {
        #expect(NetworkParsing.normalizeMAC("1E:9A:5:BC:7D:11") == "1e:9a:05:bc:7d:11")
    }

    @Test func findsMemberFromAddressCache() {
        let out = """
        bridge100: flags=8a63<UP>
        \tmember: vmenet0 flags=20803<LEARNING>
        \tAddress cache:
        \t\t1e:9a:5:bc:7d:11 Vlan1 vmenet0 1151 flags=0<>
        \t\t2a:00:5:bc:7d:99 Vlan1 vmenet1 51 flags=0<>
        """
        #expect(NetworkParsing.memberInterface(forMAC: "1e:9a:05:bc:7d:11", ifconfigOutput: out) == "vmenet0")
        #expect(NetworkParsing.memberInterface(forMAC: "2a:00:05:bc:7d:99", ifconfigOutput: out) == "vmenet1")
        #expect(NetworkParsing.memberInterface(forMAC: "aa:aa:aa:aa:aa:aa", ifconfigOutput: out) == nil)
    }

    @Test func extractsVMNameFromArgv() {
        #expect(NetworkParsing.vmName(fromTartArguments: ["tart", "run", "macos-ci", "--no-graphics", "--dir", "inbox:/x:ro"]) == "macos-ci")
        #expect(NetworkParsing.vmName(fromTartArguments: ["tart", "run", "--no-graphics", "--dir", "a:/b", "vm2"]) == "vm2")
        #expect(NetworkParsing.vmName(fromTartArguments: ["tart", "list"]) == nil)
    }
}

@Suite("VNC URL")
struct VNCURLTests {
    @Test func withoutCredentials() {
        #expect(VNCURL.make(ip: "192.168.64.2", credentials: nil)?.absoluteString == "vnc://192.168.64.2")
    }
    @Test func withUserAndEscapedPassword() {
        let u = VNCURL.make(ip: "10.0.0.5", credentials: VNCCredentials(user: "admin", password: "p@ss/word"))
        let parts = u.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        #expect(parts?.user == "admin")
        #expect(parts?.password == "p@ss/word")
        #expect(parts?.host == "10.0.0.5")
        #expect(u?.absoluteString.contains("p@ss/word") == false)   // reserved characters are escaped
    }
    @Test func userOnly() {
        #expect(VNCURL.make(ip: "10.0.0.5", credentials: VNCCredentials(user: "admin", password: nil))?.absoluteString == "vnc://admin@10.0.0.5")
    }
}

@Suite("Process pairing")
struct PairingTests {
    typealias T = TartProcess
    typealias H = HelperProcess

    @Test func responsibleMatchWins() {
        let r = ProcessPairing.pair(tarts: [T(pid: 10, vmName: "a", start: 100), T(pid: 20, vmName: "b", start: 100)],
                                    helpers: [H(pid: 21, start: 100, responsiblePID: 20), H(pid: 11, start: 100, responsiblePID: 10)])
        #expect(r == [10: 11, 20: 21])
    }

    @Test func fallsBackToClosestStartTime() {
        // Both launched from a shell: responsible pid is the shell (5), start times disambiguate.
        let r = ProcessPairing.pair(
            tarts: [T(pid: 10, vmName: "a", start: 100), T(pid: 20, vmName: "b", start: 200)],
            helpers: [H(pid: 21, start: 200.4, responsiblePID: 5), H(pid: 11, start: 100.2, responsiblePID: 5)])
        #expect(r == [10: 11, 20: 21])
    }

    @Test func singlePairIsMatchedEvenFarApart() {
        let r = ProcessPairing.pair(tarts: [T(pid: 10, vmName: "a", start: 100)], helpers: [H(pid: 11, start: 160, responsiblePID: 5)])
        #expect(r == [10: 11])
    }

    @Test func mixedResponsibleAndTimeMatches() {
        let r = ProcessPairing.pair(
            tarts: [T(pid: 10, vmName: "a", start: 100), T(pid: 20, vmName: "b", start: 300)],
            helpers: [H(pid: 11, start: 500, responsiblePID: 10), H(pid: 21, start: 301, responsiblePID: 5)])
        #expect(r == [10: 11, 20: 21])
    }

    @Test func doesNotGuessWhenAmbiguousAndFar() {
        let r = ProcessPairing.pair(
            tarts: [T(pid: 10, vmName: "a", start: 100), T(pid: 20, vmName: "b", start: 200)],
            helpers: [H(pid: 11, start: 150, responsiblePID: 5), H(pid: 21, start: 250, responsiblePID: 5)])
        #expect(r.isEmpty)
    }

    @Test func unrelatedHelperIsNotClaimed() {
        // A helper from another app (e.g. UTM) must not be paired with a tart that has its own helper.
        let r = ProcessPairing.pair(tarts: [T(pid: 10, vmName: "a", start: 100)],
                                    helpers: [H(pid: 11, start: 100.5, responsiblePID: 10), H(pid: 99, start: 100.4, responsiblePID: 7)])
        #expect(r == [10: 11])
    }

    @Test func parsesGPUCreator() {
        #expect(GPUUsage.parsePID("pid 8761, com.apple.Virtua") == 8761)
        #expect(GPUUsage.parsePID("kernel_task") == nil)
    }

    @Test func gpuAccumulatorHandlesProcessChurn() {
        var acc = GPUAccumulator()
        let helper = GPUClient(pid: 11, name: "com.apple.Virtua", gpuNanoseconds: 1_000)
        let other = GPUClient(pid: 99, name: "WindowServer", gpuNanoseconds: 5_000_000_000)
        func task(_ pid: pid_t, _ ns: UInt64) -> GPUClient { GPUClient(pid: pid, name: "com.apple.gpusw.", gpuNanoseconds: ns) }
        // Baseline: existing history is not counted.
        #expect(acc.update(clients: [helper, other, task(50, 3_000_000_000)], ownPIDs: [10, 11], runningVMCount: 1) == 0)
        // Task 50 works 1 s; a new task 51 appears and has worked 2 s.
        #expect(acc.update(clients: [helper, other, task(50, 4_000_000_000), task(51, 2_000_000_000)], ownPIDs: [10, 11], runningVMCount: 1) == 3)
        // Task 50 exits (its counter disappears); total must not go down.
        #expect(acc.update(clients: [helper, other, task(51, 2_500_000_000)], ownPIDs: [10, 11], runningVMCount: 1) == 3.5)
    }

    @Test func gpuIsUnavailableWithSeveralVMs() {
        var acc = GPUAccumulator()
        #expect(acc.update(clients: [], ownPIDs: [1], runningVMCount: 2) == nil)
    }

    @Test func gpuPercentFromDeltas() throws {
        var a = RawSample(timestamp: 0, cpuSeconds: 0, memoryBytes: 0, diskReadBytes: 0, diskWrittenBytes: 0, netRxBytes: nil, netTxBytes: nil, gpuSeconds: 1)
        var b = a; b.timestamp = 2; b.gpuSeconds = 2
        #expect(try #require(MetricsCalculator.metrics(previous: a, current: b, cpuCount: 1)).gpuPercent == 50)
        a.gpuSeconds = nil
        #expect(try #require(MetricsCalculator.metrics(previous: a, current: b, cpuCount: 1)).gpuPercent == nil)
    }
}

// MARK: - Mocks

final class MockRunner: CommandRunner, @unchecked Sendable {
    var results: [String: CommandResult] = [:]
    private(set) var calls: [[String]] = []
    private(set) var spawned: [[String]] = []
    func run(_ executable: String, _ arguments: [String]) async throws -> CommandResult {
        calls.append(arguments)
        return results[arguments.joined(separator: " ")] ?? CommandResult(status: 1, stdout: Data(), stderr: "unexpected")
    }
    func spawnDetached(_ executable: String, _ arguments: [String]) throws { spawned.append(arguments) }
}

struct MockClient: TartClient {
    var vms: [VM]
    var config = VMConfig(cpuCount: 4, memoryMB: 8192, macAddress: "aa:bb:cc:dd:ee:ff", display: nil)
    var address: String? = "192.168.64.9"
    func list() async throws -> [VM] { vms }
    func config(of name: String) async throws -> VMConfig { config }
    func ip(of name: String) async throws -> String? { address }
    func start(_ name: String) async throws {}
    func stop(_ name: String) async throws {}
}

final class ScriptedSampler: MetricsSampler, @unchecked Sendable {
    private var queue: [RawSample]
    init(_ samples: [RawSample]) { queue = samples }
    func sample(vmName: String, macAddress: String?, runningVMCount: Int) async -> RawSample? { queue.isEmpty ? nil : queue.removeFirst() }
}

struct MockCredentials: CredentialsStore {
    var stored: VNCCredentials?
    func load(vm: String) -> VNCCredentials? { stored }
    func save(_ credentials: VNCCredentials, vm: String) throws {}
    func delete(vm: String) {}
}

final class RecordingOpener: URLOpener, @unchecked Sendable {
    nonisolated(unsafe) var opened: [URL] = []
    @MainActor func open(_ url: URL) { opened.append(url) }
}

@Suite("CLI client")
struct CLIClientTests {
    @Test func listUsesJSONFormat() async throws {
        let r = MockRunner()
        r.results["list --format json"] = CommandResult(status: 0, stdout: Data(#"[{"Name":"a","Running":true,"Size":1}]"#.utf8), stderr: "")
        let c = CLITartClient(runner: r, executable: "/bin/tart")
        #expect(try await c.list().map(\.name) == ["a"])
    }

    @Test func ipIsNilWhenCommandFails() async throws {
        let r = MockRunner()
        let c = CLITartClient(runner: r, executable: "/bin/tart")
        #expect(try await c.ip(of: "a") == nil)
    }

    @Test func startSpawnsHeadlessDetached() async throws {
        let r = MockRunner()
        try await CLITartClient(runner: r, executable: "/bin/tart").start("vm")
        #expect(r.spawned == [["run", "--no-graphics", "vm"]])
    }

    @Test func missingBinaryThrows() async {
        await #expect(throws: TartError.notInstalled) { try await CLITartClient(runner: MockRunner(), executable: nil).list() }
    }
}

@MainActor @Suite("View model")
struct ViewModelTests {
    @Test func buildsMetricsAndHistoryFromTwoPolls() async throws {
        let s1 = RawSample(timestamp: 0, cpuSeconds: 0, memoryBytes: 100, diskReadBytes: 0, diskWrittenBytes: 0, netRxBytes: 0, netTxBytes: 0)
        let s2 = RawSample(timestamp: 1, cpuSeconds: 2, memoryBytes: 200, diskReadBytes: 1000, diskWrittenBytes: 0, netRxBytes: 500, netTxBytes: 100)
        let vm = VM(name: "a", isRunning: true, state: "running", sizeGB: 1, source: "local")
        let model = VMListViewModel(client: MockClient(vms: [vm, VM(name: "b", isRunning: false, state: "stopped", sizeGB: 1, source: "local")]),
                                    sampler: ScriptedSampler([s1, s2]), credentials: MockCredentials(), opener: RecordingOpener())
        await model.refresh()
        #expect(model.rows[0].metrics == nil)           // needs two samples for a rate
        await model.refresh()
        let m = try #require(model.rows[0].metrics)
        #expect(m.cpuPercent == 50)                      // 2 cpu-s / 1 s over 4 cores
        #expect(m.diskReadPerSec == 1000 && m.netRxPerSec == 500 && m.netTxPerSec == 100)
        #expect(model.rows[0].cpu.values == [50])
        #expect(model.rows[0].ip == "192.168.64.9")
        #expect(model.rows[1].metrics == nil && model.rows[1].ip == nil)
        #expect(model.runningCount == 1)
        #expect(model.menuBarCPU == 50)
    }

    @Test func openVNCUsesStoredCredentials() async throws {
        let vm = VM(name: "a", isRunning: true, state: "running", sizeGB: 1, source: "local")
        let opener = RecordingOpener()
        let model = VMListViewModel(client: MockClient(vms: [vm]), sampler: ScriptedSampler([]),
                                    credentials: MockCredentials(stored: VNCCredentials(user: "u", password: nil)), opener: opener)
        await model.refresh()
        model.openVNC(model.rows[0])
        #expect(opener.opened.map(\.absoluteString) == ["vnc://u@192.168.64.9"])
    }
}
