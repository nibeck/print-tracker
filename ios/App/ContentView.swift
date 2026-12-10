import SwiftUI

struct ContentView: View {
    @EnvironmentObject var monitor: PrintMonitor
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                if let error = monitor.lastError {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                if let s = monitor.snapshot {
                    statusSection(s)
                    tempsSection(s)
                } else if monitor.lastError == nil {
                    Section { ProgressView("Connecting to printer…") }
                }
                ModeSection()
            }
            .navigationTitle(monitor.printerName)
            .toolbar {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
            .sheet(isPresented: $showSettings) { SettingsView().environmentObject(monitor) }
            .refreshable { await monitor.pollOnce() }
        }
    }

    @ViewBuilder
    private func statusSection(_ s: MoonrakerClient.Snapshot) -> some View {
        Section("Print") {
            LabeledContent("State", value: s.contentState.stateLabel)
            if !s.fileName.isEmpty {
                LabeledContent("File", value: PrintMonitor.displayName(s.fileName))
            }
            if s.state == "printing" || s.state == "paused" || s.state == "complete" {
                VStack(alignment: .leading) {
                    ProgressView(value: s.progress)
                    Text(Fmt.percent(s.progress)).font(.title2.monospacedDigit().bold())
                }
                LabeledContent("Elapsed", value: Fmt.duration(s.elapsed))
                if let eta = s.contentState.eta {
                    LabeledContent("Done at") { Text(eta, style: .time) }
                    LabeledContent("Remaining") { Text(eta, style: .relative) }
                }
                if let cur = s.currentLayer, let total = s.totalLayers, total > 0 {
                    LabeledContent("Layer", value: "\(cur) / \(total)")
                }
            }
            if let msg = s.message { Text(msg).font(.footnote).foregroundStyle(.secondary) }
            if let at = monitor.estimateScheduledFor {
                LabeledContent("Backup alert") { Text(at, style: .time) }
            }
        }
    }

    private func tempsSection(_ s: MoonrakerClient.Snapshot) -> some View {
        Section("Temperatures") {
            LabeledContent("Nozzle T\(s.activeTool ?? 1)",
                           value: "\(Fmt.temp(s.nozzleTemp)) / \(Fmt.temp(s.nozzleTarget))")
            LabeledContent("Bed", value: "\(Fmt.temp(s.bedTemp)) / \(Fmt.temp(s.bedTarget))")
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var monitor: PrintMonitor
    @Environment(\.dismiss) private var dismiss
    // Same keys as PrintMonitor's @AppStorage, so both see the same values.
    @AppStorage("printerHost") private var printerHost = ""
    @AppStorage("printerName") private var printerName = "Snapmaker U1"
    @AppStorage("apiKey") private var apiKey = ""
    @AppStorage("relayURL") private var relayURL = ""
    @AppStorage("relaySecret") private var relaySecret = ""
    @AppStorage("useLayerProgress") private var useLayerProgress = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("IP address, e.g. 192.168.1.50", text: $printerHost)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Name", text: $printerName)
                    SecureField("Moonraker API key (usually blank)", text: $apiKey)
                    Toggle("Use layer count for %", isOn: $useLayerProgress)
                } header: { Text("Printer") } footer: {
                    Text("Shown on the printer's screen under network settings. Port 80 and 7125 are tried automatically; add :port to force one.")
                }
                Section {
                    TextField("e.g. 192.168.1.20:8787", text: $relayURL)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Shared secret (optional)", text: $relaySecret)
                    Button("Check and register now") { Task { await monitor.refreshRelayStatus() } }
                    LabeledContent("Status", value: monitor.relay.label)
                } header: { Text("Home relay (optional)") } footer: {
                    Text("Without a relay, the app reads the printer while it's open, and the Live Activity and finish alert run on the printer's time estimate. With the relay running on your home computer, the Live Activity gets real updates in the background, starts on its own when a print begins, and you get accurate done, failed and paused alerts.")
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

/// Shows which mode the app is in, so it's clear whether background updates are live or estimated.
struct ModeSection: View {
    @EnvironmentObject var monitor: PrintMonitor

    var body: some View {
        Section {
            if monitor.relayConnected {
                Label("Live updates via relay", systemImage: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(.green)
            } else {
                Label("Local only", systemImage: "iphone")
                    .foregroundStyle(.secondary)
            }
            if monitor.relayConfigured {
                LabeledContent("Relay", value: monitor.relay.label)
                if let at = monitor.lastRelayContact {
                    LabeledContent("Last contact") { Text(at, style: .relative) }
                }
            }
        } header: { Text("Background updates") } footer: {
            Text(monitor.relayConnected
                 ? "The relay updates the Live Activity and sends the finish alert while the app is closed."
                 : "While the app is closed, the Live Activity counts down from the printer's estimate and a local alert fires at the estimated finish. Pauses or failures show up next time you open the app.")
        }
    }
}

extension PrintMonitor.RelayState {
    var label: String {
        switch self {
        case .notSetUp: return "Not set up"
        case .checking: return "Checking…"
        case .connected(registered: true): return "Connected ✓"
        case .connected(registered: false): return "Connected, registering…"
        case .unreachable(let why): return "Not reachable (\(why))"
        }
    }
}
