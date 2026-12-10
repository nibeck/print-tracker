import Foundation

/// Identifiers shared by the app and the notification service extension.
enum NotificationIDs {
    /// The local "print should be done" notification the app schedules for the
    /// estimated finish time. Only one is ever pending; rescheduling replaces it.
    static let estimatedDone = "estimated-done"

    /// Key the relay puts in its alert payloads ("printEvent": "complete", ...).
    static let printEventKey = "printEvent"

    /// Relay events that make the estimated notification wrong or redundant.
    /// When one of these arrives, the backup is removed.
    static let eventsThatCancelEstimate: Set<String> = ["complete", "cancelled", "error", "paused"]
}
