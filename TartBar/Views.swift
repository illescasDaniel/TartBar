import ServiceManagement
import SwiftUI

struct Sparkline: View {
    let values: [Double]
    var color: Color = .accentColor
    var body: some View {
        GeometryReader { geo in
            let maxV = max(values.max() ?? 1, 0.000_1)
            Path { p in
                guard values.count > 1 else { return }
                for (i, v) in values.enumerated() {
                    let x = geo.size.width * CGFloat(i) / CGFloat(values.count - 1)
                    let y = geo.size.height * (1 - CGFloat(v / maxV))
                    i == 0 ? p.move(to: CGPoint(x: x, y: y)) : p.addLine(to: CGPoint(x: x, y: y))
                }
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1.25, lineJoin: .round))
        }
        .frame(width: 70, height: 18)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 3))
    }
}

struct MetricLine: View {
    let icon: String, label: String, value: String
    let history: [Double]
    var color: Color = .accentColor
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 16).foregroundStyle(color)
            Text(label).foregroundStyle(.secondary).frame(width: 48, alignment: .leading)
            Text(value).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
            Sparkline(values: history, color: color)
        }
        .font(.callout)
    }
}

struct VMRowView: View {
    let row: VMRow
    let model: VMListViewModel
    @State private var showCredentials = false
    @State private var user = ""
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Circle().fill(row.vm.isRunning ? .green : .secondary.opacity(0.5)).frame(width: 9, height: 9)
                Text(row.vm.name).font(.headline)
                Spacer()
                if let ip = row.ip {
                    Text(ip).font(.caption).monospaced().foregroundStyle(.secondary).textSelection(.enabled)
                } else if !row.vm.isRunning {
                    Text("stopped").font(.caption).foregroundStyle(.secondary)
                }
            }
            if row.vm.isRunning { metrics }
            HStack {
                if row.vm.isRunning {
                    Button { model.openVNC(row) } label: { Label("Open VNC", systemImage: "display") }
                        .disabled(row.ip == nil)
                    Button("Stop", role: .destructive) { model.stop(row) }.disabled(row.busy)
                } else {
                    Button { model.start(row) } label: { Label("Start", systemImage: "play.fill") }.disabled(row.busy)
                }
                if row.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button { toggleCredentials() } label: { Image(systemName: "key") }
                    .help("VNC login stored in the Keychain")
            }
            .buttonStyle(.bordered).controlSize(.small)
            if showCredentials { credentialsForm }
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private var metrics: some View {
        let m = row.metrics
        let mem = row.config.map { " / " + Format.bytes(Double($0.memoryMB) * 1_048_576) } ?? ""
        VStack(spacing: 4) {
            MetricLine(icon: "cpu", label: "CPU",
                       value: m.map { String(format: "%.0f%%", $0.cpuPercent) + (row.config.map { " of \($0.cpuCount) cores" } ?? "") } ?? "…",
                       history: row.cpu.values, color: .blue)
            MetricLine(icon: "memorychip", label: "Memory",
                       value: m.map { Format.bytes(Double($0.memoryBytes)) + mem } ?? "…",
                       history: row.memory.values, color: .purple)
            MetricLine(icon: "gearshape.2", label: "GPU",
                       value: m?.gpuPercent.map { String(format: "%.0f%%", $0) } ?? (m == nil ? "…" : "–"),
                       history: row.gpu.values, color: .pink)
            MetricLine(icon: "network", label: "Network",
                       value: m.map { "↓ \(Format.rate($0.netRxPerSec))  ↑ \(Format.rate($0.netTxPerSec))" } ?? "…",
                       history: row.net.values, color: .green)
            MetricLine(icon: "internaldrive", label: "Disk",
                       value: m.map { "R \(Format.rate($0.diskReadPerSec))  W \(Format.rate($0.diskWritePerSec))" } ?? "…",
                       history: row.disk.values, color: .orange)
        }
    }

    private var credentialsForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Stored in your Keychain. Leave empty to let Screen Sharing ask.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("User", text: $user).textFieldStyle(.roundedBorder)
            SecureField("Password (optional)", text: $password).textFieldStyle(.roundedBorder)
            HStack {
                Button("Save") {
                    model.saveCredentials(VNCCredentials(user: user, password: password.isEmpty ? nil : password), for: row.vm.name)
                    showCredentials = false
                }
                Button("Clear") {
                    model.saveCredentials(nil, for: row.vm.name); user = ""; password = ""; showCredentials = false
                }
            }
        }
        .controlSize(.small)
    }

    private func toggleCredentials() {
        if !showCredentials {
            let c = model.credentials(for: row.vm.name)
            user = c?.user ?? ""; password = c?.password ?? ""
        }
        showCredentials.toggle()
    }
}

struct MenuContentView: View {
    let model: VMListViewModel
    var forSnapshot = false
    @AppStorage("showCPUInMenuBar") private var showCPU = true
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tart VMs").font(.title3.bold())
                Spacer()
                Text("\(model.runningCount) running").font(.caption).foregroundStyle(.secondary)
            }
            if let e = model.error {
                Label(e, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            if model.rows.isEmpty && model.error == nil {
                Text("No VMs found.").foregroundStyle(.secondary)
            }
            // A ScrollView in a MenuBarExtra window has no ideal height and collapses to nothing, so the rows are a
            // plain stack; only a long list scrolls, at a fixed height.
            if forSnapshot || model.rows.count <= 3 {
                VStack(spacing: 8) { ForEach(model.rows) { VMRowView(row: $0, model: model) } }
            } else {
                ScrollView {
                    VStack(spacing: 8) { ForEach(model.rows) { VMRowView(row: $0, model: model) } }
                }
                .frame(height: 520)
            }
            Divider()
            Toggle("Show CPU in menu bar", isOn: $showCPU).toggleStyle(.checkbox)
            Toggle("Launch at login", isOn: Binding(get: { launchAtLogin }, set: { setLaunchAtLogin($0) })).toggleStyle(.checkbox)
            if let loginError { Text(loginError).font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Quit TartBar") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
            }
        }
        .padding(12)
        .frame(width: 360)
        .onAppear { model.isMenuOpen = true }
        .onDisappear { model.isMenuOpen = false }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            launchAtLogin = SMAppService.mainApp.status == .enabled
            loginError = nil
        } catch { loginError = error.localizedDescription }
    }
}

struct MenuBarLabel: View {
    let model: VMListViewModel
    @AppStorage("showCPUInMenuBar") private var showCPU = true
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: model.runningCount > 0 ? "shippingbox.fill" : "shippingbox")
            if showCPU, let cpu = model.menuBarCPU {
                Text(String(format: "%.0f%%", cpu)).monospacedDigit()
            }
        }
    }
}
