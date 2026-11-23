//
//  TrafficChart.swift
//  The Sessions screen's traffic panel, after Activity Monitor's network
//  graph: what the initiator received above the center line, what it sent
//  below, on one scale, with the totals and the current rates beside it.
//
//  Rates are bytes per second, not Activity Monitor's bits: this is storage,
//  which everyone measures in MB/s. One scale for both directions, so a
//  bigger area is more bytes whichever side it is on.
//

import Charts
import InitiatorShared
import SwiftUI

struct TrafficPanel: View {
    @ObservedObject var monitor: TrafficMonitor
    @AppStorage(TrafficChartSettings.intervalKey) private var interval = TrafficChartSettings.defaultInterval

    /// The time the chart spans: as many samples as it keeps.
    private var span: TimeInterval {
        let seconds = TrafficChartSettings.intervals.contains(interval) ? interval : TrafficChartSettings.defaultInterval
        return TimeInterval(seconds * TrafficChartSettings.capacity)
    }

    var body: some View {
        HStack(spacing: 0) {
            TrafficChart(history: monitor.history, span: span)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            Divider()
            TrafficFigures(history: monitor.history)
                .padding(.horizontal, 14)
                .frame(width: 250)
        }
        .frame(height: 124)
    }
}

/// The two series' colors, Activity Monitor's. Which side of the center line
/// a series is on says which it is; the color only repeats it.
private enum Series {
    static let received = Color.blue
    static let sent = Color.red
}

/// "35.4 MB/s"; "0 bytes/s" rather than the formatter's "Zero KB/s".
private func rateText(_ bytesPerSecond: Double) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowsNonnumericFormatting = false
    let amount = formatter.string(fromByteCount: Int64(bytesPerSecond.rounded()))
    return String(localized: "\(amount)/s")
}

private struct Swatch: View {
    let color: Color
    var body: some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(color)
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
    }
}

private struct TrafficChart: View {
    let history: TrafficHistory
    let span: TimeInterval
    @State private var hovered: Date?

    /// The scale's top: the busiest second in view, rounded up to 1, 2 or 5
    /// of a power of ten, and never under 10 KB/s, so an idle link draws
    /// flat instead of magnifying keep-alives into a skyline.
    private var scaleTop: Double {
        let busiest = history.points.map { max($0.receivedPerSecond, $0.sentPerSecond) }.max() ?? 0
        let floor = 10_000.0
        guard busiest > floor else { return floor }
        let power = pow(10, (log10(busiest)).rounded(.down))
        for step in [1.0, 2.0, 5.0, 10.0] where step * power >= busiest {
            return step * power
        }
        return 10 * power
    }

    private var hoveredPoint: TrafficHistory.Point? {
        guard let hovered else { return nil }
        return history.points.min {
            abs($0.date.timeIntervalSince(hovered)) < abs($1.date.timeIntervalSince(hovered))
        }
    }

    var body: some View {
        let top = scaleTop
        let end = history.points.last?.date ?? Date()
        let time = String(localized: "Time")
        let rate = String(localized: "Rate")
        let direction = String(localized: "Direction")
        let received = String(localized: "Received")
        let sent = String(localized: "Sent")

        Chart {
            ForEach(history.points) { point in
                // A segment is a run of comparable samples; separate ones are
                // separate lines, so a gap is drawn as a gap.
                let receivedLine = "\(received) \(point.segment)"
                let sentLine = "\(sent) \(point.segment)"

                AreaMark(x: .value(time, point.date),
                         yStart: .value(rate, 0),
                         yEnd: .value(rate, point.receivedPerSecond),
                         series: .value(direction, receivedLine))
                    .foregroundStyle(Series.received.opacity(0.18))
                    .accessibilityHidden(true)
                LineMark(x: .value(time, point.date),
                         y: .value(rate, point.receivedPerSecond),
                         series: .value(direction, receivedLine))
                    .foregroundStyle(Series.received)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                    .accessibilityLabel(received)
                    .accessibilityValue(rateText(point.receivedPerSecond))

                AreaMark(x: .value(time, point.date),
                         yStart: .value(rate, 0),
                         yEnd: .value(rate, -point.sentPerSecond),
                         series: .value(direction, sentLine))
                    .foregroundStyle(Series.sent.opacity(0.18))
                    .accessibilityHidden(true)
                LineMark(x: .value(time, point.date),
                         y: .value(rate, -point.sentPerSecond),
                         series: .value(direction, sentLine))
                    .foregroundStyle(Series.sent)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                    .accessibilityLabel(sent)
                    .accessibilityValue(rateText(point.sentPerSecond))
            }

            RuleMark(y: .value(rate, 0))
                .foregroundStyle(.separator)
                .lineStyle(StrokeStyle(lineWidth: 1))

            if let point = hoveredPoint {
                RuleMark(x: .value(time, point.date))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, spacing: 0,
                                overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(point.date, format: .dateTime.hour().minute().second())
                                .foregroundStyle(.secondary)
                            HStack(spacing: 5) { Swatch(color: Series.received); Text(rateText(point.receivedPerSecond)) }
                            HStack(spacing: 5) { Swatch(color: Series.sent); Text(rateText(point.sentPerSecond)) }
                        }
                        .font(.caption2.monospacedDigit())
                        .padding(6)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    }
            }
        }
        .chartXScale(domain: end.addingTimeInterval(-span) ... end)
        .chartYScale(domain: -top ... top)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: [-top, 0, top]) { value in
                AxisGridLine()
                AxisValueLabel {
                    // The center line needs no unit; the scale's ends do.
                    let rate = abs(value.as(Double.self) ?? 0)
                    Text(rate == 0 ? "0" : rateText(rate))
                        .font(.caption2.monospacedDigit())
                }
            }
        }
        .chartPlotStyle { $0.clipped() }
        .chartXSelection(value: $hovered)
        .accessibilityLabel(String(localized: "Traffic"))
        .overlay {
            if history.points.isEmpty {
                Text(String(localized: "Measuring…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    // Off the center line, which would strike it through.
                    .padding(.horizontal, 6)
                    .background(.background)
            }
        }
    }
}

private struct TrafficFigures: View {
    let history: TrafficHistory

    private func value(_ text: String) -> some View {
        Text(text).frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func total(_ bytes: UInt64?) -> String {
        bytes.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) } ?? "—"
    }

    var body: some View {
        // Values fill their column and sit on its right edge, as in Activity
        // Monitor, so nothing shifts when the first numbers arrive.
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            GridRow {
                Text(String(localized: "Data received:"))
                value(total(history.totals?.bytesReceived))
            }
            GridRow {
                Text(String(localized: "Data sent:"))
                value(total(history.totals?.bytesSent))
            }
            Divider().gridCellUnsizedAxes(.horizontal)
            GridRow {
                Label { Text(String(localized: "Receiving:")) } icon: { Swatch(color: Series.received) }
                value(history.latest.map { rateText($0.receivedPerSecond) } ?? "—")
            }
            GridRow {
                Label { Text(String(localized: "Sending:")) } icon: { Swatch(color: Series.sent) }
                value(history.latest.map { rateText($0.sentPerSecond) } ?? "—")
            }
        }
        .font(.callout.monospacedDigit())
        .help(String(localized: "Everything the initiator has sent and received over the network since its background service started, iSCSI and NVMe/TCP alike."))
    }
}
