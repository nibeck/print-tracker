import UserNotifications

/// Runs for every relay alert (the relay sets "mutable-content": 1), even when the
/// app is suspended or force-quit. When the relay reports that a print finished,
/// failed or paused, it removes the app's estimated "should be done" backup so you
/// don't get two alerts for the same print.
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        if let event = request.content.userInfo[NotificationIDs.printEventKey] as? String,
           NotificationIDs.eventsThatCancelEstimate.contains(event) {
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [NotificationIDs.estimatedDone])
            center.removeDeliveredNotifications(withIdentifiers: [NotificationIDs.estimatedDone])
        }
        contentHandler(request.content)
    }
}
