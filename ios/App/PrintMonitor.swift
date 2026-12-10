import ActivityKit
import Foundation
import SwiftUI
import UserNotifications

/// Local-first print monitor.
///
/// While the app is open it reads the Snapmaker U1 directly over the LAN every
/// few seconds and owns the Live Activity: it starts one when a print is running,
/// keeps it current, and ends it when the print is over. Progress in the Live
/// Activity is timer-based (see `ContentState.progressInterval`), so the bar and
/// countdown keep moving after iOS suspends the app. A local "should be done"
/// notification is scheduled for the estimated finish time as a backup.
///
/// The relay on the home computer is optional. When it's reachable and has this
/// phone's tokens, the app subscribes its Live Activity to the relay's broadcast
/// channel so the relay can push real updates in the background, and lets the
/// relay send the accurate finish alert. If the relay isn't there, everything
/// above still works from the estimate.
@MainActor
final class PrintMonitor: ObservableObject {
    @Published var snapshot: MoonrakerClient.Snapshot?
    @Published var lastError: String?
    @Published private(set) var relay: RelayState = .notSetUp
    @Published private(set) var lastRelayContact: Date?
    @Published private(set) var estimateScheduledFor: Date?

    @AppStorage("printerHost") var printerHost = ""
    @AppStorage("printerName") var printerName = "Snapmaker U1"
    @AppStorage("apiKey") var apiKey = ""
    @AppStorage("relayURL") var relayURL = ""
    @AppStorage("relaySecret") var relaySecret = ""
    @AppStorage("useLayerProgress") var useLayerProgress = false

    enum RelayState: Equatable {
        case notSetUp
        case checking
        /// Reachable. `registered` = it has this phone's push tokens.
        case connected(registered: Bool)
        case unreachable(String)
    }

    private var pollTask: Task<Void, Never>?
    private var previousState: String?
    private var lastRelayCheck = Date.distantPast

