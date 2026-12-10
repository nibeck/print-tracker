import ActivityKit
import Foundation

/// Shared between the app and the widget extension.
///
/// IMPORTANT: the relay (relay/relay.py) builds `content-state` and `attributes`
/// JSON by hand. Keep the property names here and in `relay.py` in sync, and do
/// not use `Date` (ActivityKit decodes with the default strategy, which would
/// expect seconds since 2001). Times are plain Unix seconds.
struct PrintActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        /// 0.0 ... 1.0
        var progress: Double
        /// Moonraker print_stats.state: printing, paused, complete, cancelled, error, standby
        var state: String
        /// Seconds spent printing (print_stats.print_duration).
        var elapsed: Int
        /// Estimated finish time, Unix seconds. nil until an estimate is available.
        var etaUnix: Double?
        var nozzleTemp: Double
        var nozzleTarget: Double
        var bedTemp: Double
        var bedTarget: Double
        var currentLayer: Int?
        var totalLayers: Int?
        /// 1-based active toolhead (the U1 has four).
        var activeTool: Int?
        /// Short status message, e.g. a Klipper error.
        var message: String?
        /// When `progress` was read from the printer, Unix seconds. Lets the
        /// widget extrapolate a moving progress bar toward `etaUnix` while no
        /// new data arrives (app suspended, relay off).
        var updatedUnix: Double?
    }

    var fileName: String
    var printerName: String
    /// Broadcast channel the relay publishes updates on, if this activity is
    /// subscribed to one. nil = started locally by the app with no relay.
    var channelId: String?
}

extension PrintActivityAttributes.ContentState {
    var eta: Date? { etaUnix.map { Date(timeIntervalSince1970: $0) } }
    var isFinished: Bool { ["complete", "cancelled", "error"].contains(state) }
    var isPrinting: Bool { state == "printing" }

    /// Date range for `ProgressView(timerInterval:)`, chosen so the bar shows
    /// `progress` at `updatedUnix` and reaches 100% at the ETA. The bar keeps
    /// moving on its own, with no app code running. nil when there is no
    /// estimate or the print isn't actively printing (paused bars stay still).
    var progressInterval: ClosedRange<Date>? {
        guard isPrinting, let etaUnix, let updatedUnix, etaUnix > updatedUnix,
              progress > 0, progress < 0.999 else { return nil }
        let remaining = etaUnix - updatedUnix
        let start = updatedUnix - progress * remaining / (1 - progress)
        return Date(timeIntervalSince1970: start)...Date(timeIntervalSince1970: etaUnix)
    }
    var stateLabel: String {
        switch state {
        case "printing": return "Printing"
        case "paused": return "Paused"
        case "complete": return "Done"
        case "cancelled": return "Cancelled"
        case "error": return "Error"
        default: return state.capitalized
        }
    }
}

enum Fmt {
    static func duration(_ seconds: Int) -> String {
        let h = seconds / 3600, m = (seconds % 3600) / 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }
    static func temp(_ value: Double) -> String { "\(Int(value.rounded()))°" }
    static func percent(_ p: Double) -> String { "\(Int((p * 100).rounded(.down)))%" }
}
