import Foundation

/// Transfer rates from successive `TrafficTotals`, for the Sessions window's
/// traffic chart. A value type with no clock of its own, so every case below
/// is a unit test rather than a wait.
///
/// A rate is only drawn between two samples that can be compared. Not across a
/// daemon restart (a new `pid`, counters from zero), nor across a sleep or a
/// clock change (the wall clock moved further than the monotonic one, so the
/// interval is not what it looks like), nor across a sample that could not be
/// taken (`interrupt()`). Each of those starts a new `segment`, which the chart
/// draws as a separate line instead of joining the points either side.
public struct TrafficHistory: Sendable, Equatable {
    public struct Point: Sendable, Equatable, Identifiable {
        /// The end of the interval the rates cover.
        public let date: Date
        /// Bytes per second over that interval.
        public let receivedPerSecond: Double
        public let sentPerSecond: Double
        /// Points in one segment are joined; points in different ones are not.
        public let segment: Int
        public var id: Date { date }
    }

    private struct Sample: Sendable, Equatable {
        let totals: TrafficTotals
        let pid: Int32
        let date: Date
        let uptime: TimeInterval
    }

    /// Oldest first, at most `capacity`.
    public private(set) var points: [Point] = []
    /// The newest totals: everything since the current daemon started.
    public private(set) var totals: TrafficTotals?
    public let capacity: Int
    private var last: Sample?
    private var segment = 0

    public init(capacity: Int = 120) {
        self.capacity = max(1, capacity)
    }

    /// The rates of the newest interval, once there is one.
    public var latest: Point? { points.last }

    /// One reading. `uptime` is a monotonic clock in seconds
    /// (`ProcessInfo.systemUptime`): it measures the interval. `date` only
    /// places the point on the chart.
    public mutating func record(_ totals: TrafficTotals, daemon pid: Int32,
                                date: Date, uptime: TimeInterval) {
        let sample = Sample(totals: totals, pid: pid, date: date, uptime: uptime)
        defer {
            last = sample
            self.totals = totals
        }
        guard let last else { return }
        let seconds = uptime - last.uptime
        let comparable = last.pid == pid
            && totals.bytesSent >= last.totals.bytesSent
            && totals.bytesReceived >= last.totals.bytesReceived
            && seconds > 0
            // A second of slack for two clocks read a moment apart.
            && abs(date.timeIntervalSince(last.date) - seconds) <= 1
        guard comparable else {
            segment += 1
            return
        }
        points.append(Point(
            date: date,
            receivedPerSecond: Double(totals.bytesReceived - last.totals.bytesReceived) / seconds,
            sentPerSecond: Double(totals.bytesSent - last.totals.bytesSent) / seconds,
            segment: segment))
        if points.count > capacity { points.removeFirst(points.count - capacity) }
    }

    /// A reading could not be taken: the next one starts a new line.
    public mutating func interrupt() {
        guard last != nil else { return }
        last = nil
        segment += 1
    }
}
