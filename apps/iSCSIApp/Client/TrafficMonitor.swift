//
//  TrafficMonitor.swift
//  Samples the daemon's traffic totals for the Sessions screen's chart.
//
//  On a low-priority task, at the interval set in Settings (5 s unless changed),
//  for as long as the chart is switched on, whether or not the window is open:
//  so the chart already holds the last few minutes when someone opens it to
//  ask why a copy is slow. A sample is one `daemonInfo` call, which the daemon
//  answers from two atomics without touching the session engine. Switched off,
//  nothing runs and the history is dropped.
//
//  Sampling is not drawing. The chart is told of a sample only while it is on
//  screen: on the Sessions screen, in a window that is not closed, minimized,
//  covered, on another Space or hidden with the app, on a display that is
//  awake. Anywhere else a sample is only recorded, and the chart catches up
//  with one redraw when it is next seen.
//

import Combine
import Foundation
import InitiatorShared
import os

private let trafficLog = Logger(subsystem: "me.herko.iSCSIInitiator.app", category: "traffic")

/// The chart's two Settings, shared by Settings, the Sessions screen and the
/// sampler.
enum TrafficChartSettings {
    static let showsKey = "ShowsTrafficChart"
    static let intervalKey = "TrafficChartInterval"
    /// Seconds between samples.
    static let defaultInterval = 5
    static let intervals = [1, 2, 5, 10, 30, 60]
    /// How many samples the chart holds: ten minutes at the default interval.
    static let capacity = 120

    static var isShown: Bool {
        UserDefaults.standard.object(forKey: showsKey) as? Bool ?? true
    }

    /// One of `intervals`, whatever `defaults write` put there.
    static var interval: Int {
        let stored = UserDefaults.standard.integer(forKey: intervalKey)
        return intervals.contains(stored) ? stored : defaultInterval
    }
}

@MainActor
final class TrafficMonitor: ObservableObject {
    /// What the chart draws: `history` while a chart is on screen, and what
    /// it last drew while none is. The only thing here that publishes, so a
    /// chart nobody can see costs SwiftUI nothing.
    @Published private(set) var drawn = TrafficHistory(capacity: TrafficChartSettings.capacity)

    /// Every sample, drawn or not.
    private var history = TrafficHistory(capacity: TrafficChartSettings.capacity)
    /// The charts on screen now, each by its own token: none or one, but a set
    /// so that one going and another coming in the same update cannot leave
    /// the chart stopped in whichever order the two reports arrive.
    private var viewers = Set<UUID>()

    private var sampler: Task<Void, Never>?
    /// The interval the running sampler was started with; nil when stopped.
    private var runningInterval: Int?
    private var settingsChanged: AnyCancellable?

    init() {
        apply()
        // Any default the app writes posts this, Settings' two included.
        settingsChanged = NotificationCenter.default
            .publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.apply() }
    }

    /// Start, stop or retime the sampler to match Settings. Nothing happens
    /// unless one of the two settings moved.
    private func apply() {
        let wanted = TrafficChartSettings.isShown ? TrafficChartSettings.interval : nil
        guard wanted != runningInterval else { return }
        sampler?.cancel()
        sampler = nil
        runningInterval = wanted
        guard let interval = wanted else {
            history = TrafficHistory(capacity: TrafficChartSettings.capacity)
            drawn = history
            return
        }
        // A retimed sampler keeps the history: each rate is measured over
        // its own interval, so old and new points share the time axis.
        sampler = Task.detached(priority: .low) { [weak self] in
            let period = Duration.seconds(interval)
            while !Task.isCancelled {
                let info = try? await DaemonConnection.info()
                let date = Date()
                let uptime = ProcessInfo.processInfo.systemUptime
                await self?.record(info, date: date, uptime: uptime)
                // Slack lets macOS fold this wake-up into others.
                try? await Task.sleep(for: period, tolerance: period / 10)
            }
        }
    }

    private func record(_ info: DaemonInfo?, date: Date, uptime: TimeInterval) {
        guard runningInterval != nil else { return }
        // No daemon, or one from before the counters: a gap in the line.
        if let info, let totals = info.traffic {
            history.record(totals, daemon: info.pid, date: date, uptime: uptime)
        } else {
            history.interrupt()
        }
        if !viewers.isEmpty { drawn = history }
    }

    /// A chart came on screen or went off it. `viewer` is the chart's own
    /// token, the same for every report it makes.
    func setOnScreen(_ onScreen: Bool, viewer: UUID) {
        let wasShown = !viewers.isEmpty
        if onScreen { viewers.insert(viewer) } else { viewers.remove(viewer) }
        let isShown = !viewers.isEmpty
        guard isShown != wasShown else { return }
        trafficLog.debug("chart \(isShown ? "on screen, drawing" : "off screen, sampling only", privacy: .public)")
        // Everything sampled while nobody looked, in one redraw.
        if isShown, drawn != history { drawn = history }
    }
}
