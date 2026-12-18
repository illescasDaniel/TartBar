import SwiftUI

@main
struct TartBarApp: App {
    @State private var model: VMListViewModel

    init() {
        let m = VMListViewModel(
            client: CLITartClient(), sampler: SystemMetricsSampler(),
            credentials: KeychainCredentialsStore(), opener: WorkspaceURLOpener())
        m.startPolling()
        if let i = CommandLine.arguments.firstIndex(of: "--log"), CommandLine.arguments.count > i + 1 {
            Snapshot.log(model: m, seconds: Int(CommandLine.arguments[i + 1]) ?? 10)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > i + 1 {
            Snapshot.schedule(model: m, path: CommandLine.arguments[i + 1],
                              delay: CommandLine.arguments.count > i + 2 ? Int(CommandLine.arguments[i + 2]) ?? 6 : 6)
        }
        _model = State(initialValue: m)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

/// `TartBar --snapshot out.png [delaySeconds]`: renders the menu content after a few polls and quits.
/// Used for docs/screenshots and to verify real numbers without UI scripting.
@MainActor enum Snapshot {
    /// `TartBar --log N`: prints each running VM's live metrics once a second for N seconds, then quits.
    static func log(model: VMListViewModel, seconds: Int) {
        model.isMenuOpen = true
        Task {
            for _ in 0..<seconds {
                try? await Task.sleep(for: .seconds(1))
                for r in model.rows where r.vm.isRunning {
                    guard let m = r.metrics else { print(r.vm.name, "waiting"); continue }
                    print(String(format: "%@ cpu %.1f%% gpu %@ mem %.2f GB disk r %.0f w %.0f B/s net rx %.0f tx %.0f B/s",
                                 r.vm.name, m.cpuPercent, m.gpuPercent.map { String(format: "%.1f%%", $0) } ?? "-",
                                 Double(m.memoryBytes) / 1e9, m.diskReadPerSec, m.diskWritePerSec,
                                 m.netRxPerSec ?? -1, m.netTxPerSec ?? -1))
                }
                fflush(stdout)
            }
            exit(0)
        }
    }

    static func schedule(model: VMListViewModel, path: String, delay: Int) {
        model.isMenuOpen = true
        Task {
            try? await Task.sleep(for: .seconds(delay))
            // Optional: show a different VM name in screenshots (e.g. for docs), via TARTBAR_SNAPSHOT_VM_ALIAS.
            if let alias = ProcessInfo.processInfo.environment["TARTBAR_SNAPSHOT_VM_ALIAS"] { model.aliasForSnapshot(alias) }
            let r = ImageRenderer(content: MenuContentView(model: model, forSnapshot: true).background(Color(nsColor: .windowBackgroundColor)))
            r.scale = 2
            if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
            for row in model.rows { print(row.vm.name, row.ip ?? "-", row.metrics.map { "\($0)" } ?? "no metrics") }
            exit(0)
        }
    }
}
