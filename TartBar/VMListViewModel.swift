import Foundation
import Observation

struct VMRow: Identifiable, Equatable {
    var vm: VM
    var config: VMConfig?
    var ip: String?
    var metrics: VMMetrics?
    var cpu = History(), memory = History(), net = History(), disk = History(), gpu = History()
    var busy = false
    var id: String { vm.name }
}

@MainActor @Observable
final class VMListViewModel {
    private(set) var rows: [VMRow] = []
    private(set) var error: String?
    var isMenuOpen = false { didSet { if isMenuOpen { wake() } } }

    private let client: TartClient
    private let sampler: MetricsSampler
    private let credentials: CredentialsStore
    private let opener: URLOpener
    private var previous: [String: RawSample] = [:]
    private var pollTask: Task<Void, Never>?
    private var wakeRequested = false

    /// Poll fast while the menu is visible, slowly otherwise (still keeps the menu bar icon fresh).
    var openInterval: Duration = .seconds(1)
    var closedInterval: Duration = .seconds(5)

    init(client: TartClient, sampler: MetricsSampler, credentials: CredentialsStore, opener: URLOpener) {
        self.client = client; self.sampler = sampler; self.credentials = credentials; self.opener = opener
    }

    // MARK: derived

    var runningCount: Int { rows.filter(\.vm.isRunning).count }
    /// Highest CPU among running VMs, for the optional menu bar readout.
    var menuBarCPU: Double? { rows.filter(\.vm.isRunning).compactMap { $0.metrics?.cpuPercent }.max() }

    // MARK: polling

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                await self.sleep()
            }
        }
    }

    func stopPolling() { pollTask?.cancel(); pollTask = nil }

    /// Sleeps for the current interval in short ticks so opening the menu cuts the wait short.
    private func sleep() async {
        let deadline = ContinuousClock.now + (isMenuOpen ? openInterval : closedInterval)
        wakeRequested = false
        while ContinuousClock.now < deadline, !wakeRequested, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func wake() { wakeRequested = true }

    /// One polling pass: list VMs, then sample every running one.
    func refresh() async {
        let vms: [VM]
        do { vms = try await client.list(); error = nil }
        catch { self.error = error.localizedDescription; return }

        var next: [VMRow] = []
        for vm in vms {
            var row = rows.first { $0.vm.name == vm.name } ?? VMRow(vm: vm)
            row.vm = vm
            if vm.isRunning {
                if row.config == nil { row.config = try? await client.config(of: vm.name) }
                if row.ip == nil { row.ip = try? await client.ip(of: vm.name) }
                if let raw = await sampler.sample(vmName: vm.name, macAddress: row.config?.macAddress,
                                                   runningVMCount: vms.filter(\.isRunning).count) {
                    if let prev = previous[vm.name],
                       let m = MetricsCalculator.metrics(previous: prev, current: raw, cpuCount: row.config?.cpuCount ?? 1) {
                        row.metrics = m
                        row.cpu.append(m.cpuPercent)
                        row.memory.append(Double(m.memoryBytes))
                        row.net.append((m.netRxPerSec ?? 0) + (m.netTxPerSec ?? 0))
                        row.disk.append(m.diskReadPerSec + m.diskWritePerSec)
                        row.gpu.append(m.gpuPercent ?? 0)
                    }
                    previous[vm.name] = raw
                }
            } else {
                row.ip = nil; row.metrics = nil; previous[vm.name] = nil
                row.cpu = History(); row.memory = History(); row.net = History(); row.disk = History(); row.gpu = History()
            }
            next.append(row)
        }
        rows = next
    }

    /// Screenshot helper: shows `name` instead of the real VM names.
    func aliasForSnapshot(_ name: String) {
        for i in rows.indices { rows[i].vm.name = rows.count == 1 ? name : "\(name)-\(i + 1)" }
    }

    // MARK: actions

    func openVNC(_ row: VMRow) {
        guard let ip = row.ip, let url = VNCURL.make(ip: ip, credentials: credentials.load(vm: row.vm.name)) else { return }
        opener.open(url)
    }

    func start(_ row: VMRow) { perform(row) { try await $0.start(row.vm.name) } }
    func stop(_ row: VMRow) { perform(row) { try await $0.stop(row.vm.name) } }

    private func perform(_ row: VMRow, _ action: @escaping @Sendable (TartClient) async throws -> Void) {
        setBusy(row.vm.name, true)
        Task {
            do { try await action(client); try? await Task.sleep(for: .seconds(1)) }
            catch { self.error = error.localizedDescription }
            setBusy(row.vm.name, false)
            await refresh()
        }
    }

    private func setBusy(_ name: String, _ busy: Bool) {
        if let i = rows.firstIndex(where: { $0.vm.name == name }) { rows[i].busy = busy }
    }

    func credentials(for vm: String) -> VNCCredentials? { credentials.load(vm: vm) }
    func saveCredentials(_ c: VNCCredentials?, for vm: String) {
        do {
            if let c, !c.user.isEmpty { try credentials.save(c, vm: vm) } else { credentials.delete(vm: vm) }
        } catch { self.error = error.localizedDescription }
    }
}
