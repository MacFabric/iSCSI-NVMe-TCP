import Foundation
import Testing
@testable import InitiatorShared

@Suite("TrafficHistory")
struct TrafficHistoryTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    func totals(sent: UInt64, received: UInt64) -> TrafficTotals {
        TrafficTotals(bytesSent: sent, bytesReceived: received)
    }

    @Test func firstReadingHasTotalsButNoRate() {
        var history = TrafficHistory()
        history.record(totals(sent: 10, received: 20), daemon: 7, date: t0, uptime: 100)
        #expect(history.points.isEmpty)
        #expect(history.latest == nil)
        #expect(history.totals == totals(sent: 10, received: 20))
    }

    @Test func rateIsTheDifferenceOverTheMonotonicInterval() throws {
        var history = TrafficHistory()
        history.record(totals(sent: 1_000, received: 2_000), daemon: 7, date: t0, uptime: 100)
        history.record(totals(sent: 6_000, received: 12_000), daemon: 7,
                       date: t0 + 5, uptime: 105)
        let point = try #require(history.latest)
        #expect(point.sentPerSecond == 1_000)
        #expect(point.receivedPerSecond == 2_000)
        #expect(point.date == t0 + 5)
        #expect(history.totals == totals(sent: 6_000, received: 12_000))
    }

    @Test func idleIntervalIsAZeroRateNotAGap() throws {
        var history = TrafficHistory()
        history.record(totals(sent: 5, received: 5), daemon: 7, date: t0, uptime: 0)
        history.record(totals(sent: 5, received: 5), daemon: 7, date: t0 + 5, uptime: 5)
        let point = try #require(history.latest)
        #expect(point.sentPerSecond == 0)
        #expect(point.receivedPerSecond == 0)
    }

    @Test func newDaemonStartsANewSegmentWithoutARateAcrossIt() {
        var history = TrafficHistory()
        history.record(totals(sent: 0, received: 0), daemon: 7, date: t0, uptime: 0)
        history.record(totals(sent: 500, received: 500), daemon: 7, date: t0 + 5, uptime: 5)
        // Restarted: counters from zero under a new pid. Even had they grown,
        // the pid alone says they are not comparable.
        history.record(totals(sent: 900, received: 900), daemon: 8, date: t0 + 10, uptime: 10)
        #expect(history.points.count == 1)
        history.record(totals(sent: 1_400, received: 1_900), daemon: 8, date: t0 + 15, uptime: 15)
        #expect(history.points.count == 2)
        #expect(history.points[0].segment != history.points[1].segment)
        #expect(history.points[1].sentPerSecond == 100)
        #expect(history.points[1].receivedPerSecond == 200)
    }

    @Test func countersGoingBackwardsAreNotARate() {
        var history = TrafficHistory()
        history.record(totals(sent: 900, received: 900), daemon: 7, date: t0, uptime: 0)
        history.record(totals(sent: 100, received: 950), daemon: 7, date: t0 + 5, uptime: 5)
        #expect(history.points.isEmpty)
    }

    @Test func sleepIsNotAveragedIntoTheRate() {
        var history = TrafficHistory()
        history.record(totals(sent: 0, received: 0), daemon: 7, date: t0, uptime: 0)
        // Five monotonic seconds, but an hour on the wall: the Mac slept.
        history.record(totals(sent: 50, received: 50), daemon: 7, date: t0 + 3_605, uptime: 5)
        #expect(history.points.isEmpty)
        history.record(totals(sent: 100, received: 100), daemon: 7, date: t0 + 3_610, uptime: 10)
        #expect(history.points.count == 1)
        #expect(history.latest?.sentPerSecond == 10)
    }

    @Test func interruptionStartsANewSegment() throws {
        var history = TrafficHistory()
        history.record(totals(sent: 0, received: 0), daemon: 7, date: t0, uptime: 0)
        history.record(totals(sent: 10, received: 10), daemon: 7, date: t0 + 5, uptime: 5)
        history.interrupt()
        history.record(totals(sent: 500, received: 500), daemon: 7, date: t0 + 15, uptime: 15)
        #expect(history.points.count == 1)
        history.record(totals(sent: 550, received: 600), daemon: 7, date: t0 + 20, uptime: 20)
        let segments = history.points.map(\.segment)
        #expect(segments.count == 2 && segments[0] != segments[1])
        #expect(try #require(history.latest).sentPerSecond == 10)
    }

    @Test func keepsOnlyTheNewestPoints() {
        var history = TrafficHistory(capacity: 3)
        for i in 0 ... 10 {
            history.record(totals(sent: UInt64(i) * 100, received: 0), daemon: 7,
                           date: t0 + Double(i), uptime: Double(i))
        }
        #expect(history.points.count == 3)
        #expect(history.points.map(\.date) == [t0 + 8, t0 + 9, t0 + 10])
    }

    @Test func totalsDecodeFromADaemonThatDoesNotSendThem() throws {
        // An app reading an older daemon's reply, and the reverse.
        let old = #"{"version":"0.10.0","build":"58","pid":1,"authorizationRelaxed":false}"#
        let info = try JSONDecoder().decode(DaemonInfo.self, from: Data(old.utf8))
        #expect(info.traffic == nil)
        let new = DaemonInfo(version: "0.11.0", build: "59", pid: 1, authorizationRelaxed: false,
                             traffic: totals(sent: 1, received: 2))
        let roundTrip = try JSONDecoder().decode(DaemonInfo.self, from: JSONEncoder().encode(new))
        #expect(roundTrip.traffic == totals(sent: 1, received: 2))
    }
}
