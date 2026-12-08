import ActivityKit
import Foundation
import SwiftUI
import UserNotifications

/// Polls the printer while the app is open, keeps the Live Activity current,
/// and (when no relay is set up) starts/ends the Live Activity and posts the
/// "print finished" notification itself.
///
/// With the relay set up, the relay owns starting the Live Activity and the
/// finish alert, so they work while the app is closed. The app then only
/// refreshes an existing Live Activity while it's open.
@MainActor
final class PrintMonitor: ObservableObject {
    @Published var snapshot: MoonrakerClient.Snapshot?
    @Published var lastError: String?
    @Published var relayStatus: String = "Not set up"

    @AppStorage("printerHost") var printerHost = ""
    @AppStorage("printerName") var printerName = "Snapmaker U1"
    @AppStorage("apiKey") var apiKey = ""
    @AppStorage("relayURL") var relayURL = ""
    @AppStorage("relaySecret") var relaySecret = ""
    @AppStorage("useLayerProgress") var useLayerProgress = false

    private var pollTask: Task<Void, Never>?
    private var previousState: String?

    var relayEnabled: Bool { !relayURL.trimmingCharacters(in: .whitespaces).isEmpty }

    // MARK: Polling

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func pollOnce() async {
        guard !printerHost.isEmpty else {
            lastError = "Set the printer's IP address in Settings."
            return
        }
        do {
            let client = MoonrakerClient(host: printerHost, apiKey: apiKey.isEmpty ? nil : apiKey, useLayerProgress: useLayerProgress)
            let snap = try await client.fetch()
            snapshot = snap
            lastError = nil
            await handle(snap)
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Live Activity

    private var currentActivity: Activity<PrintActivityAttributes>? {
        Activity<PrintActivityAttributes>.activities.first { $0.activityState == .active || $0.activityState == .stale }
    }

    private func handle(_ snap: MoonrakerClient.Snapshot) async {
        let active = snap.state == "printing" || snap.state == "paused"
        let finished = ["complete", "cancelled", "error"].contains(snap.state)
        let wasActive = previousState == "printing" || previousState == "paused"
        defer { previousState = snap.state }

        let content = ActivityContent(state: snap.contentState,
                                      staleDate: Date().addingTimeInterval(5 * 60))

        if active {
            if let activity = currentActivity {
                await activity.update(content)
            } else if !relayEnabled {
                startLocalActivity(snap, content: content)
            }
            // With the relay enabled, the relay's push-to-start creates the activity.
        } else if finished, let activity = currentActivity {
            await activity.end(ActivityContent(state: snap.contentState, staleDate: nil),
                               dismissalPolicy: .after(Date().addingTimeInterval(30 * 60)))
        }

        if finished && wasActive && !relayEnabled {
            await postFinishedNotification(snap)
        }
    }

    private func startLocalActivity(_ snap: MoonrakerClient.Snapshot, content: ActivityContent<PrintActivityAttributes.ContentState>) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            lastError = "Live Activities are turned off for this app in Settings."
            return
        }
        let attrs = PrintActivityAttributes(fileName: Self.displayName(snap.fileName), printerName: printerName)
        do {
            _ = try Activity.request(attributes: attrs, content: content, pushType: nil)
        } catch {
            lastError = "Couldn't start Live Activity: \(error.localizedDescription)"
        }
    }

    static func displayName(_ file: String) -> String {
        let base = (file as NSString).lastPathComponent
        return base.replacingOccurrences(of: ".gcode", with: "", options: [.caseInsensitive])
    }

    // MARK: Local notification (no-relay mode only)

    private func postFinishedNotification(_ snap: MoonrakerClient.Snapshot) async {
        let content = UNMutableNotificationContent()
        let name = Self.displayName(snap.fileName)
        switch snap.state {
        case "complete":
            content.title = "Print finished"
            content.body = "\(name) finished in \(Fmt.duration(snap.elapsed))."
        case "cancelled":
            content.title = "Print cancelled"
            content.body = name
        default:
            content.title = "Print failed"
            content.body = snap.message ?? name
        }
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(req)
    }

    // MARK: Relay registration

    private var pushToStartToken: String?
    private var deviceToken: String?
    private var tokenTask: Task<Void, Never>?

    func observePushTokens() {
        guard tokenTask == nil else { return }
        tokenTask = Task { [weak self] in
            for await data in Activity<PrintActivityAttributes>.pushToStartTokenUpdates {
                self?.pushToStartToken = data.hexString
                await self?.registerWithRelay()
            }
        }
    }

    func setDeviceToken(_ data: Data) {
        deviceToken = data.hexString
        Task { await registerWithRelay() }
    }

    /// Sends this phone's tokens to the relay. Only needs to succeed once while on
    /// home Wi-Fi (and again if iOS rotates a token).
    func registerWithRelay() async {
        guard relayEnabled else { relayStatus = "Not set up"; return }
        guard let pushToStartToken else { relayStatus = "Waiting for Live Activity token…"; return }
        let base = relayURL.hasPrefix("http") ? relayURL : "http://\(relayURL)"
        guard let url = URL(string: base)?.appendingPathComponent("register") else {
            relayStatus = "Relay address is not valid"; return
        }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !relaySecret.isEmpty { req.setValue(relaySecret, forHTTPHeaderField: "X-Relay-Secret") }
        var body: [String: Any] = [
            "pushToStartToken": pushToStartToken,
            "frequentUpdates": ActivityAuthorizationInfo().frequentPushesEnabled,
        ]
        if let deviceToken { body["deviceToken"] = deviceToken }
        #if DEBUG
        body["environment"] = "sandbox"
        #else
        body["environment"] = "production"
        #endif
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            relayStatus = code == 200 ? "Registered ✓" : "Relay returned HTTP \(code)"
        } catch {
            relayStatus = "Can't reach relay (are you on home Wi-Fi?)"
        }
    }
}

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
