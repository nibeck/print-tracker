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
                Section("Push relay") {
                    LabeledContent("Status", value: monitor.relayStatus)
                }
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
                    Button("Register now") { Task { await monitor.registerWithRelay() } }
                    LabeledContent("Status", value: monitor.relayStatus)
                } header: { Text("Home relay") } footer: {
                    Text("The relay on your home computer starts and updates the Live Activity and sends the finish alert, even with the app closed. Register once while on home Wi-Fi. Leave blank to use app-only mode (updates only while the app is open).")
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
