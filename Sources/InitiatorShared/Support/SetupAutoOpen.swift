//
//  SetupAutoOpen.swift
//
//  Whether Setup opens by itself — Settings, on its Setup tab — for a main
//  window that has just opened. The app asks once per opening: when the
//  window opens, and again each time the setup check moves on, until the
//  answer is something other than "wait". That covers first run, a broken
//  setup at an ordinary launch, and a login launch that ended by opening the
//  window; a silent login launch opens no window, so nothing asks.
//

import Foundation

public enum SetupAutoOpen {
    public enum Verdict: Equatable, Sendable {
        /// The check has not finished: ask again when it has. An unfinished
        /// check is not an unfinished setup.
        case wait
        case open
        /// Setup is ready, or this opening has had its answer already.
        case nothing
    }

    /// - Parameters:
    ///   - hasReported: any check has published its steps.
    ///   - isWorking: a check, or a step's action, is running. A pass
    ///     publishes after every step, so its first steps have reported long
    ///     before it ends.
    ///   - alreadyDecided: this opening has had an answer other than `wait`.
    ///     Closing Setup is the user's answer; a check run later, on coming
    ///     to the front, must not open it again.
    public static func verdict(hasReported: Bool, isWorking: Bool, isReady: Bool,
                               alreadyDecided: Bool) -> Verdict {
        if alreadyDecided { return .nothing }
        guard hasReported, !isWorking else { return .wait }
        return isReady ? .nothing : .open
    }
}