    var relayConfigured: Bool { !relayURL.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The relay is reachable and can push to this phone. Only then does the app
    /// hand background updates and the finish alert over to it.
    var relayConnected: Bool { relay == .connected(registered: true) }

    private var relayClient: RelayClient { RelayClient(address: relayURL, secret: relaySecret) }

    // MARK: Polling (foreground only)

    func startPolling() {
        guard pollTask == nil else { return }
        lastRelayCheck = .distantPast  // re-check the relay every time the app opens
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
        if Date().timeIntervalSince(lastRelayCheck) > 15 {
            await refreshRelayStatus()
        }
        guard !printerHost.isEmpty else {
            lastError = "Set the printer's IP address in Settings."
            return
        }
        do {
            let client = MoonrakerClient(host: printerHost, apiKey: apiKey.isEmpty ? nil : apiKey,
                                         useLayerProgress: useLayerProgress)
            let snap = try await client.fetch()
            snapshot = snap
            lastError = nil
            await handle(snap)
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Relay status

    func refreshRelayStatus() async {
        lastRelayCheck = Date()
        guard relayConfigured else { relay = .notSetUp; return }
        if lastRelayContact == nil { relay = .checking }
        do {
            let status = try await relayClient.status()
            lastRelayContact = Date()
            relay = .connected(registered: status.registered)
            if !status.registered || needsRegistration { await registerWithRelay() }
        } catch {
            relay = .unreachable(error.localizedDescription)
        }
    }

    // MARK: Print state -> Live Activity + notifications

    private func handle(_ snap: MoonrakerClient.Snapshot) async {
        let wasActive = previousState == "printing" || previousState == "paused"
        defer { previousState = snap.state }

        if snap.isActive {
            if let activity = await ensureActivity(for: snap) {
                await activity.update(content(for: snap, activity: activity))
            }
            if snap.state == "printing" {
                await scheduleEstimatedDone(snap)
            } else {
                cancelEstimatedDone()  // paused: the ETA means nothing until it resumes
            }
            return
        }

        cancelEstimatedDone()
        for activity in liveActivities {
            if snap.isFinished {
                await activity.end(ActivityContent(state: snap.contentState, staleDate: nil),
                                   dismissalPolicy: .after(Date().addingTimeInterval(30 * 60)))
            } else {
                await activity.end(nil, dismissalPolicy: .immediate)  // back to standby
            }
        }
        // The relay sends the accurate alert when it's connected; otherwise we do,
        // but only if we watched the print end ourselves.
        if snap.isFinished && wasActive && !relayConnected {
            await postFinishedNotification(snap)
        }
    }

    private var liveActivities: [Activity<PrintActivityAttributes>] {
        Activity<PrintActivityAttributes>.activities.filter {
            $0.activityState == .active || $0.activityState == .stale
        }
    }

    /// Finds or starts the one Live Activity for the current print, and ends any
    /// others (leftovers from an earlier print, or a duplicate created when the
    /// relay's push-to-start and the app both started one).
    private func ensureActivity(for snap: MoonrakerClient.Snapshot) async -> Activity<PrintActivityAttributes>? {
        let name = Self.displayName(snap.fileName)
        let all = liveActivities
        let mine = all.filter { $0.attributes.fileName == name }
        for other in all where other.attributes.fileName != name {
            await other.end(nil, dismissalPolicy: .immediate)
        }

        // Prefer an activity the relay can push to.
        var keep = mine.first { $0.attributes.channelId != nil } ?? mine.first

        let wantsUpgrade = keep?.attributes.channelId == nil && relayConnected && claimAllowed(snap.fileName)
        if keep == nil || wantsUpgrade {
            var channel: String?
            if relayConnected, claimAllowed(snap.fileName) || keep == nil,
               let job = try? await claimWithRelay(snap.fileName) {
                // The relay's own push-to-start is already on its way; give it a moment
                // instead of starting a second activity.
                if keep == nil, job.pushToStartSent == true,
                   let started = job.started, Date().timeIntervalSince1970 - started < 20 {
                    return nil
                }
                channel = job.channel
            }
            // Start a new one if there's none, or to swap a local-only activity for
            // one the relay can update.
            if keep == nil || channel != nil, let started = startActivity(snap, channel: channel) {
                keep = started
            }
        }

        for activity in mine where activity.id != keep?.id {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        return keep
    }

    private var lastClaim: (file: String, at: Date)?

    /// Don't ask the relay for the same file more than every 30 s.
    private func claimAllowed(_ file: String) -> Bool {
        guard let lastClaim, lastClaim.file == file else { return true }
        return Date().timeIntervalSince(lastClaim.at) > 30
    }

    private func claimWithRelay(_ file: String) async throws -> RelayClient.Job {
        lastClaim = (file, Date())
        return try await relayClient.claim(fileName: file)
    }

    private func startActivity(_ snap: MoonrakerClient.Snapshot, channel: String?) -> Activity<PrintActivityAttributes>? {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            lastError = "Live Activities are turned off for this app in Settings."
            return nil
        }
        let attrs = PrintActivityAttributes(fileName: Self.displayName(snap.fileName),
                                            printerName: printerName, channelId: channel)
        let content = ActivityContent(state: snap.contentState, staleDate: staleDate(for: snap, pushed: channel != nil))
        do {
            return try Activity.request(attributes: attrs, content: content,
                                        pushType: channel.map { .channel($0) })
        } catch {
            lastError = "Couldn't start Live Activity: \(error.localizedDescription)"
            return nil
        }
    }

    private func content(for snap: MoonrakerClient.Snapshot,
                         activity: Activity<PrintActivityAttributes>) -> ActivityContent<PrintActivityAttributes.ContentState> {
        let pushed = activity.attributes.channelId != nil && relayConnected
        return ActivityContent(state: snap.contentState, staleDate: staleDate(for: snap, pushed: pushed))
    }

    /// When the Live Activity should show "No update". With the relay pushing, that
    /// means the relay went quiet. Without it, it means the estimate has run out.
    private func staleDate(for snap: MoonrakerClient.Snapshot, pushed: Bool) -> Date {
        if pushed { return Date().addingTimeInterval(10 * 60) }
        if let eta = snap.contentState.eta { return eta.addingTimeInterval(10 * 60) }
        return Date().addingTimeInterval(30 * 60)
    }

    static func displayName(_ file: String) -> String {
        let base = (file as NSString).lastPathComponent
        return base.replacingOccurrences(of: ".gcode", with: "", options: [.caseInsensitive])
    }

    // MARK: Estimated "done" notification (local backup)

    private var scheduledEstimate: (fireAt: Date, relayBacked: Bool)?

    /// Schedules (or moves) the local backup notification. Without the relay it
    /// fires at the ETA. With the relay connected it fires 30 minutes after the
    /// ETA, as a "the relay never told us" safety net; the relay's real alert
    /// removes it (see NotificationService).
    private func scheduleEstimatedDone(_ snap: MoonrakerClient.Snapshot) async {
        guard let eta = snap.contentState.eta else { cancelEstimatedDone(); return }
        let relayBacked = relayConnected
        let fireAt = relayBacked ? eta.addingTimeInterval(30 * 60) : eta
        if let s = scheduledEstimate, s.relayBacked == relayBacked,
           abs(s.fireAt.timeIntervalSince(fireAt)) < 60 { return }  // no meaningful change
        let interval = fireAt.timeIntervalSinceNow
        guard interval > 5 else { return }

        let name = Self.displayName(snap.fileName)
        let content = UNMutableNotificationContent()
        if relayBacked {
            content.title = "Check your print"
            content.body = "\(name) was due to finish at \(eta.formatted(date: .omitted, time: .shortened)), but the relay hasn't reported it done."
        } else {
            content.title = "Print should be done"
            content.body = "\(name) was estimated to finish now. Open Print Notifier to confirm."
        }
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: NotificationIDs.estimatedDone, content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false))
        do {
            try await UNUserNotificationCenter.current().add(request)  // same id replaces the old one
            scheduledEstimate = (fireAt, relayBacked)
            estimateScheduledFor = fireAt
        } catch {
            lastError = "Couldn't schedule the finish notification: \(error.localizedDescription)"
        }
    }

    private func cancelEstimatedDone() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [NotificationIDs.estimatedDone])
        scheduledEstimate = nil
        estimateScheduledFor = nil
    }

    // MARK: Immediate local notification (no relay)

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
    private var registeredTokens: (String?, String?)?
    private var tokenTask: Task<Void, Never>?

    private var needsRegistration: Bool {
        guard let registeredTokens else { return pushToStartToken != nil }
        return registeredTokens.0 != pushToStartToken || registeredTokens.1 != deviceToken
    }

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

    /// Sends this phone's push tokens to the relay. Only needs to succeed once
    /// while on home Wi-Fi (and again if iOS rotates a token).
    func registerWithRelay() async {
        guard relayConfigured else { relay = .notSetUp; return }
        guard let pushToStartToken else { return }  // arrives shortly after launch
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
        do {
            try await relayClient.register(body)
            registeredTokens = (pushToStartToken, deviceToken)
            lastRelayContact = Date()
            relay = .connected(registered: true)
        } catch {
            relay = .unreachable(error.localizedDescription)
        }
    }
}

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
