import ActivityKit
import SwiftUI
import WidgetKit

@main
struct PrintNotifierWidgets: WidgetBundle {
    var body: some Widget {
        PrintLiveActivity()
    }
}

struct PrintLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PrintActivityAttributes.self) { context in
            LockScreenView(attrs: context.attributes, state: context.state, isStale: context.isStale)
                .padding()
                .activityBackgroundTint(Color.black.opacity(0.6))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(Fmt.percent(s.progress), systemImage: "cube.fill")
                        .font(.title3.monospacedDigit().bold())
                }
                DynamicIslandExpandedRegion(.trailing) {
                    RemainingText(state: s).font(.title3.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.fileName).font(.caption).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 6) {
                        ProgressBar(state: s)
                        StatsRow(state: s).font(.caption2)
                    }
                }
            } compactLeading: {
                Image(systemName: "cube.fill").foregroundStyle(tint(s))
            } compactTrailing: {
                Text(Fmt.percent(s.progress)).monospacedDigit()
            } minimal: {
                ProgressBar(state: s).progressViewStyle(.circular)
            }
        }
    }
}

private func tint(_ s: PrintActivityAttributes.ContentState) -> Color {
    switch s.state {
    case "paused": return .yellow
    case "error", "cancelled": return .red
    case "complete": return .green
    default: return .orange
    }
}

private struct LockScreenView: View {
    let attrs: PrintActivityAttributes
    let state: PrintActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "cube.fill").foregroundStyle(tint(state))
                Text(attrs.fileName).font(.headline).lineLimit(1)
                Spacer()
                Text(isStale ? "No update" : state.stateLabel)
                    .font(.caption.bold())
                    .foregroundStyle(isStale ? .secondary : tint(state))
            }
            HStack(alignment: .firstTextBaseline) {
                Text(Fmt.percent(state.progress)).font(.system(size: 34, weight: .bold).monospacedDigit())
                Spacer()
                VStack(alignment: .trailing) {
                    RemainingText(state: state).font(.headline.monospacedDigit())
                    if let eta = state.eta, !state.isFinished {
                        Text("Done \(eta, style: .time)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            ProgressBar(state: state)
            HStack {
                StatsRow(state: state)
                if let updated = state.updatedUnix, !state.isFinished {
                    Text("as of \(Date(timeIntervalSince1970: updated), style: .time)")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .font(.caption)
        }
        .foregroundStyle(.white)
    }
}

/// While printing with an ETA, the bar fills on its own toward the estimated
/// finish (no app code or push needed). Otherwise it shows the last known value.
private struct ProgressBar: View {
    let state: PrintActivityAttributes.ContentState
    var body: some View {
        Group {
            if let interval = state.progressInterval {
                ProgressView(timerInterval: interval, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
            } else {
                ProgressView(value: state.progress)
            }
        }
        .tint(tint(state))
    }
}

/// Counts down on its own between pushes, so it stays smooth without frequent updates.
private struct RemainingText: View {
    let state: PrintActivityAttributes.ContentState
    var body: some View {
        if state.isFinished {
            Text(state.stateLabel)
        } else if let eta = state.eta, eta > Date() {
            Text(timerInterval: Date()...eta, countsDown: true)
                .multilineTextAlignment(.trailing)
        } else {
            Text(Fmt.duration(state.elapsed))
        }
    }
}

private struct StatsRow: View {
    let state: PrintActivityAttributes.ContentState
    var body: some View {
        HStack(spacing: 12) {
            Label("T\(state.activeTool ?? 1) \(Fmt.temp(state.nozzleTemp))/\(Fmt.temp(state.nozzleTarget))",
                  systemImage: "flame")
            Label("\(Fmt.temp(state.bedTemp))/\(Fmt.temp(state.bedTarget))", systemImage: "square.3.layers.3d.bottom.filled")
            if let cur = state.currentLayer, let total = state.totalLayers, total > 0 {
                Label("\(cur)/\(total)", systemImage: "square.stack.3d.up")
            }
            Spacer(minLength: 0)
        }
        .labelStyle(.titleAndIcon)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
}
